# Fluxer notes

[Fluxer](https://docs.fluxer.com/operator/) is a self-hosted, Discord-like chat
platform (AGPL). It runs as **one container** (`ghcr.io/fluxerapp/fluxer`) whose
supervisor (`fluxerd`) starts PostgreSQL, the API + worker, the gateway
(WebSocket), the media proxy, search, the bundled LiveKit voice server, and the
web app; all data is in one volume (`/var/lib/fluxer`). On kunguru.net it runs
on the **gateway host** (drongo) as a second messaging platform, in parallel
with Snikket/XMPP.

Related: `notes/initial-setup.md` (bootstrap), `notes/deploy.md` (app deploy),
`notes/snikket-install.md` (the XMPP platform), `notes/topology.md` (roles).

## Where it comes from

- The instance JSON has an optional `fluxer` block:

  ```json
  "fluxer": { "host": "drongo", "domain": "fluxer.kunguru.net" }
  ```

  Absent = no Fluxer on that deployment (its bootstrap step and nginx vhost are
  skipped). `host` must be the gateway host, because the nginx vhost lives
  there.
- Bootstrap reads that block (`INSTANCE=<name>` in `group.conf`, or
  `--instance <name>`) and runs the `fluxer` step only when it is present.
- The secret-free desired config is tracked at `fluxer/<instance>/`
  (`compose.yaml.tmpl`, `fluxer.env.tmpl`) — like `olla/<instance>/` — and
  rendered on the host by `scripts/bootstrap/ensure-fluxer.sh`.

## Layout (per instance, on the gateway host)

| Path | Owner / mode | What |
|---|---|---|
| `/opt/fluxer/compose.yaml` | root 0644 | rendered from `fluxer/<instance>/compose.yaml.tmpl` |
| `/opt/fluxer/fluxer.env` | root 0644 | rendered from `fluxer/<instance>/fluxer.env.tmpl` (no secrets) |
| `fluxer-data` volume → `/var/lib/fluxer` | fluxer uid 65532 | database, uploads, search index, certificates, **`secrets.env`**, `VERSION`, backups |
| `/etc/kunguru/fluxer/admin.env` | root 0600 | the bootstrap-created admin account (`FLUXER_ADMIN_USERNAME`, `FLUXER_ADMIN_PASSWORD`) |
| `/etc/nginx/sites-available/fluxer-<label>` | root 0644 | the reverse-proxy vhost (written by `ensure-nginx.sh`; `<label>` is the first domain label, so `fluxer.kunguru.net` → `fluxer-fluxer`) |

Fluxer generates its own passwords and keys on first start into
`/var/lib/fluxer/secrets.env`; they never leave the machine except in backups.
The admin password is generated once by the bootstrap into
`/etc/kunguru/fluxer/admin.env` (0600) and is **never printed** — read it there.

## Ports

| Port | Exposure | What |
|---|---|---|
| 443 TCP | public (nginx) | web app, API, gateway WebSocket, media, admin panel |
| 80 TCP | public (nginx) | ACME webroot + redirect to HTTPS |
| 7881 TCP | **public, direct** | voice and video (LiveKit) |
| 7882 UDP | **public, direct** | voice and video (LiveKit) |
| 8080 TCP | `127.0.0.1` only | Fluxer's edge in **proxy mode** (nginx's upstream) |

Calls always connect to the machine directly on 7881/7882, even behind a proxy.
Those two ports must also be open in the hosting provider's firewall (OVH for
drongo). Everything else inside the container is loopback-only.

## Config choices

- `FLUXER_EDGE_MODE=proxy` — nginx owns 80/443 on the gateway and terminates TLS
  with the shared wildcard cert (`sitesCert`); Fluxer serves plain HTTP on
  `127.0.0.1:8080`. `FLUXER_EDGE_TRUSTED_PROXIES=private_ranges` (the proxy-mode
  default): Fluxer is containerised, so the edge sees the Docker bridge gateway
  (e.g. `172.17.0.1`), not loopback — narrowing it to `127.0.0.1` would drop the
  real visitor IP.
