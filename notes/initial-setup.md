
# Initial setup for a new group of servers

How to bring a fresh group of servers to the point where user provisioning can start.
Drives the scripts under `scripts/bootstrap/` (see also `notes/expanded-design.md` →
"Initial-install bootstrap").

## Group model

- One **hub** machine (the public gateway; runs WireGuard hub + nginx + Snikket + Olla).
- One or more **lanpeer** machines reachable from the hub over an existing WG peer LAN
  (no local WireGuard) — e.g. `goose` at `10.0.1.2` behind a peer gateway.
- Future direct spokes (`role=peer`) dial the hub with their own WireGuard interface.
- The orchestrator runs from ANY controller with passwordless ssh to the group; it does
  **not** need to be the host the web app runs on.

## Premises

- Each server runs Debian 12/13 and has a `kunguru` account (or one will be created) with
  passwordless sudo and passwordless ssh to the other servers in the group.
- DNS already points the public hostnames at the hub's public IP:
  - Snikket primary `chat.<base>` plus `groups.chat.<base>` and `share.chat.<base>`
    (e.g. `chat.ironbeard.com`, `groups.chat.ironbeard.com`, `share.chat.ironbeard.com`).

## Prerequisites (operator)

1. Controller can `ssh` to each server as an initial sudo user (`INIT_SSH_USER`, e.g.
   `nat`) whose key is already authorized. Add `~/.ssh/config` aliases so the names in
   `HOST_SSH` resolve (ProxyJump etc. lives here, not in the scripts).
2. Decide a Snikket admin/Let's Encrypt email.

## 1. Inventory

```sh
cp scripts/bootstrap/group.conf.example scripts/bootstrap/group.conf   # gitignored
$EDITOR scripts/bootstrap/group.conf
```

Fill at minimum:

