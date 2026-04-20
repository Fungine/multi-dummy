# Multi-tenant PoC — Istio on EKS

Sister design to [`../README.md`](../README.md) (Docker Compose variant).
Same goal, same Keycloak model (one realm, groups per tenant, single user in
single group, per-host cookies), but enforcement uses Istio's
AuthorizationPolicy against JWT claims in addition to oauth2-proxy's own
`allowed_groups` check — rather than the nginx `auth_request` + tenant
-matching pattern used by the Docker PoC.

## 1. Component diagram

```mermaid
flowchart LR
    Browser["Browser"]

    subgraph k8s["EKS cluster"]
        subgraph istio_sys["ns: istio-system"]
            IGW["istio-ingressgateway<br/>(:80 LB service)"]
        end

        subgraph poc["ns: &lt;release&gt; (e.g. poc)"]
            direction TB

            GW["Gateway: multitenant-gateway"]
            VSauth["VirtualService: keycloak<br/>host: auth.&lt;ns&gt;"]
            VStenants["VirtualService: tenants<br/>hosts: tenanta.&lt;ns&gt;, tenantb.&lt;ns&gt;<br/>stamps X-Tenant-Id per host"]

            KC["Deployment: keycloak<br/>+ Service :8080<br/>H2 (ephemeral)"]
            O2PA["Deployment: oauth2-proxy-tenanta<br/>+ Service :4180<br/>SA: oauth2-proxy-tenanta<br/>allowed_groups=/tenants/tenantA"]
            O2PB["Deployment: oauth2-proxy-tenantb<br/>+ Service :4180<br/>SA: oauth2-proxy-tenantb<br/>allowed_groups=/tenants/tenantB"]
            APP["Deployment: dummy-web-app<br/>+ Service :8080<br/>SA: dummy-web-app"]

            RA["RequestAuthentication<br/>on dummy-web-app<br/>(validates JWT)"]
            AZ["AuthorizationPolicy<br/>on dummy-web-app<br/>host ↔ groups<br/>+ per-tenant oauth2-proxy SA"]
            EF["EnvoyFilter<br/>(sidecar inbound, Lua):<br/>X-Auth-Request-Preferred-Username → X-User-Id"]
        end
    end

    Browser -- "Host: auth.&lt;ns&gt;" --> IGW
    Browser -- "Host: tenanta.&lt;ns&gt;" --> IGW
    Browser -- "Host: tenantb.&lt;ns&gt;" --> IGW
    IGW --> GW
    GW --> VSauth --> KC
    GW --> VStenants --> O2PA
    GW --> VStenants --> O2PB
    O2PA -- "token exchange, JWKS" --> KC
    O2PB -- "token exchange, JWKS" --> KC
    O2PA -- "forward + Authorization: Bearer JWT" --> APP
    O2PB -- "forward + Authorization: Bearer JWT" --> APP

    RA -. binds .- APP
    AZ -. binds .- APP
    EF -. binds .- APP
```

## 2. Authentication flow

```mermaid
sequenceDiagram
    autonumber
    participant B as Browser
    participant G as istio-ingressgateway
    participant P as oauth2-proxy-tenanta
    participant K as keycloak
    participant S as app sidecar<br/>(RequestAuth + AuthzPolicy + EnvoyFilter)
    participant A as dummy-web-app

    B->>G: GET http://tenanta.<ns>/headers
    G->>P: route (VS adds X-Tenant-Id: tenantA)
    P-->>B: 302 http://auth.<ns>/realms/multitenant/.../auth?...
    B->>G: GET auth.<ns>/.../auth
    G->>K: route (VS keycloak)
    K-->>B: login form
    B->>K: credentials (usera / usera)
    K-->>B: 302 http://tenanta.<ns>/oauth2/callback?code=...
    B->>G: /oauth2/callback
    G->>P: route
    P->>K: token exchange (server-to-server via keycloak.svc DNS)
    K-->>P: id_token + access_token<br/>(groups=[/tenants/tenantA], aud=oauth2-proxy)
    Note over P: allowed_groups check:<br/>"/tenants/tenantA" ∈ groups ✓
    P-->>B: Set-Cookie (host-only for tenanta.<ns>) + 302 /headers

    B->>G: GET /headers (cookie attached)
    G->>P: route + X-Tenant-Id: tenantA
    P->>S: forward w/ Authorization: Bearer &lt;id_token&gt;,<br/>X-Auth-Request-Preferred-Username, X-Auth-Request-Groups
    Note over S: RequestAuthentication validates JWT.<br/>AuthorizationPolicy rule for tenantA matches:<br/>  host == tenanta.<ns><br/>  principal == oauth2-proxy-tenanta SA<br/>  claims.groups ∋ /tenants/tenantA<br/>EnvoyFilter copies X-Auth-Request-Preferred-Username → X-User-Id.
    S->>A: request (X-Tenant-Id, X-User-Id, Authorization)
    A-->>B: 200 rendered page
```

## 3. Tenant-mismatch path

If `usera` (groups = `[/tenants/tenantA]`) targets `tenantb.<ns>`:

1. Browser reaches `oauth2-proxy-tenantb` with no cookie. Redirect → Keycloak.
2. Keycloak re-issues a token via SSO (same realm session).
   `groups = [/tenants/tenantA]`.
3. `oauth2-proxy-tenantb` checks `allowed_groups = ["/tenants/tenantB"]` →
   **403** returned to the browser. The request never reaches the app.

Even if `oauth2-proxy-tenantb`'s `allowed_groups` were misconfigured and
the request did forward to the app, the AuthorizationPolicy would still
refuse:

- *Tenant A* rule requires `hosts: [tenanta.<ns>]` → does not match.
- *Tenant B* rule requires `claims.groups ∋ /tenants/tenantB` → does not
  match.
- No rule matches an ALLOW policy selecting the workload → **403**.

## 4. Why this differs from the Docker PoC

| Aspect                          | Docker (nginx)                                              | Istio                                                               |
|---------------------------------|-------------------------------------------------------------|---------------------------------------------------------------------|
| Host-to-tenant mapping          | `map $host $expected_tenant` in nginx                       | VirtualService `match.authority` + `headers.request.set`            |
| Auth redirect on 401            | nginx `error_page 401 = @redirect_to_signin`                | oauth2-proxy serves 302 directly (inline, not auth_request)         |
| Primary tenant check            | per-tenant oauth2-proxy `allowed_groups`                    | per-tenant oauth2-proxy `allowed_groups` **+** `AuthorizationPolicy` on validated JWT claims |
| Header spoof prevention         | nginx sets headers from `auth_request_set` only             | mTLS source-principal check in AuthorizationPolicy, pinned per tenant |
| Proof of identity seen by app   | headers only (JWT not forwarded)                            | headers **and** validated JWT in `Authorization` header             |
| Username source                 | nginx `auth_request_set` from `X-Auth-Request-Preferred-Username` | EnvoyFilter (Lua) on app sidecar copies the same header to `X-User-Id` |

Both PoCs land on the same pair of proxies with the same
`allowed_groups` model — the Istio variant keeps that layer and adds the
JWT-claim-based AuthorizationPolicy as defence-in-depth. The Istio
version is strictly stronger at the app boundary: the final tenant check
runs against an Istio-validated JWT rather than a header the proxy has
rewritten.
