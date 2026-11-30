# LLM gateway (Olla)

The cluster's single LLM chokepoint is [Olla](https://github.com/NatTuck/olla),
running on the gateway host and served by nginx as `https://llm.<base>`.

Related: `notes/initial-setup.md` §4 (bootstrap), `notes/deploy.md` (app
deployment), `notes/topology.md` (roles).

## Layout (per instance)

| Path | Owner / mode | What |
|---|---|---|
| `/usr/local/bin/olla` | root 0755 | pinned release binary |
| `/etc/olla/config.yaml` | root:olla 0640 | rendered from `olla/<instance>/config.yaml.tmpl` |
| `/etc/olla/profiles/` | root 0755 | endpoint profiles shipped with the release |
| `/etc/olla/keys.yaml` | olla 0600 | operator entries + app-managed tenant entries |
| `/etc/olla/app-key` | root 0600 | the app's own key (`OLLA_APP_KEY`), operator entry `kunguru-app` |
| `/etc/olla/dashboard-hash` | root 0600 | dashboard password hash (the password is not stored) |
| `/etc/olla/session-secret` | olla 0600 | dashboard session signing key |
| `/etc/olla/raven-token` | olla 0600 | bearer token for the gateway -> pool hop |
| `/var/lib/olla/usage` | olla 0700 | per-key usage log + daily summaries |
| `olla.service` | systemd | `User=olla`, loopback bind, `ProtectSystem=strict` |

Tracked in this repo: `olla/<instance>/config.yaml.tmpl` (secret-free; the
dashboard hash is substituted on the host). Everything else is host-owned.

Two templates exist:

| Template | Host | What |
|---|---|---|
| `olla/kunguru.net/config.yaml.tmpl` | drongo | the edge gateway behind `llm.kunguru.net` |
| `olla/raven/config.yaml.tmpl` | raven | the local-model pool behind `raven.ferrus.net` |

raven's config was hand-managed until it gained an alias; it is tracked now so
the pool's endpoint priorities and `default-model` are reviewable. It is not a
kunguru instance, so it is applied with `--instance raven` and is not part of
`bootstrap.sh`.

## Model catalogue

- `GET /olla/models` (bearer key) lists model ids with the endpoints that serve
  them. The app maps that to its picker (`server/llm-keys.ts`).
- `model_aliases` in the tracked config defines provider-independent names. Since
  `v0.1.0-kunguru.2` an alias is **also a catalogue entry** (`"alias": true`),
  so the picker discovers `default-model` like any other model. Entries carry the
  target's family/capabilities/context length and report their endpoints'
  health; a down backend shows as offline rather than vanishing.
- An alias target may pin an endpoint: `endpoint-name/model-id`. That is how
  both hops of the `default-model` chain are expressed (see below).
- Olla re-discovers upstream models on an interval and after endpoint recovery;
  the admin "Refresh models" action therefore only restarts tenant WebUIs (and
  re-reads the catalogue).

## The `default-model` chain

```
agent  ->  https://llm.kunguru.net/v1  ->  nginx  ->  drongo olla
                                                       model_aliases:
                                                         default-model:
                                                           - raven/default-model   # pinned to endpoint "raven"
                                                    ->  https://raven.ferrus.net  ->  raven olla
                                                       model_aliases:
                                                         default-model:
                                                           - typhon-8002/deepseek-ai/DeepSeek-V4.1-Flash-1017
                                                           - typhon-8003/realderpz/Swift-1.5-Qwen3.8-27B-FP8
                                                           - pegasus-9931/ukisai/Swift-1.5-Qwen3.8-27B-GGUF:Q4_K_M
                                                           - kraken-8095/qwen3.8-flash-next-unsloth-ud-q5_k_xl
```

The **order** comes from `proxy.load_balancer: "priority"` on raven plus the
four endpoints' `priority` values (8002=100, 8003=90, pegasus=80, kraken-8095=70);
alias list position does not express preference. Only the highest *routable*
priority tier is used, and routable includes busy/warming, so a busy 8002 keeps
the traffic instead of falling through to a healthy 8003.

Both hops are endpoint-pinned, so both are fail-closed: if the target endpoints
are unavailable the request is rejected with 503 rather than routed to some other
backend. Pinned targets also resolve without model discovery, so the chain works
on the first request after a restart.

## Reasoning effort

The agents send `reasoning_effort` on every call, and the backends behind
`default-model` do not agree on what it may be:

| value | DeepSeek V4.1 (8002) | pegasus (llama.cpp) | kraken-8095 |
|---|---|---|---|
| `medium` | **400** | ok | ok |
| `low` | ok | ok | ok |
| `high` | ok | **500** (chat-template error) | ok |
| `"none"` (disable) | **400** | — | — |

`low` is the only value the whole chain accepts, so the instance pins it
(`llm.reasoningEffort`, default `low`) and `scripts/hermes/ensure.sh` converges
three separate settings:

