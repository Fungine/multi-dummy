# Multi-tenant OIDC PoC

Proof-of-concept showing per-host multi-tenancy with Keycloak + oauth2-proxy + nginx in
front of a plain Spring Boot app. Each tenant has its own hostname, its own cookie, and
its own oauth2-proxy instance. Users outside a tenant's group cannot access that tenant,
even if they are authenticated in Keycloak.

> This README covers the edge / auth components only. The downstream app
> (`dummy-web-app`) is deliberately out of scope — it just echoes the headers it receives
> so you can see what the edge injected.

## Topology

```
                           ┌──────────────────────────────────────────┐
 browser                   │                Docker network (edge)     │
 ────────                   │                                          │
                            │   ┌────────────────────┐                 │
 tenantA.localhost ─┐       │   │ oauth2-proxy-      │                 │
 tenantB.localhost ─┼──►  nginx │   tenantA :4180    │─┐               │
 auth.localhost    ─┘   :80 │   ├────────────────────┤ │               │
                            │   │ oauth2-proxy-      │ │  auth_request │
                            │   │   tenantB :4180    │─┘  + /oauth2/*  │
                            │   ├────────────────────┤                 │
                            │   │ keycloak :8080     │◄── OIDC backchannel
                            │   ├────────────────────┤                 │
                            │   │ dummy-web-app      │◄── authenticated
                            │   │   :8080            │    requests
                            │   └────────────────────┘                 │
                            └──────────────────────────────────────────┘
```

All three public hostnames resolve to the same nginx container. Nothing is published on
the host except nginx :80 — Keycloak, both oauth2-proxies, and the app are reachable
only inside the Docker network.

## Components

### nginx — single edge, three server names

[nginx/nginx.conf](nginx/nginx.conf) is the only process listening on the host. It does
three things:

1. **Keycloak passthrough.** `server_name auth.localhost` proxies straight to
   `keycloak:8080`. The browser sees Keycloak at a real hostname (`http://auth.localhost`)
   rather than a Docker service name, so OIDC issuer/redirect URLs line up with what the
   browser actually requests.
2. **Per-tenant auth_request.** For `tenantA.localhost` / `tenantB.localhost`, every
   request hits `location = /oauth2/auth` as a sub-request. That sub-request is routed,
   via the `$oauth2_upstream` map, to the tenant's own oauth2-proxy. 401 → redirect to
   sign-in; 202 → forward upstream; 403 → stay 403 (wrong tenant, see below).
3. **Header injection.** After a successful `auth_request`, nginx sets
   `X-User-Id` from `X-Auth-Request-Preferred-Username` and `X-Tenant-Id` from the
   `$expected_tenant` map. The app never sees the raw OIDC token.

A few subtleties that are load-bearing and easy to get wrong:

- **`$host` is lowercased by nginx**, so every `map` key in the config is lowercase even
  though Keycloak and the app display the hostnames with capital A/B.
- **`resolver 127.0.0.11` + variable `proxy_pass`.** nginx would normally resolve
  upstreams at startup and fail if a service isn't up yet (it is not, because of a
  circular dependency — see below). Using Docker's embedded DNS and putting the
  upstream hostname in a variable forces per-request resolution, so nginx boots cleanly.
- **No `if` block for tenant enforcement.** nginx `if` runs in the *rewrite* phase,
  which is before `auth_request`, so any attempt to inspect the groups claim with `if`
  always fires against an empty value and returns 403 for everyone. Tenant enforcement
  is therefore pushed down into oauth2-proxy — see next section.

### oauth2-proxy — two instances, one per tenant

[oauth2-proxy/oauth2-proxy-tenantA.cfg](oauth2-proxy/oauth2-proxy-tenantA.cfg) and
[oauth2-proxy/oauth2-proxy-tenantB.cfg](oauth2-proxy/oauth2-proxy-tenantB.cfg) are
near-identical. The only meaningful per-tenant differences are:

```
allowed_groups     = ["/tenants/tenantA"]
whitelist_domains  = ["tenanta.localhost", "auth.localhost"]
```

`allowed_groups` is what makes cross-tenant access fail with 403: oauth2-proxy checks
the `groups` claim of the ID token against this list on every `/oauth2/auth` call. A
user who is authenticated but not in `/tenants/tenantA` gets 403 from the tenantA
proxy, and nginx — which treats 401 as "redirect to sign-in" but passes 403 through
verbatim — returns 403 to the browser. One user, two tenants, one cookie per tenant: a
user authenticated on tenantA still has to sign in again when they visit tenantB
(separate oauth2-proxy, separate cookie, separate OIDC session from the app's point of
view — Keycloak itself will silently re-issue a token via SSO).

Other non-obvious settings:

- **`skip_oidc_discovery = true`** with explicit `login_url`, `redeem_url`,
  `oidc_jwks_url`. Discovery would hit `http://auth.localhost/...` from inside the
  container, which resolves to nginx, which needs oauth2-proxy to be up to handle
  `/oauth2/*` — circular. We break the cycle by pointing backchannel URLs directly at
  `http://keycloak:8080/...` and only sending the browser-visible `login_url` through
  `auth.localhost`.
