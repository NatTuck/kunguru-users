# Kunguru servers

## Test instances

| Instance | Public host | User host | Status |
| --- | --- | --- | --- |
| kunguru.net | drongo.kunguru.net | swan (via celedyr) | active |
| ironbeard.com | chipmunk.ironbeard.com | goose (via celedyr) |       |

The active servers should be accessible via ssh by the given host name from the
dev machine.

## LLM gateway

- Olla (github.com/NatTuck/olla) fronts the local-model pool on
  `raven.ferrus.net`, on the gateway host, served as `llm.<base>`.
- The app mints per-tenant keys into `/etc/olla/keys.yaml`; the gateway's
  secret-free config is tracked at `olla/<instance>/config.yaml.tmpl`.
- See `notes/llm-gateway.md`.

## Messaging platforms

- XMPP: Snikket on the gateway host, `chat.<base>` (see `notes/snikket-install.md`).
- Fluxer: `fluxer.kunguru.net` on the gateway host (drongo) — see
  `notes/fluxer.md`. Its secret-free config is tracked at
  `fluxer/<instance>/`. Live on kunguru.net since 2026-12-30 (username
  identity, registration closed, captcha off, admin `kunguru_admin`; the
  password is on drongo in `/etc/kunguru/fluxer/admin.env`). Agent integration
  is a follow-up.
- Both are optional per instance: the instance JSON's `snikket` / `fluxer`
  block decides whether that platform is part of the deployment.