- `agent.reasoning_effort` — the conversation itself.
- `auxiliary.<task>.reasoning_effort` — the side lanes (compression, vision,
  background review, …). They do **not** inherit the agent value; each reads its
  own key, whose built-in default is `""` (= provider default, i.e. the rejected
  value).
- `auxiliary.title_generation.model_upgrade_enabled: false` — the title lane
  disables reasoning in code (`reasoning_config={"enabled": False}` →
  `"none"`), which cannot be overridden by config and which DeepSeek rejects.
  The derived title is kept; the model call is skipped.

This is forced on every provision/repair rather than reconciled, because a
rejected level is a **400 the proxy does not fail over**: the request never
reaches the backends that would accept it, so the agent fails every turn
instead of degrading. That is also why the value has to be checked against the
whole chain, not just the first backend.

If a backend is added to the chain, re-check this table — a new model that
rejects `low` breaks every agent the same way.

The app owns tenant keys; operator keys are never touched.

| Step | What happens |
|---|---|
| provision (create/re-provision/enable) | mint a 32-byte token, converge it as `<user>-next` (`note: "kunguru-users"`), run the provisioning steps (the agent receives the token), then **promote** it to `<user>` and store `sha256` in `accounts.llm_key_hash`. A failed run drops the staged entry, so the old key keeps working. |
| repair | no key rotation |
| reset password | no key rotation (the agent's key is independent of the web/XMPP password) |
| disable | revoke the key (entry removed, DB hash cleared) and stop the agent |
| delete/failed provision | drop the staged entry |

The converge is `scripts/llm/ensure-keys.sh`: it preserves every entry that is
not marked with our note, writes the file atomically (0600 `olla:olla`), and
Olla reloads it on mtime change (≤1s). No restart, no lockout on a bad edit.

The app's own key (`kunguru-app`) is an **operator** entry written by
`ensure-olla.sh`; its token goes into the app's env as `OLLA_APP_KEY`. The app
needs it to read the catalogue.

## Commands

```sh
# converge/check the tracked gateway config
scripts/olla/apply-config.sh --ssh kunguru@drongo --instance kunguru.net --check
scripts/olla/apply-config.sh --ssh kunguru@drongo --instance kunguru.net

# report / repair keys-file drift (app entries vs the DB)
pnpm llm-cleanup-keys
pnpm llm-cleanup-keys --apply

# adopt keys that predate the app owning the file (one-time; dry run first)
pnpm llm-backfill
pnpm llm-backfill --apply

# gateway-side inspection
ssh kunguru@drongo 'sudo /usr/local/bin/olla --security-report'
ssh kunguru@drongo 'sudo journalctl -u olla -n 100 --no-pager'
curl -sS -o /dev/null -w '%{http_code}\n' https://llm.kunguru.net/olla/health   # 401 = up
```

## Version pinning

The gateway is built from the **NatTuck/olla** fork (the auth/usage/dashboard
work lives on its `main`). Deployments install a **release tag**
(`OLLA_VERSION`); `ensure-olla.sh` downloads the linux/amd64 release archive and
installs its binary + `config/profiles`.

To roll a new build: tag the fork (`v*` triggers its release workflow), set
`OLLA_VERSION` in `group.conf`, and re-run
`./scripts/bootstrap/bootstrap.sh --apply --only olla`. The step adopts existing
secrets/config/keys and only replaces the binary.

A host that is not bootstrap-managed (raven) takes the same release artifact
directly:

```sh
ssh nat@raven.ferrus.net
curl -fsSL -o /tmp/olla.tgz \
  https://github.com/NatTuck/olla/releases/download/<tag>/olla_v<version>_linux_amd64.tar.gz
tar -xzf /tmp/olla.tgz -C /tmp/olla-release
sudo install -m 0755 -o root -g root /tmp/olla-release/olla /usr/local/bin/olla
sudo cp -a /tmp/olla-release/config/profiles/. /etc/olla/profiles/
sudo chown -R root:root /etc/olla/profiles
```

Deploy the **binary before the config** on both hosts: the endpoint-pinned alias
targets (`endpoint/model`) are a `v0.1.0-kunguru.2` feature, and an older binary
treats `raven/default-model` as a literal model id, which 404s.

## Upstream hop

The gateway proxies to the local-model pool (`https://raven.ferrus.net`) with a
bearer token read from `/etc/olla/raven-token`. That token is a secret and lives
only on the host. The pool itself runs its own Olla; model ids are native to the
endpoints behind it.

## Notes / caveats

- Bind loopback and terminate TLS in nginx: the key is the only boundary.
- `response_header_timeout` must cover a cold prefill on the largest model (the
  reference instance uses 600s; a 256k turn is ~250-280s). See the fork's
  `docs/spec/edge-cutover.md` for the measurements.
- `dashboard.access_policy` + `dashboard.auth` are required when
  `server.public: true`; the dashboard lives at `/internal/ui/`.
- Usage is logged per key; the admin UI does not read it yet (a `usage`-scoped
  service token would be the way in).
