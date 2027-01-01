# Snikket notes

Reverse proxy layout (nginx owns 80/443 on the gateway; Snikket uses the
`SNIKKET_TWEAK_HTTP/HTTPS_PORT` alternates):

- https://snikket.org/service/help/advanced/reverse_proxy/

`scripts/bootstrap/ensure-snikket.sh` converges `/etc/snikket`, the official
`docker-compose.yml`, the tweak ports, and the file-descriptor limit below.

## File descriptors: the IPv4 c2s listener can silently disappear

Docker's default `nofile` **soft** limit is **1024**. That is far too low for a
multi-tenant XMPP server: 15+ tenant agents, their WebUIs, scanners, and normal
data files all share Prosody's descriptor budget.

The failure is quiet and easy to misread:

1. Load spikes (a network outage, every tenant's agent reconnecting at once)
   exhausts the limit. Prosody logs `Too many open files`
   (`datamanager`, `libunbound: can't create socket`, `Could not archive stanza`).
2. Prosody's **IPv4** c2s listener on `:5222` goes away. The `[::]:5222`
   listener survives, so IPv6 clients still connect — but every IPv4 client is
   refused.
3. **Established sessions keep working** (an accepted socket does not need the
   listener). So everything *looks* healthy: `prosodyctl shell "c2s:show()"`
   lists agents online, and the agents that were already connected keep chatting.
4. Any agent that restarts — or whose session drops — is refused on reconnect
   and cannot come back. Client-side logs are unhelpful: the adapter logs
   `✓ xmpp connected` and then `xmpp_connect_timeout` after 180 s, or nothing at
   all.

Diagnose:

```sh
# must list BOTH; only [::]:5222 means IPv4 is dead
ss -tln | grep ':5222\b'

# soft limit should be 65536, not 1024
pid=$(pgrep -f 'lua5.4.*prosody' | head -1); grep 'open files' /proc/$pid/limits

# the smoking gun
docker logs snikket 2>&1 | grep -c 'Too many open files'
```

Fix: the `ulimits` block (`nofile` soft/hard 65536) that
`ensure-snikket.sh` keeps in every service of `/etc/snikket/docker-compose.yml`,
then `docker compose up -d` (recreates the services whose config changed;
Prosody keeps its sessions when only other services change). A config reload
(`prosodyctl reload`) does **not** re-bind a lost listener — the container has
to be recreated.

Note: `docker ps` shows these containers as `Up` regardless — it does not
reflect a missing listener, so check `ss`/`c2s:show()`, not the container state.

## Password sync

A user's kunguru password is also their XMPP (Snikket) password. Explicit
changes push it synchronously (`/auth/password`, reset-password, enable, and
disable randomizes it). A missing or stale push is caught up lazily on the
user's next login — see "Lazy external-password sync" in `notes/deploy.md` and
`notes/fluxer.md` (the `password_sync` markers, `pnpm password-sync`).
