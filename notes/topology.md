# Deployment topologies

Status: **gateway + user servers is the reference config; one host is supported
and functional (P1), the auth socket is in place (P2), and identity is signed
(P3).** Remaining: the WebUI's per-turn identity (upstream), per-account
isolation (P4), and per-account resource limits. This doc records the topology model, the
single-host requirements, and the constraints current work must respect.

Related: `DESIGN.md` (problem statement), `expanded-design.md` (trust model),
`auth-protocol.md`, `deploy.md`, `initial-setup.md`,
`groups-and-apps.md` §14 (multi-host, deferred).

---

## 1. Roles

| Role | Runs |
|---|---|
| admin app | `kunguru-users` + its SQLite DB — always on the host that runs nginx, because `/internal/auth` is a loopback endpoint for nginx |
| gateway | public nginx/TLS, the auth gate, Snikket, Fluxer, Olla |
| user server | tenant Linux accounts, Hermes agents, WebUIs, tenant apps, static docroots |

Roles may overlap (`DESIGN.md`). A host row's `role` column is informational
(ordering/display only): routing and provisioning resolve hosts by name
(`gatewayHost`, and the optional `snikket`/`fluxer` block's `host`) and by
`sshTarget`. `sshTarget: "localhost"`
means "the host the app itself runs on" — the existing co-located convention in
`server/provision.ts` and `server/nginx.ts`.

The messaging platforms are **optional per deployment**: the instance JSON's
`snikket` and `fluxer` blocks (each `{ "host": "<gateway host>", "domain": ... }`)
decide whether that platform is part of the deployment. Absent block = disabled
(no bootstrap step, no nginx vhost, no provisioning steps). Both blocks, if
present, must name the gateway host — their nginx vhosts live there.

## 2. Configs

### 2.1 Gateway + user servers (reference)

- WireGuard connects the gateway and the user servers.
- Accounts live on a user server; apps bind that server's VPN address; the
  gateway proxies to `<user-server>:<port>` over the VPN.
- Identity is trusted by IP: apps accept `Remote-User`/`Remote-Groups` only from
  the gateway's VPN address (see `auth-protocol.md`).
- Static sites are served by the nginx on the owner's host on
  `PORT_STATIC_SITES` (14000); the gateway forwards to it.
- WebUIs run on the user server and bind its VPN address.

### 2.2 One host (supported; small instances)

All roles on one machine. Sketch (`deploy/instances/`):

```json
{
  "domain": "example.net",
  "cookieDomain": "users.example.net",
  "gatewayHost": "solo",
  "gatewayWgIp": "",
  "snikket": { "host": "solo", "domain": "chat.example.net" },
  "hosts": [{ "name": "solo", "role": "admin", "sshTarget": "localhost" }]
}
```

Other fields (ACME email, cert name, SSH user, LLM endpoint, runtime) are as in
the reference instance; add a `fluxer` block of the same shape to enable Fluxer
(see `notes/fluxer.md`). `gatewayWgIp` is shown empty because
nothing consumes it when every account is co-located; today's validator still
requires a value (P1 makes it conditional).

What runs where:

- the admin app, nginx, Snikket, and Olla on the host;
- every account on the same host; apps and WebUIs bind `127.0.0.1`;
- no WireGuard is needed (a single host has no peers to reach);
- account routes proxy to `127.0.0.1:<port>` (`upstreamHost("localhost")`
  already maps this);
- static sites are served by the **gateway vhost** from
  `/home/<owner>/www/<label>` — the gateway host's static script runs in
  directories+ACLs mode (`KUNGURU_STATIC_LISTEN=0`) and no `:14000` listener is
  created;
- `users.<base>`, TLS, and certificates are unchanged; the retired `.users.`
  subtree returns 404 (no redirects).

One host is now functional end to end:

- host operations on a `localhost` host run **locally** (`sudo -n env -i … bash
  -s`) — no ssh-to-self, no key setup;
- `gatewayWgIp` may be empty (it is required only when a host is not local);
  `gatewayHost` and each platform block's `host` must name a host in `hosts`;
- bootstrap skips WireGuard when the inventory has one host (or
  `SKIP_WIREGUARD=1`);
- `pnpm hosts-prune --apply` disables host rows that are no longer in the
  config (for a two-host → one-host conversion);
- templates: `deploy/instances/single.example.json`,
  `scripts/bootstrap/group.conf.single.example`.

Already true in the code: host resolution, loopback upstreams, co-located bind
addresses and trusted proxy, local static serving, and the reconcile split
between gateway routes and host docroots.

## 3. Trust boundary (decision needed)

`expanded-design.md` says OS-native account permissions are the boundary
between tenants. That is the **filesystem** boundary. Network isolation is a
separate axis, and it depends on the topology.

On one host every tenant shares the network namespace with the gateway and with
the other tenants, so loopback is not a trust boundary:

- **impersonation** — tenant A connects to tenant B's app port with
  `Remote-User: B`; the app trusts `127.0.0.1` and acts as B;
- **auth authority** — `/internal/auth` is `127.0.0.1:3030`; a tenant that binds
  that port while the app is down becomes nginx's auth authority and can assert
  any identity to any app;
- **WebUI** — the third-party WebUI trusts the header by proxy IP and cannot
  verify a signature;
- **port squatting** — a tenant binds another account's free port and receives
  that account's proxied traffic (this exists on a user server too; it is easier
  and more consequential on one host).