- Full feature set stays on: voice/video (bundled LiveKit), search (Meilisearch),
  link previews (unfurl), media proxy, web app, admin panel, push.
- `FLUXER_LIVEKIT_NODE_IP=<gateway public IP>` with
  `FLUXER_LIVEKIT_USE_EXTERNAL_IP=false` — drongo has a static public IP and
  Docker's networking confuses STUN auto-detect.
- **No email** → identity mode `username` (chosen at first start; it cannot be
  changed afterwards). Accounts use recovery kits and admin-issued password
  reset links instead of email.
- **Registration closed**: `registration.mode=closed`,
  `admin_registration_urls_enabled=false` (accounts are created by the platform
  only); **captcha off** (`captcha.provider=none`) because nobody can
  self-register; direct messages enabled.
- Backups: `FLUXER_BACKUP_SCHEDULE=daily`, `FLUXER_BACKUP_KEEP=7`,
  `FLUXER_BACKUP_HOUR=3` (inside the volume, under
  `/var/lib/fluxer/backups`).
- `FLUXER_UPDATE_CHECK=false` — upgrades are a deliberate, pinned action.

Operational knobs live in `group.conf` (`FLUXER_VERSION`,
`FLUXER_LIVEKIT_NODE_IP`, `FLUXER_BACKUP_SCHEDULE/KEEP/HOUR`) and are rendered
into `fluxer.env` by the bootstrap.

## First-start setup

`ensure-fluxer.sh` automates it and is idempotent **and resumable**: it does
nothing once `app_public.setup.configured` is true, and each step below tolerates
a previous partial run (the identity step is skipped once locked, the admin
account is adopted if it exists, and a fresh reset link is minted).

The HTTP API is reached through the edge at **`/api/v1/...`** (the edge strips
`/api` and the API mounts its routes at `/v1`); discovery is
`/.well-known/fluxer`.

1. `fluxerd setup-token` → the one-time setup token.
2. `PUT /api/v1/instance/setup/account-identity` `{mode: "username", tag_style:
   "none", setup_token}`.
3. The first **admin** account (`kunguru_admin`, full `*` ACL) is created over
   the operator socket (`fluxerd users create kunguru_admin --admin`, which is
   not captcha-gated), then its password is set through a one-time reset link
   (`fluxerd users reset-link` → `POST /api/v1/auth/reset`, also not
   captcha-gated). The link is `<base>/reset/?token=<token>`. The generated
   password is written to `/etc/kunguru/fluxer/admin.env` (0600) and never
   printed.
4. Using the admin session, `PATCH /api/v1/admin/instance/config`:
   `captcha.provider=none`, `registration.mode=closed`,
   `registration.admin_registration_urls_enabled=false`, direct messages on,
   `app_public.setup.configured=true` (finishes the wizard and retires the setup
   token).

To recover from a wedged first start, the simplest reset is to drop the volume
and re-run: `docker compose down && docker volume rm fluxer-data`, then
`./scripts/bootstrap/bootstrap.sh --apply --only fluxer`.

To re-run after an upgrade or a manual change:

```sh
./scripts/bootstrap/bootstrap.sh --apply --only fluxer
```

## Day-to-day

All commands run on the gateway host as root (or `sudo`), from anywhere with the
compose file:

```sh
cd /opt/fluxer
docker compose ps                          # container health
docker compose exec fluxer fluxerd ps      # every part and its state
docker compose exec fluxer fluxerd health  # exit 0 when every part is ready
docker compose logs fluxer                 # whole log
docker compose exec fluxer fluxerd logs api
```

Health check from outside: `curl -s https://fluxer.kunguru.net/_health` → `OK`.
Instance discovery: `curl -s https://fluxer.kunguru.net/.well-known/fluxer`.

