# multitenant-poc (Istio / EKS)

Helm chart that deploys the same logical PoC as the Docker Compose variant
(`../../docker-compose.yml`), re-targeted for Amazon EKS with Istio. Tenant
isolation has two layers:

1. **Per-tenant oauth2-proxy instance** with `allowed_groups` scoped to that
   tenant — any request for a user outside the tenant's group is rejected
   with 403 before it ever reaches the app. Mirrors the Docker PoC.
2. **Istio AuthorizationPolicy** on the app sidecar, matching host against
   validated JWT `groups` claims and pinning the source mTLS principal to
   the tenant-specific oauth2-proxy ServiceAccount — a defence-in-depth
   check that cannot be bypassed by forged headers.

## Topology

```
Browser ──(Host: tenanta.<ns>)──▶ istio-ingressgateway (:80)
                                        │
                                        ▼
                                   VirtualService (tenants)
                                   ── stamps X-Tenant-Id ──▶ oauth2-proxy-tenanta Service
                                                                  │ (allowed_groups=/tenants/tenantA)
                                                                  ▼
                                                      dummy-web-app Service
                                                         (sidecar-injected)
                                                         · RequestAuthentication
                                                           validates JWT
                                                         · AuthorizationPolicy
                                                           enforces host ↔ groups
                                                           and oauth2-proxy-tenanta SA
                                                         · EnvoyFilter renames
                                                           X-Auth-Request-Preferred-Username
                                                           → X-User-Id

Browser ──(Host: tenantb.<ns>)──▶ istio-ingressgateway ──▶ oauth2-proxy-tenantb Service
                                                                  (allowed_groups=/tenants/tenantB)

Browser ──(Host: auth.<ns>)────▶ istio-ingressgateway ──▶ VirtualService (keycloak)
                                                                  │
                                                                  ▼
                                                             keycloak Service
                                                            (ephemeral H2 DB)
```

Components authored by this chart:

| Kind                    | Name                              | Purpose                                              |
|-------------------------|-----------------------------------|------------------------------------------------------|
| Deployment / Service    | `keycloak`                        | OIDC provider, H2, realm imported on start-up        |
| ConfigMap               | `keycloak-realm`                  | Realm + groups + users + client + mappers            |
| Deployment / Service / SA | `oauth2-proxy-tenanta`          | Tenant-A OIDC client, `allowed_groups=/tenants/tenantA` |
| Deployment / Service / SA | `oauth2-proxy-tenantb`          | Tenant-B OIDC client, `allowed_groups=/tenants/tenantB` |
| ConfigMap               | `oauth2-proxy-tenanta`/`-tenantb` | Per-tenant proxy config                              |
| Secret                  | `oauth2-proxy`                    | Shared client & cookie secrets                       |
| Deployment / Service    | `dummy-web-app`                   | Spring Boot app under test                           |
| Gateway                 | `multitenant-gateway`             | Ingress listener on :80 for all three hosts          |
| VirtualService          | `keycloak`                        | Routes `auth.<ns>` → keycloak                        |
| VirtualService          | `tenants`                         | Routes tenant hosts → per-tenant proxy, stamps tenant |
| RequestAuthentication   | `dummy-web-app-jwt`               | Validates Keycloak JWT at app sidecar                |
| AuthorizationPolicy     | `dummy-web-app-tenant-enforce`    | host ↔ groups claim + per-tenant oauth2-proxy SA     |
| EnvoyFilter             | `dummy-web-app-user-header`       | `X-Auth-Request-Preferred-Username` → `X-User-Id`    |

## Prerequisites

1. An EKS cluster with **Istio** installed (`istio-ingressgateway` running in
   `istio-system`, default `istio: ingressgateway` labels).
2. The target namespace labelled for sidecar injection:
   ```bash
   kubectl create namespace poc
   kubectl label namespace poc istio-injection=enabled
   ```
3. Mesh **mTLS** set to `PERMISSIVE` or `STRICT` so the source-principal
   check in the AuthorizationPolicy populates:
   ```yaml
   apiVersion: security.istio.io/v1
   kind: PeerAuthentication
   metadata: { name: default, namespace: istio-system }
   spec: { mtls: { mode: PERMISSIVE } }
   ```
4. The `dummy-web-app` image built from `../../dummy-web-app/Dockerfile` and
   pushed to a registry the cluster can pull from (e.g. ECR).

## Install

```bash
helm install poc ./istio/multitenant-poc \
  --namespace poc \
  --set app.image.repository=<acct>.dkr.ecr.<region>.amazonaws.com/dummy-web-app \
  --set app.image.tag=0.0.1-SNAPSHOT
```

With release namespace `poc`, the hostnames become:

