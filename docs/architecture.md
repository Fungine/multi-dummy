# Multi-tenant PoC — Architecture

## 1. Goal

Run a single Spring Boot application (`dummy-web-app`) as a multi-tenant service
behind **one** OAuth2 proxy + **one** Keycloak realm. Each tenant is identified
by its hostname (`tenantA.localhost`, `tenantB.localhost`). A user authenticated
as *tenantA* must **not** be able to access *tenantB* — and vice versa.

This PoC deliberately passes the tenant and user identity to the app as **HTTP
headers** (`X-Tenant-ID`, `X-User-ID`) so the existing header-based plumbing in
the app can be exercised (caches, datasources, etc.). In production the app
would validate the JWT itself.

## 2. Components

| Service         | Image                                            | Purpose                                                                   |
|-----------------|--------------------------------------------------|---------------------------------------------------------------------------|
| `nginx`         | `nginx:1.27-alpine`                              | Edge reverse proxy. Terminates vhosts, enforces tenant↔hostname match.    |
| `oauth2-proxy`  | `quay.io/oauth2-proxy/oauth2-proxy:v7.7.1`       | OIDC client. Runs in `auth_request` mode. Single instance, both tenants.  |
| `keycloak`      | `quay.io/keycloak/keycloak:26.0`                 | OIDC provider. Single realm `multitenant`, two tenant groups.             |
| `keycloak-db`   | `postgres:16-alpine`                             | Keycloak persistence.                                                     |
| `dummy-web-app` | built locally from `./dummy-web-app/Dockerfile`  | The application under test. Reads `X-Tenant-ID` / `X-User-ID`.            |

## 3. Component diagram

```mermaid
flowchart LR
    Browser["Browser<br/>tenantA.localhost / tenantB.localhost"]

    subgraph docker["Docker network: edge"]
        Nginx["nginx :80<br/>vhosts, auth_request,<br/>tenant enforcement"]
        O2P["oauth2-proxy :4180<br/>OIDC client (keycloak-oidc)"]
        KC["keycloak :8080<br/>realm: multitenant<br/>(alias: keycloak.localhost)"]
        DB[("postgres<br/>keycloak-db")]
        App["dummy-web-app :8080<br/>Spring Boot"]
    end

    Browser -- "HTTP (Host: tenantX.localhost)" --> Nginx
    Browser -- "OIDC redirect<br/>keycloak.localhost:8080" --> KC

    Nginx -- "auth_request /oauth2/auth" --> O2P
    Nginx -- "/oauth2/* (sign_in, callback)" --> O2P
    Nginx -- "X-User-ID, X-Tenant-ID" --> App

    O2P -- "token exchange<br/>(server-to-server)" --> KC
    KC --> DB
```

## 4. Multi-tenancy model

### 4.1 Keycloak (one realm, groups for tenants)

- Realm: `multitenant`.
- Top-level group `/tenants` with sub-groups `/tenants/tenantA`, `/tenants/tenantB`.
- Each user belongs to **exactly one** `/tenants/*` group.
- A custom client scope `tenant-groups` adds the group membership to the JWT with
  **full paths**:

  ```json
  { "groups": ["/tenants/tenantA"] }
  ```

- Seed users:
  - `usera` / `usera` → `/tenants/tenantA`
  - `userb` / `userb` → `/tenants/tenantB`

### 4.2 OAuth2 proxy (single instance)

- Runs in `reverse_proxy = true` mode as an `auth_request` backend for nginx.
- `cookie_domains = []` → **host-only cookies**. Login on `tenantA.localhost`
  does not grant access to `tenantB.localhost`.
- `whitelist_domains` allows redirect targets for both tenant hostnames.
- Returns the authenticated user and groups back to nginx via:
  - `X-Auth-Request-User`   → forwarded to the app as `X-User-ID`
  - `X-Auth-Request-Groups` → used by nginx for tenant enforcement

### 4.3 Nginx (tenant enforcement point)

- `map $host $expected_tenant` translates hostname to tenant id.
- After `auth_request` succeeds, nginx compares `$auth_groups` (from
  oauth2-proxy) against `/tenants/$expected_tenant`. Mismatch → **403**.
- On success, nginx strips all incoming `X-Tenant-ID` / `X-User-ID` (they are
  overwritten by `proxy_set_header`) and sets them from the trusted claim.

## 5. Authentication flow (per tenant)