Options:

| | What | Cost |
|---|---|---|
| T1 | Cooperative-only one host: document that accounts on a one-host instance must trust each other | none; contradicts the stated isolation boundary unless made explicit |
| T2 | Auth socket + signed identity: **done** (P2 + P3). `/internal/auth` is nginx-only, and a per-request Ed25519 token (`aud` = host) lets apps verify identity instead of trusting a peer address. The third-party WebUI cannot verify it yet (upstream). | contained + medium |
| T3 | Per-account network namespaces/containers: true parity | large, out of scope |

Recommendation: **T1 + the auth socket now** (documented, and the socket is a
hardening in both configs), **signed identity alongside Phase 3** (it pairs with
`Remote-Groups`/`SOUL.md`/WebUI identity), **T3 deferred**. If one-host
instances are meant for mutually untrusted accounts, T1 alone is not enough —
say so before calling one host "safe".

## 4. Constraints for current work (do not break one host)

Any change on `feature/groups` (Phase 2b/3) must keep these true:

1. Resolve hosts from the `hosts` table/config; never hardcode a second host, a
   VPN address, or `10.10.1.x`. Derive addresses from `sshTarget`.
2. Treat `sshTarget === "localhost"` as "the app's own host" everywhere:
   loopback bind addresses, trusted proxy, static serving, reconcile, bootstrap.
3. Do not make the gateway's peer-IP check the *only* identity mechanism in a
   way that cannot later be replaced by a signed token: keep the
   `/internal/auth` response shape and the nginx injection point separable.
4. Do not require WireGuard or ssh-to-self in new steps.
5. Static sites: keep the "docroot served by the gateway vhost" path working;
   never reintroduce a loopback listener for co-located sites.
6. Ports stay the deterministic `11000/12000/13000 + id` (plus static `14000`);
   no per-host constants that only work when the app is remote.
7. Do not assume there are two or more hosts, or that the gateway is not also a
   user server, anywhere in routes/auth/provisioning/reconcile.
8. Anything new that runs per account must be memory-bounded: one host runs the
   auth app + gateway + Snikket + Olla + every agent.

## 5. P1 status

Done: optional `gatewayWgIp` (required only when a host is not local),
`gatewayHost` and the platform blocks' `host` validated against `hosts`, local
transport for
`sshTarget: localhost`, bootstrap skipping WireGuard on a single host (or
`SKIP_WIREGUARD=1`), `pnpm hosts-prune`, and the single-host templates.

Done in P2: `/internal/auth` on a root-created unix socket
(`runtime.authSocket`, tmpfiles.d; nginx only), so a local tenant can neither
reach nor squat the auth authority.

Done in P3: `/internal/auth` also mints a 60-second EdDSA JWT (`sub`, `grp`,
`aud` = the requested host, `iss`, `exp`), nginx forwards it as
`X-Kunguru-Identity`, and the public key is served at `/api/identity-key` and
provisioned into the skill. Apps that verify it are safe even when co-located
with other tenants; the WebUI cannot verify it (upstream).

Still open: per-account resource limits (app-slot units exist, no limits yet)
and the WebUI's per-turn identity.

## 6. Phases

- **P1 — functional one host** (done): config, transport, bootstrap, host
  pruning, templates, docs.
- **P2 — auth socket** (done, both configs).
- **P3 — signed identity** (done).
- **P4 — per-account isolation** (deferred).

## 7. Touchpoints

- `server/config.ts` — conditional `gatewayWgIp`
- `server/transport/run.ts` — local exec
- `server/inventory.ts`, `server/provision.ts` — co-located handling (already)
- `server/nginx.ts` — local static serving (already); auth socket target
- `scripts/bootstrap/bootstrap.sh` + `group.conf.example`
- `scripts/nginx/ensure-user-sites.sh`, `ensure-user-static.sh` (already)
- `deploy/instances/`, `notes/initial-setup.md`, `notes/deploy.md`
- `notes/auth-protocol.md` — topology caveat
- `server/identity.ts` — the signing key, token minting, and verification helper
- `GET /api/identity-key`, `X-Kunguru-Identity` in the gateway vhost

## 8. Verification (P1)

Fresh single-host VM/container, with no SSH keys and no WireGuard:

- bootstrap `--check` / `--apply` with a one-host `group.conf`;
- app start; create and provision an account;
- `<account>.<base>`, `<account>-dev.<base>`, `<account>-agent.<base>`;
- a public and a `require_auth` static site (served by the gateway vhost);
- a disabled owner returns 403; `.users.` hosts return 404; deleting the last
  site on the host converges; a failed host reconcile drops its routes;
- `gatewayWgIp` omitted from the instance JSON.

## 9. Decisions

1. **Trust posture — mostly resolved.** The auth socket (P2) and signed
   identity (P3) are done for apps that verify; the WebUI remains header/IP
   based until upstream forwards/validates the token, and true network isolation
   (T3) is still deferred.
2. **Local transport — resolved:** a `localhost` host runs locally, no
   ssh-to-self.
3. **WireGuard-capable path — resolved:** kept; not required when every host is
   local, so a user server can be added later without changing the app.
4. **Host role — resolved:** the one host keeps role `admin` (role is
   informational).
