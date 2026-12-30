# Instance configs

Each `<name>.json` is a deployment identity (domain, host list, LLM gateway
endpoint, and the optional `snikket` / `fluxer` platform blocks — see below).
Select one with `KUNGURU_INSTANCE=<name>`; there are no built-in defaults, and a
missing file or field refuses to start. No secrets live here — they stay in the
host's env file (the Olla app key) and in the gateway's keys file.

| File | Topology |
|---|---|
| `single.example.json` | One host: admin app + gateway + user server, no WireGuard. |
| `kunguru.net.json` | Gateway (drongo) + user server (swan) over WireGuard. |
| `ironbeard.com.json.inactive` | **Inactive.** Old two-host test instance (otter VPS expiring); kept as a record only, not loadable. |

`runtime.authSocket` (e.g. `/run/kunguru-users/auth.sock`) moves the nginx auth
subrequest to a unix socket — recommended, and required for a clean one-host
deployment. Install `deploy/kunguru-users.tmpfiles` first (see `notes/deploy.md`
§4a).

A single-host config may omit `gatewayWgIp`; it is required as soon as a host is
not `sshTarget: "localhost"`. `gatewayHost` and each platform block's `host`
must name a host in `hosts`. See `notes/topology.md`.

## Platform blocks (`snikket`, `fluxer`)

Both are optional and have the same shape:

```jsonc
"snikket": { "host": "drongo", "domain": "chat.kunguru.net" },     // XMPP (Snikket)
"fluxer":  { "host": "drongo", "domain": "fluxer.kunguru.net" }    // Fluxer
```

- **Absent block = that platform is disabled** for the deployment: bootstrap
  skips its step, its nginx vhost is not written, and provisioning skips its
  steps.
- Both `host` and `domain` are required inside a block.
- `host` must name a host in `hosts` **and be the gateway host**: the platform's
  nginx vhost is rendered on the gateway (see `notes/fluxer.md` and
  `notes/snikket-install.md`).
- The old flat keys `snikketHost` / `xmppDomain` were replaced by the `snikket`
  block; a config that still has them is refused at startup with a message
  naming the block.
- Bootstrap picks the instance by `INSTANCE=<name>` in `group.conf` (or
  `--instance <name>`; required, no default), and runs the `snikket`/`fluxer`
  steps only when the corresponding block is present. The Fluxer operational
  knobs (`FLUXER_VERSION`, `FLUXER_LIVEKIT_NODE_IP`,
  `FLUXER_BACKUP_SCHEDULE/KEEP/HOUR`) stay in `group.conf`; the secret-free
  desired config is tracked at `fluxer/<instance>/` (like `olla/`).

## `llm` block (Olla gateway)

```jsonc
"llm": {
  "apiUrl": "http://127.0.0.1:40114",   // Olla on the gateway host (loopback)
  "baseUrl": "https://llm.<domain>/v1", // what Hermes agents are pointed at
  "providers": ["raven"],               // endpoints a tenant key may use
  "model": "default-model",             // Olla model alias (tracked in olla/<instance>/)
  "reasoningEffort": "low",             // agent.reasoning_effort (optional; defaults to "low")
  "keysFile": "/etc/olla/keys.yaml",    // the file the app converges
  "keyPolicy": { "maxConcurrent": 16, "requestsPerMinute": 600, "tokensPerDay": 0 }
}
```

`reasoningEffort` is forced on every provision and repair rather than
reconciled: a level the default model's backend rejects comes back as a 400 the
gateway does not fail over, so the agent fails every turn instead of degrading.
It must be one of `minimal|low|medium|high|xhigh|max|ultra` — the levels Hermes
knows. Keep it at `low` unless every backend behind the alias accepts the value
you pick; `medium` breaks DeepSeek V4.1 and `high` breaks the llama.cpp chat
template on pegasus.

The app mints a per-account key, stores only its sha256 in
`accounts.llm_key_hash`, and converges `keysFile` through
`scripts/llm/ensure-keys.sh` (operator entries are preserved). The app's own
catalog key comes from `OLLA_APP_KEY` in the service env, not from this file.
The gateway's secret-free desired config is tracked at
`olla/<instance>/config.yaml.tmpl` and applied with
`scripts/olla/apply-config.sh`.