- **`scope = "openid"`** and not the oauth2-proxy default `openid profile email`. The
  realm only exposes a single client scope (`tenant-groups`) which carries `groups`,
  `preferred_username`, `email`, and the `aud` mapper — requesting `profile` would
  fail with `invalid_scope`.
- **`set_xauthrequest = true`** so nginx can pull the authenticated identity out of
  the sub-request response headers (`X-Auth-Request-Preferred-Username` → `X-User-Id`).
  Note: `X-Auth-Request-User` for the `keycloak-oidc` provider is the `sub` claim
  (a UUID), not the username — this is the reason the config uses the
  `preferred_username` header instead.
- **`upstreams = ["static://202"]`.** This instance is only used for `auth_request` and
  `/oauth2/*` endpoints; nginx handles the real upstream. `static://202` just makes
  oauth2-proxy return 202 instead of attempting a real upstream proxy.

### Keycloak — one realm, one client, tenants as groups

[keycloak/realm-export.json](keycloak/realm-export.json) defines a `multitenant` realm
with:

- A single OIDC client `oauth2-proxy` (shared by both tenant proxies — the tenant
  boundary lives in `allowed_groups`, not in separate clients).
- Two users, `usera` / `userb`, in groups `/tenants/tenantA` and `/tenants/tenantB`.
- One client scope `tenant-groups` containing four protocol mappers:
  - `groups` — full group path, claim name `groups` (matches
    `oidc_groups_claim` in the proxy).
  - `preferred_username` — so the username is in the ID token.
  - `email` — oauth2-proxy requires an email claim even when you only care
    about username.
  - `audience` — an `oidc-audience-mapper` adding `oauth2-proxy` to `aud`, without
    which oauth2-proxy rejects tokens with *"audience claims [aud] do not exist"*.

Keycloak runs in `start-dev --import-realm` mode with the embedded H2 DB. The realm is
only imported when the DB is empty, so after editing `realm-export.json` you need to
force-recreate the container to wipe H2:

```
docker compose up -d --force-recreate keycloak
```

## Request flow

### First visit to `tenantA.localhost/headers`

1. Browser → nginx (`tenantA.localhost`). `location /` triggers `auth_request /oauth2/auth`.
2. nginx → `oauth2-proxy-tenantA:4180/oauth2/auth`. No cookie → **401**.
3. nginx catches 401 via `error_page` and returns a 302 to `/oauth2/start?rd=...`.
4. Browser → `oauth2-proxy-tenantA`, which 302s to Keycloak authorize endpoint on
   `auth.localhost`.
5. Browser → nginx(`auth.localhost`) → Keycloak. User logs in as `usera`.
6. Keycloak 302s to oauth2-proxy's callback. oauth2-proxy exchanges the code for tokens
   directly against `http://keycloak:8080/...` (backchannel — not through nginx), checks
   `groups` against `allowed_groups`, and sets its session cookie on `tenantA.localhost`.
7. Final 302 back to `/headers`. Now the `auth_request` sub-request succeeds with 202,
   nginx injects `X-User-Id: usera` and `X-Tenant-Id: tenantA`, and proxies to
   `dummy-web-app`.

### Cross-tenant attempt

`usera` (already authenticated on tenantA) visits `tenantB.localhost/headers`. No
tenantB cookie yet, so nginx redirects to `/oauth2/start` on the tenantB proxy. Keycloak
silently re-issues an ID token via SSO (same realm session). Back at the tenantB proxy,
the token's `groups` claim is `["/tenants/tenantA"]`, which is not in
`allowed_groups = ["/tenants/tenantB"]` → **403**. nginx passes the 403 through.

### Logout

The app builds a logout URL that chains two steps:

```
/oauth2/sign_out?rd=<keycloak end-session URL>
```

oauth2-proxy clears its cookie, then 302s to Keycloak's end-session endpoint, which
terminates the SSO session and bounces back to `/headers`. Without the Keycloak hop,
logging out of oauth2-proxy only clears its cookie and Keycloak silently logs the user
straight back in on the next request. Keycloak 18+ requires either `id_token_hint` or
`client_id` on the end-session URL — we use `client_id=oauth2-proxy`.

## Running it

```
docker compose up -d --build
```

Then add to your hosts file (resolution is via `127.0.0.1` → nginx):

```
127.0.0.1  tenantA.localhost tenantB.localhost auth.localhost
```

- `http://tenantA.localhost/headers` — log in as `usera` / `usera`.
- `http://tenantB.localhost/headers` — log in as `userb` / `userb`.
- `http://auth.localhost/` — Keycloak admin console (`admin` / `admin`).

## What's intentionally out of scope

- HTTPS. Everything is plain HTTP with `cookie_secure = false`; fine for a PoC, not
  fine for anything else.
- Persistent Keycloak storage. H2 is wiped on force-recreate by design so realm edits
  re-apply.
- Rate limiting, WAF, audit logging — nginx is doing one job here.
- The downstream app. `dummy-web-app` exists only to render the headers it received
  so you can verify the edge did its job; its internals are not part of the architecture.
