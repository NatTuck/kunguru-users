# Kunguru servers

## Test instances

| Instance | Public host | User host | Status |
| --- | --- | --- | --- |
| kunguru.net | drongo.kunguru.net | swan (via celedyr) | active |
| ironbeard.com | otter.ferrus.net | goose (via celedyr) | **inactive** — otter VPS is expiring; config kept at `deploy/instances/ironbeard.com.json.inactive` |

The active servers should be accessible via ssh by the given host name from the
dev machine.

## LLM gateway

- Olla (github.com/NatTuck/olla) fronts the local-model pool on
  `raven.ferrus.net`, on the gateway host, served as `llm.<base>`.
- The app mints per-tenant keys into `/etc/olla/keys.yaml`; the gateway's
  secret-free config is tracked at `olla/<instance>/config.yaml.tmpl`.
- See `notes/llm-gateway.md`.