```mermaid
sequenceDiagram
    participant B as Browser
    participant N as nginx
    participant P as oauth2-proxy
    participant K as Keycloak
    participant A as dummy-web-app

    B->>N: GET http://tenantA.localhost/headers
    N->>P: auth_request /oauth2/auth (cookie absent)
    P-->>N: 401
    N-->>B: 302 /oauth2/start?rd=...
    B->>N: GET /oauth2/start
    N->>P: /oauth2/start
    P-->>B: 302 http://keycloak.localhost:8080/.../auth?...
    B->>K: OIDC authorize
    K-->>B: login form
    B->>K: credentials (usera / usera)
    K-->>B: 302 http://tenantA.localhost/oauth2/callback?code=...
    B->>N: /oauth2/callback
    N->>P: /oauth2/callback
    P->>K: token exchange (server-to-server)
    K-->>P: id_token + access_token (groups=[/tenants/tenantA])
    P-->>B: Set-Cookie (host-only for tenantA.localhost) + 302 /headers

    B->>N: GET /headers (with cookie)
    N->>P: auth_request /oauth2/auth
    P-->>N: 202 + X-Auth-Request-User, X-Auth-Request-Groups
    Note over N: expected_tenant=tenantA<br/>groups contains /tenants/tenantA → OK
    N->>A: GET /headers<br/>X-User-ID: usera<br/>X-Tenant-ID: tenantA
    A-->>N: 200 (rendered table)
    N-->>B: 200
```

### Tenant-mismatch case

If `usera` (group `/tenants/tenantA`) browses to `tenantB.localhost`:

1. auth_request succeeds (the session cookie is host-only, so the user would
   actually be forced to log in again — but assume SSO via shared Keycloak
   session re-authenticates them as `usera`).
2. nginx sees `$expected_tenant = tenantB` but `$auth_groups` contains
   `/tenants/tenantA`. The regex fails → **HTTP 403**.

## 6. Host resolution

Add to **`C:\Windows\System32\drivers\etc\hosts`** (run editor as Administrator):

```
127.0.0.1 tenantA.localhost
127.0.0.1 tenantB.localhost
127.0.0.1 keycloak.localhost
```

Inside the Docker network, `keycloak.localhost` is resolved to the Keycloak
container via a network alias declared in `docker-compose.yml`. This keeps the
**issuer URL identical for the browser and for oauth2-proxy**, which is
required for OIDC discovery and `iss` claim validation.

## 7. Running the PoC

```bash
# From the repo root:
docker compose up --build
```

Wait until Keycloak logs `Running the server in development mode. DO NOT use this configuration in production.` and reports realm `multitenant` imported.

Then open in a browser:

| URL                                             | Expected                                           |
|-------------------------------------------------|----------------------------------------------------|
| http://tenantA.localhost/headers                | Redirect → Keycloak → login → `X-Tenant-ID: tenantA`, `X-User-ID: usera` |
| http://tenantB.localhost/headers                | Redirect → Keycloak → login → `X-Tenant-ID: tenantB`, `X-User-ID: userb` |
| http://tenantA.localhost/headers (as `userb`)   | **HTTP 403**                                       |
| http://keycloak.localhost:8080/admin            | Keycloak admin console (`admin` / `admin`)         |

### Credentials

| User    | Password | Tenant   |
|---------|----------|----------|
| `usera` | `usera`  | tenantA  |
| `userb` | `userb`  | tenantB  |
| `admin` | `admin`  | (Keycloak master realm admin) |

### Reset

```bash
docker compose down -v   # -v also drops the Keycloak DB volume
```

## 8. What this PoC intentionally does NOT do

- **TLS** — everything is HTTP. Production must terminate TLS at nginx.
- **JWT validation in the app** — the app trusts `X-User-ID` / `X-Tenant-ID`
  because the only path to it is through nginx + oauth2-proxy. In production,
  the app itself must validate the JWT (see `pass_access_token` / resource
  server config).
- **Kubernetes / Istio** — the task scoped this to Docker; the same logical
  topology maps to Istio with a `RequestAuthentication` + `AuthorizationPolicy`
  per tenant, replacing oauth2-proxy with Envoy JWT filters.
- **User self-registration, password reset, MFA** — disabled in the realm export.

## 9. File layout

```
.
├── docker-compose.yml
├── docs/architecture.md            (this file)
├── dummy-web-app/
│   ├── Dockerfile
│   ├── .dockerignore
│   └── ... (existing Spring Boot sources)
├── keycloak/
│   └── realm-export.json           (imported on startup via --import-realm)
├── nginx/
│   └── nginx.conf
└── oauth2-proxy/
    └── oauth2-proxy.cfg
```