Admin panel: `https://fluxer.kunguru.net/admin` — Fluxer's own login + ACLs.

### Backup

Fluxer backs up the database to the same disk before every upgrade and on the
schedule above. Take one by hand and copy it off the machine:

```sh
docker compose exec fluxer fluxerd backup
docker compose cp fluxer:/var/lib/fluxer/backups ./fluxer-backups
```

Backups include `secrets.env` (all of Fluxer's passwords and keys), so treat
them as secrets. Never put the database on NFS/SMB.

### Upgrade

Fluxer releases have date-time versions. Bump the pin and re-run the step (the
step re-renders the compose file from the template and brings it up):

1. Edit `FLUXER_VERSION` (or the `fluxer/<instance>/compose.yaml.tmpl` pin) —
   the image line in the rendered `compose.yaml` is the one to change.
2. `./scripts/bootstrap/bootstrap.sh --apply --only fluxer`.
3. Check `fluxerd ps` / `fluxerd health`; upgrades take Fluxer offline briefly
   while it backs up the DB and restarts (the apps reconnect by themselves).
4. Never stop it with `docker rm -f` or `kill -9` — `stop_grace_period: 130s`
   lets PostgreSQL shut down cleanly.

### Voice

The bundled LiveKit server runs in the same container. It learns its public IP
from the pinned `FLUXER_LIVEKIT_NODE_IP`. If callers behind restrictive
networks cannot connect directly, configure TURN via
`FLUXER_LIVEKIT_TURN_SERVERS` (a JSON array of `{host, port, protocol, secret}`
objects) — the gateway host already runs `turnserver` on 3478/5349, or point at
another TURN server. To move calls to a separate voice server later, see the
Fluxer "Voice servers" operator page (`FLUXER_LIVEKIT_BUNDLED=false` plus a
server added with `rexctl voice add`).

## Troubleshooting

- **502 from nginx** — Fluxer is not listening on `127.0.0.1:8080`: check
  `FLUXER_EDGE_MODE=proxy` in `/opt/fluxer/fluxer.env`, the published port in
  `compose.yaml` (`127.0.0.1:8080:8080`), and `docker compose ps`.
- **WebSocket `/gateway` fails / app stays offline** — the vhost must forward
  `Upgrade`/`Connection` and keep the connection open; `ensure-nginx.sh` writes
  that (`kunguru-fluxer-upgrade.conf` map + `proxy_read_timeout 3600s`).
- **Registration refused (`REGISTRATION_CLOSED`)** — expected: registration is
  closed and accounts are created by the platform/bootstrap.
- **Lost admin password** — Fluxer cannot email it; create a reset link on the
  host and open it in a browser:

  ```sh
  docker compose exec fluxer fluxerd users reset-link kunguru_admin
  ```

  The link works once for an hour. The same command works for any account.
- **Calls fail while chat works** — ports 7881 TCP / 7882 UDP are not reachable
  from the client (provider firewall, or `FLUXER_LIVEKIT_NODE_IP` wrong). Verify
  `ss -tlnp | grep 7881` and `ss -ulnp | grep 7882` on the gateway host.
- **Certificate errors on the public name** — nginx owns TLS here; check the
  shared wildcard cert (`sitesCert`) and the `fluxer-<label>` vhost rather than
  Fluxer's own ACME (proxy mode does not use it).
- **Disk** — uploads, the search index and DB backups all grow in
  `/var/lib/fluxer`; watch `df` on the gateway host (the volume shares its disk
  with Snikket/Olla/the app).

## Follow-up: agents on Fluxer

Getting agents onto Fluxer (a Hermes Fluxer platform plugin, a per-tenant bot
application and DM channel, Fluxer identity provisioning steps in the
`standard-account` profile, password sync, and a setup page in the app) is a
**separate follow-up** — not implemented yet. This note covers the platform
instance only.