| Var | Meaning |
| --- | --- |
| `BOOTSTRAP_SSH_USER` | target account on each server (default `kunguru`) |
| `INIT_SSH_USER` | sudo-capable account used once to grant ssh access |
| `CONTROLLER_SSH_KEY` | this controller's public key to authorize |
| `PUBLIC_IP`, `PUBLIC_FQDN` | hub's public IP and hostname |
| `INSTANCE` | which `deploy/instances/<name>.json` decides the platforms (required; no default) |
| `WG_IFACE/HUB_IP/SUBNET/PORT` | existing hub interface facts (adopted, never rebuilt) |
| `SNIKKET_ADMIN_EMAIL` | Snikket admin email (**email required**; host + domain come from the instance JSON's `snikket` block) |
| `SNIKKET_TWEAK_*_PORT` | Snikket web ports behind nginx (5080/5443) |
| `FLUXER_VERSION`, `FLUXER_LIVEKIT_NODE_IP`, `FLUXER_BACKUP_*` | Fluxer operational knobs (host + domain come from the instance JSON's `fluxer` block; see `notes/fluxer.md`) |
| `OLLA_HOST/DOMAIN/PORT` | gateway host, public HTTPS name (e.g. `llm.kunguru.net`), local port behind nginx |
| `OLLA_VERSION` | gateway release tag to install (github.com/NatTuck/olla) |
| `OLLA_CONFIG_TEMPLATE` | tracked config template to render (e.g. `olla/kunguru.net/config.yaml.tmpl`) |
| `OLLA_UPSTREAM_NAME/URL/TOKEN` | the pool the gateway proxies to; the token is a secret (untracked `group.conf`) |
| `HOST_ROLES`, `HOST_SSH`, `HOST_PEER_IP` | per-host role (`hub`/`lanpeer`/`peer`), ssh address, hub-facing IP |

The `snikket` and `fluxer` **blocks** in the instance JSON decide whether those
platforms are part of the deployment (absent = disabled, and bootstrap skips
that step); see `deploy/instances/README.md` and `notes/fluxer.md`.

## 2. Inspect before touching

```sh
./scripts/bootstrap/bootstrap.sh --check
```

Prints distro/sudo/wg/docker/nginx/Snikket state for every host (unreachable hosts
show up as such until ssh-access runs).

## 3. Run the bootstrap

Run each step or the whole thing — every step is idempotent and safe to re-run:

```sh
# (a) grant the controller key to kunguru@ on every host (creates kunguru if missing)
./scripts/bootstrap/bootstrap.sh --apply --only ssh-access

# (b) adopt/verify the WireGuard hub + hub->peer reachability
./scripts/bootstrap/bootstrap.sh --apply --only wireguard

# (c) stand up Snikket (installs/starts docker, pulls images, converges /etc/snikket)
#     only when the instance JSON has a `snikket` block
./scripts/bootstrap/bootstrap.sh --apply --only snikket

# (c2) stand up Fluxer (full instance: voice/video, search, unfurl, web app,
#      admin panel; proxy mode behind nginx; automated first-start setup)
#      only when the instance JSON has a `fluxer` block -- see notes/fluxer.md
#      The Fluxer admin account is the app's default admin user `kunguru`
#      (bootstrap-only password in /etc/kunguru/fluxer/admin.env); the step also
#      mints the app's full-capability admin API key into
#      /etc/kunguru/fluxer/api-key.env -- copy it to the app env as
#      FLUXER_API_KEY (like OLLA_APP_KEY).
./scripts/bootstrap/bootstrap.sh --apply --only fluxer

# (d) stand up the Olla LLM gateway (binary + /etc/olla config/keys/secrets;
#     prints the one-time dashboard password and OLLA_APP_KEY -- record them)
./scripts/bootstrap/bootstrap.sh --apply --only olla

# MANUAL: free host :80/:443 on the hub.
# The scripts never manage other services' containers. If anything else binds
# 80/443 (e.g. a dockerized mail stack that auto-started with the docker daemon),
# stop it and set restart=no yourself before the nginx step, or nginx cannot bind.

# (e) nginx takes over 80/443 (removes the legacy wg DNAT of :80/:443, backs up wg0.conf)
./scripts/bootstrap/bootstrap.sh --apply --only nginx
```

Full idempotent pass (no cert waiting): `./scripts/bootstrap/bootstrap.sh --apply`.

## 4. Olla (LLM gateway)

`ensure-olla.sh` stands up the LLM chokepoint (github.com/NatTuck/olla) on the
hub. It is the single OpenAI-compatible endpoint (`https://<OLLA_DOMAIN>/v1`)
that hosted Hermes agents point at: per-tenant keys (minted by the app) carry
model/provider allow-lists, rate/concurrency limits, and daily token quotas, and
usage is logged per key. Model aliases (`model_aliases`) enable transparent
model swaps.

Bootstrap converges the gateway and its host-owned secrets:

- `/etc/olla/config.yaml` — the instance's tracked template, rendered with the
  dashboard password hash (0640 root:olla);
- `/etc/olla/keys.yaml` — operator entries (the app's `kunguru-app` key) plus the
  app-managed tenant entries (0600 olla);
- `/etc/olla/dashboard-hash`, `/etc/olla/session-secret`, `/etc/olla/app-key`,
  `/etc/olla/raven-token` (the upstream bearer token) — 0600;
- `olla.service` (User=olla, loopback bind).

It prints two one-time values: the dashboard password and `OLLA_APP_KEY`. Copy
`OLLA_APP_KEY` into the app's env file; the dashboard password itself is never
stored (only its hash).

1. Point DNS: add `OLLA_DOMAIN` -> `$PUBLIC_IP`.
2. Run the step (idempotent, safe to re-run):
   `./scripts/bootstrap/bootstrap.sh --apply --only olla`
   Record the printed dashboard password and `OLLA_APP_KEY`.
3. Issue a Let's Encrypt cert. certbot owns the gateway name; the vhost answers
   ACME from `/var/www/certbot`:
   `ssh kunguru@<hub> "sudo certbot certonly --webroot -w /var/www/certbot -d <OLLA_DOMAIN> --agree-tos -m <email> -n"`
   then converge nginx to the HTTPS vhost:
   `./scripts/bootstrap/bootstrap.sh --apply --only nginx`
4. Set the upstream + aliases in the tracked config:
   - `discovery.static.endpoints` lists the pool the gateway proxies to (e.g.
     `https://raven.ferrus.net`, type `openai-compatible`, bearer token read from
     `/etc/olla/raven-token`). Upstream credentials never live in the repo.
   - `model_aliases.default-model` is the provider-independent name agents send;
     repoint it to change the cluster default without touching agents. Because it
     is not an endpoint model it does NOT appear in the model catalogue, so the
     app surfaces `HERMES_MODEL` in the model picker explicitly
     (`server/routes.ts`).
   - Apply or check the tracked config:
     `scripts/olla/apply-config.sh --ssh kunguru@<gateway> --instance <name> [--check]`
5. Tenant keys are minted by the app at provisioning (`server/llm.ts`) and
   converged into `keys.yaml` by `scripts/llm/ensure-keys.sh`, which preserves
   operator entries. `pnpm llm-cleanup-keys` reports/repairs drift; a one-time
   `pnpm llm-backfill` adopts keys that predate the app.

Smoke test:

```sh
curl -sS -o /dev/null -w '%{http_code}\n' https://<OLLA_DOMAIN>/olla/health   # 401 without a key
curl -sS https://<OLLA_DOMAIN>/v1/models -H "Authorization: Bearer <key>"      # 200
```

## 5. Certificates

Snikket's own cert-manager is the single ACME owner for the Snikket hostnames; nginx
terminates TLS using those certs. The cert-manager retries on its own schedule (startup +
hourly anacron), so normally nothing to do — wait and then enable HTTPS.

To force **exactly one** attempt right after wiring nginx (never loop — this is a real
Let's Encrypt request):

```sh
ssh kunguru@<hub> "docker exec snikket-certs /bin/bash /etc/cron.daily/certbot"
```

When the live cert exists, converge nginx to the HTTPS vhost (idempotent):

```sh
./scripts/bootstrap/bootstrap.sh --apply --only nginx        # or: --apply --wait-certs
```

## 6. Verify

```sh
curl -sI  https://chat.ironbeard.com/          # 301/302 from nginx -> Snikket portal
echo | openssl s_client -servername chat.ironbeard.com -connect chat.ironbeard.com:443 \
  | openssl x509 -noout -subject -dates        # CN=chat.ironbeard.com
curl -sS -o /dev/null -w '%{http_code}\n' https://llm.kunguru.net/olla/health  # 401 = up + auth on
curl -s https://fluxer.kunguru.net/_health                                      # OK (when the instance has a fluxer block)
./scripts/bootstrap/bootstrap.sh --check
```

## 7. Snikket admin account

Snikket creates its admin via an invitation link (mailed/served by the container). To
print one:

```sh
docker exec snikket create-invite --admin --group default
```

## Single-host variant (one server)

For a small instance, all roles run on one machine (see `notes/topology.md` §2.2
for the model and the trust caveat). Differences from the group runbook:

- `group.conf` has **one** host, with `HOST_ROLES` role `hub`; set
  `SNIKKET_ADMIN_EMAIL` and `OLLA_HOST` for that host, and point the instance
  JSON's `snikket`/`fluxer` blocks' `host` at it. There are no peers, so
  `HOST_PEER_IP` is unused.
- The bootstrap skips the WireGuard steps automatically when the inventory has
  one host (or when `SKIP_WIREGUARD=1`); keep `WG_IFACE` set for the nginx step,
  the other `WG_*` variables are unused. `--only wireguard` still runs them
  explicitly if a tunnel is wanted.
- The instance JSON has one host with `sshTarget: "localhost"`, and
  `gatewayHost` plus each platform block's `host` (e.g. `snikket.host`) name it;
  `gatewayWgIp` may be empty (see
  `deploy/instances/single.example.json`).
- Host operations run locally as the app user with passwordless `sudo`; no
  ssh-to-self or key setup is needed.
- `users.<base>`, the wildcard certificate, and Snikket/Olla on loopback are
  identical to the group setup.

## Rollback / recovery notes

- Before the nginx step, `ensure-nginx` saved the original WireGuard config at
  `/etc/wireguard/wg0.conf.bootstrap.bak` and only stripped the :80/:443 DNAT commands
  (MASQUERADE/forwarding and peers are untouched). Restore the backup + re-add the
  `iptables -t nat -A PREROUTING ... --dport 80/443 ... DNAT` rules to undo the cutover.
- Snikket is plain Docker under `/etc/snikket` (`docker compose up -d` / `down`).
- Olla is a systemd service (`olla.service`) with config/keys/profiles under
  `/etc/olla` and usage under `/var/lib/olla`. Remove with
  `systemctl disable --now olla`, `rm -rf /etc/olla /var/lib/olla`, drop the
  `olla-<name>` nginx site (or unset `OLLA_DOMAIN` and re-run the nginx step),
  and `certbot delete --cert-name <OLLA_DOMAIN>` if its cert should go too.
- nginx config lives in `/etc/nginx/sites-available/snikket-<domain>`,
  `olla-<name>` (when OLLA_DOMAIN is set) and `kunguru-reject-https` (the
  latter rejects unknown HTTPS SNI).