- `auth.poc`
- `tenanta.poc`
- `tenantb.poc`

The hosts are intentionally lower case: browsers normalise `Host` to lower
case, so VirtualService `authority.exact` matching, Keycloak redirect URIs,
and oauth2-proxy `whitelist_domains` all need lower-case values to line up.
The display-side tenant ID (`X-Tenant-Id`, group path) remains the
mixed-case `tenantA` / `tenantB`.

Override per-tenant hostnames via `--set hosts.tenantA=...` if needed.

## Reaching the services

`*.poc` is not a public DNS suffix, so pick one of the following:

### Option 1 — hosts file pointing at the Istio LB

```bash
INGRESS=$(kubectl -n istio-system get svc istio-ingressgateway \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
dig +short "$INGRESS" | head -1      # pick an A record
```

Add to `/etc/hosts` (or `C:\Windows\System32\drivers\etc\hosts`):

```
<LB-IP>  auth.poc tenanta.poc tenantb.poc
```

Then open `http://tenanta.poc/headers` in a browser.

### Option 2 — curl with Host override (no DNS setup)

```bash
INGRESS=$(kubectl -n istio-system get svc istio-ingressgateway \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')

# 401 → redirect to Keycloak (full auth flow needs a real browser)
curl -I -H "Host: tenanta.poc" "http://$INGRESS/"
```

## Credentials

| User    | Password | Tenant   |
|---------|----------|----------|
| `usera` | `usera`  | tenantA  |
| `userb` | `userb`  | tenantB  |
| `admin` | `admin`  | Keycloak master-realm admin (http://auth.poc/admin) |

## Verification

| Action                                    | Expected                                                   |
|-------------------------------------------|------------------------------------------------------------|
| `GET http://tenanta.poc/headers` as usera | Page shows `X-Tenant-Id: tenantA`, `X-User-Id: usera`      |
| `GET http://tenantb.poc/headers` as userb | `X-Tenant-Id: tenantB`, `X-User-Id: userb`                 |
| `GET http://tenanta.poc/headers` as userb | **403** from oauth2-proxy-tenanta (`allowed_groups` check) |
| Forge request to the app from a random pod with a tenantA token | **403** — source principal is not `oauth2-proxy-tenanta` SA |

## Non-goals

- **TLS** — per scope. Production needs HTTPS at the gateway +
  `cookie_secure=true`.
- **Persistent Keycloak** — H2 ephemeral. Realm is re-imported on every
  pod start. Scaling `keycloak.replicas` beyond 1 requires an external DB.
- **JWT validation in the app itself** — the Spring Boot app trusts the
  headers set by the sidecar. `RequestAuthentication` + `AuthorizationPolicy`
  is the security boundary.

## Notes on the design

**Why two oauth2-proxy instances?**
Same reason as the Docker PoC: tenant enforcement lives at the proxy so a
cross-tenant request fails fast with 403 on the `/oauth2/*` surface
instead of reaching the app. Splitting per tenant also lets the
AuthorizationPolicy bind each tenant rule to a specific
`source.principal`, so a compromised tenant-B proxy pod cannot issue
requests against tenant-A even with a valid tenant-A token.

**Why not Istio-native Envoy `oauth2` filter?**
oauth2-proxy is reused as-is from the Docker PoC, keeping the same auth
surface and configuration shape. Moving to the Envoy filter would be a
larger rewrite and is out of scope for this PoC.

**Why two URLs for Keycloak (`auth.<ns>` for the browser,
`keycloak.<ns>.svc` for oauth2-proxy)?**
The browser can't resolve cluster DNS, and oauth2-proxy's pod can't
resolve `auth.<ns>` without extra hostAliases. Setting Keycloak's
`KC_HOSTNAME=auth.<ns>` makes issuer URLs consistent in both directions;
`skip_oidc_discovery=true` in oauth2-proxy lets us point the back-channel
endpoints at the in-cluster Service name directly.

**Why `scope = "openid"` only?**
The realm ships a single client scope `tenant-groups` which carries the
`groups`, `preferred_username`, `email`, and `aud` claims. Requesting
`profile`/`email` separately would fail with `invalid_scope` because
those scopes are not assigned to the client.

**Why `audience` mapper in the realm?**
Without `oidc-audience-mapper` adding `oauth2-proxy` to `aud`, the
access token has no `aud` claim and oauth2-proxy rejects it with
*"audience claims [aud] do not exist"*.

**Why rename `X-Auth-Request-Preferred-Username`, not `X-Auth-Request-User`?**
For the `keycloak-oidc` provider, `X-Auth-Request-User` is the `sub`
claim (a UUID). `preferred_username` is in a separate
`X-Auth-Request-Preferred-Username` header, which is what renders in the
app as the human-readable username.
