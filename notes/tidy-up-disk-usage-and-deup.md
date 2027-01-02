# Tidy up disk usage and dedupe

Background: swan's root filesystem filled up (95G, 100%, ENOSPC) and Hermes
WebUI returned 500s on every message send for ~3 days before anyone noticed.
The emergency fix (journal vacuum + stopping kez's crash-looping app units)
bought back ~3.3G. This note plans the durable fixes so the disk does not fill
again: clean shallow checkouts, dedupe, and periodic cache cleanup — wired into
the bootstrap scripts and tested on swan first.

## What is using the space (swan, after the emergency fix)

`df`: 95G total, 92G used, 3.3G free (97%). `du` over `/home` reports ~106G
(XFS shared extents / block accounting), so treat these as relative weights.

Across all tenants:

| Category | Total | Notes |
|---|---|---|
| `~/.hermes/tools` | 23G | per-user copies of the same pinned toolchains (python x2, node x2, chromium x2, ffmpeg, uv x2, cua-driver x2, pnpm/npm, ripgrep, agent-browser) — 9–11 copies of each |
| `~/.hermes/installs` | 20G | PM dependency environments; **~14.5G stale** — 1 env per user referenced by `facts.json`, 2–8 present (kez 8 = 3.7G stale, ndinda/nica/gmhart 5 each ≈2.3G stale) |
| `~/.hermes/cache` | 13G | uv download/archive cache (~1.2–1.7G per active user) |
| `hermes-agent/.git` | 8.8G | full-history clones (57,745 commits, not shallow; `blob:none` partial clone) |
| `hermes-agent/node_modules` | 4.6G | **kept** — the TUI/web build needs it (`ui-tui/dist`, `web` workspace; `hermes update` builds from it); dedupe handles the copies |
| `~/.local` | 19G | pnpm/mise/uv shares, per-user apps; snacks has 6.7G of legit user data |
| `~/.cache` | 9.2G | uv 887M, mise/erlang 821M, ms-playwright chromium 656M × 6 tenants, pnpm, huggingface, electron |
| `webui/.git` | 3.4G | of which **2.5G is leaked `tmp_pack_*`** from killed `git fetch --depth 1` (nat 12 files, ndinda 8) |
| `~/.npm` | 2.3G | 1.1G in nat's `_cacache` alone |
| `webui` worktree | 4.2G | |
| `state.db` | 325M | user data, not a cleanup target |

Per user: nat 17G, ndinda 14G, gmhart 12G, nica 11G, nerdscripts 9.6G,
snacks 8.3G, wangu 7.6G, kez 7.4G, jeff 5.6G, elisha 4.6G, ops 4.5G,
ndinda-operations 4.2G, batcave 960M, crow 898M.

Decisions already made:
- Keep `hermes-agent/node_modules`; dedupe covers the per-user copies.
- Skip a shared `/opt` tools directory for now; dedupe covers it.
- Do **not** set journald `SystemMaxUse` — the journal is our emergency
  recovery reserve (~4G is fine; `journalctl --vacuum-size` frees it in seconds
  when we need room).
- Shallow conversion in place is fine (no re-clone for hermes-agent; the WebUI
  can be re-cloned).

## 1. Clean shallow checkouts for managed software

Managed repos installed by us: `~/.hermes/hermes-agent` (installed by upstream
installer + `hermes update`), `~/.local/apps/hermes-webui` (cloned by
`scripts/webui/ensure.sh`), `~/.hermes/hermes-agent/plugins/hermes-xmpp-plugin`
(if present).

Problems today:
- `scripts/webui/ensure.sh` and the update path in `scripts/hermes/ensure.sh`
  do `git fetch --depth 1 … || true` — failures are swallowed, nothing prunes,
  and killed fetches leave `tmp_pack_*` behind forever (2.5G leaked).
- Some checkouts drifted to full history (ndinda 1.2G, gmhart 288M, nica 51M
  for the WebUI; every hermes-agent checkout is a full 57k-commit clone).

Plan — a shared git helper (`scripts/lib/git-checkout.sh`, sourced by the
ensure scripts and by the tidy job):

- `git_checkout_converge <dir> <repo> <ref>`:
  - if `<dir>/.git` missing: `git clone --depth 1 --single-branch --branch <ref> <repo> <dir>`;
  - else: `remote set-url origin <repo>`, then
    `git fetch --depth 1 origin <ref>` and `git reset --hard FETCH_HEAD`,
    **failing loudly** on error (no `|| true`);
  - after a successful update: `git gc --prune=now` (keeps the clone shallow),
    and delete `objects/pack/tmp_pack_*` older than 24h (a fetch in flight is
    never that old);
  - if the repo is not shallow (`rev-parse --is-shallow-repository` = false):
    convert in place with `git fetch --depth 1 origin <ref>` +
    `git reset --hard FETCH_HEAD` + `git gc --prune=now`; for the WebUI, a
    fresh re-clone is also acceptable (no local state).
- `scripts/webui/ensure.sh`: replace the ad-hoc clone/fetch block with the
  helper.
- `scripts/hermes/ensure.sh`: the `HERMES_UPDATE=1` / `update` path uses the
  helper for the WebUI checkout; hermes-agent itself is updated by
  `hermes update` (upstream already assumes shallow installer checkouts, see
  `hermes_cli/update_cmd.py` "installer checkouts are shallow"), so after
  `hermes update` run the same `gc --prune=now` + tmp_pack sweep on
  `~/.hermes/hermes-agent`.
- Validate on one tenant (nat) that `hermes update --yes` still works after
  conversion before running the fleet.

Expected win: hermes-agent `.git` 8.8G → a few hundred MB; webui `.git` 3.4G →
~50–100M each plus 2.5G of tmp_pack garbage gone.

## 2. duperemove dedupe

Dedupe is the answer for the per-user copies of identical bytes: `~/.hermes/tools`
(23G), `node_modules` (4.6G), uv caches, chromium/playwright trees, etc.
It cannot help with the stale PM environments (unique bytes) — those are
deleted by item 3.

Plan:

- Install `duperemove` on every user host via a new bootstrap step
  (see "Bootstrap wiring" below); verify the data filesystem supports
  reflinks (`xfs_info <mnt> | grep reflink=1`, ext4 needs `reflink`/`dedupe`
  support) and fail with a clear message if not.
- Systemd timer on the user host, root, weekly (e.g. Sun 03:00), with
  `Nice=19` / `IOSchedulingClass=idle`; it runs **after** the cleanup job
  (item 3) so it hashes the post-cleanup tree:
  ```
  duperemove -r -d -h /var/lib/duperemove/hashfile /home
  ```
  Hashfile under `/var/lib/duperemove/` (root-owned) so incremental runs are
  fast; `-d` only dedupes, never deletes. Log start/end + `df` before/after
  to the journal (a `.service` unit with journal logging is enough).
- Scanning ~90G is slow: run off-hours, incremental hashfile on subsequent
  runs. Note `du` will still report the copies; only `df` drops.
- Manual trigger for after big updates: `systemctl start duperemove-home.service`
  (and `--only dedupe` in the bootstrap step).

## 3. Periodic cache cleanup (safe for live users)

A host-level root systemd timer (daily, e.g. 03:30) running a cleanup script
that iterates tenants (users with a `~/.hermes` or `~/.local/apps` dir) as
that user, skipping anything that looks in use. Log bytes freed per user to
the journal; support `--dry-run` and run it dry first.

Rules — never delete what a user may be using right now:

- **Skip busy tenants**: if a hermes install/update lock or a gateway/webui
  process is mid-update for that user, skip that user this run (check the
  repo's lock/`.install.lock`/`update_lock` markers and `pgrep` for
  `hermes update`/`pm` under that uid).
- **Stale PM environments**: reuse Hermes' own
  `hermes pm gc` (run as the user with `HERMES_HOME=~/.hermes`): it removes
  non-selected lease-managed generations older than 24h and only when no
  lease is held, plus orphan store entries/partials. Do not hand-roll the
  deletion. (~14.5G on swan; one env currently held by a live process will
  correctly be skipped.)
- **uv caches**: `uv cache prune` for `~/.hermes/cache/uv` and `~/.cache/uv`
  (prunes only unreferenced entries).
- **npm/pnpm**: `npm cache clean --force` on `~/.npm/_cacache` only when
  nothing is running from it (or use `npm cache verify`/age-based prune);
  `pnpm store prune`.
- **mise / huggingface / electron / node-gyp**: delete only entries older than
  N days (default 14), not the whole tree.
- **Browsers (ms-playwright, chromium in `~/.hermes/tools`)**: keep the
  revision(s) the installed playwright / `~/.hermes/tools/facts.json` pins;
  only delete *older* revision directories (`chromium-1208` once `1254` is the
  pinned one) and only past the age cutoff. Never remove the current one.
- **Git temp packs**: `objects/pack/tmp_pack_*` older than 24h (also covered
  by item 1's helper).
- Do not touch user data (`state.db`, `~/.hermes/webui`, sessions, projects,
  `~/.local/snacks`, Documents, work, Code, etc.).

Retention knobs (group.conf, with defaults): `TIDY_CACHE_AGE_DAYS=14`,
`TIDY_DRY_RUN=0`, `TIDY_SCHEDULE=*-*-* 03:30:00`, `DEDUPE_SCHEDULE=Sun *-*-* 03:00:00`.

## 4. App unit start limit (folded in)

`scripts/account/ensure-apps.sh`'s unit template already carries
`StartLimitIntervalSec=60`, `StartLimitBurst=5`, `ConditionFileIsExecutable`
(the fix for kez's 73k-restart loop). Work needed: re-converge the app units
on the hosts (`scripts/account/ensure-apps.sh` per account / the app's repair
path) so existing tenants get the new unit text, and keep the "don't start a
slot without an executable `run`" behaviour.

## 5. Bootstrap wiring and testing on swan

- Add a new bootstrap step `tidy` (`scripts/bootstrap/ensure-tidy.sh`) run on
  each **user host** (the peer hosts, i.e. swan; not the gateway unless it
  also has tenants). The script (root, idempotent):
  1. installs `duperemove` (apt) if missing;
  2. installs `/usr/local/sbin/kunguru-tidy.sh` + the two systemd units/timers
     (`kunguru-tidy.service`/`.timer`, `duperemove-home.service`/`.timer`)
     and enables the timers;
  3. runs the cleanup once (dry-run unless `TIDY_APPLY=1`).
- `scripts/bootstrap/bootstrap.sh`: add `apply_step_tidy` and call it from
  `do_apply` (like the other steps), allow `--only tidy`; document in the
  header comment. `do_check` reports whether the timers are installed.
- Test on swan first:
  1. `./scripts/bootstrap/bootstrap.sh --check` — review the step.
  2. `--apply --only tidy` with `TIDY_DRY_RUN=1` — inspect the planned
     deletions/freed bytes per tenant.
  3. Re-run with `TIDY_APPLY=1`; confirm `df` gain (~14.5G from pm gc + caches),
     no service restarts, gateways/webui still healthy.
  4. Run `duperemove-home.service` once manually, confirm `df` drops further.
  5. Shallow conversion on nat first: `git_checkout_converge` on the WebUI and
     hermes-agent, then `hermes update --yes` still works.
  6. Verify timers fire (`systemctl list-timers`), journal shows the tidy run.
- Roll out to other user hosts via the same bootstrap step after swan is clean.

## 6. Explicitly not doing (for now)

- journald `SystemMaxUse` — keep the journal as the recovery reserve.
- Shared `/opt` tools directory — dedupe covers it; revisit if dedupe is not
  enough.
- Removing `hermes-agent/node_modules` — used by the TUI/web build.
- XFS quotas — out of scope; a disk-usage alert on `/` > 85% is worth adding
  separately (the incident went unnoticed for 3 days).

## Order of operations

1. Item 1 helper + script fixes (stops new leaks; convert nat first).
2. Item 4 unit re-converge (stops crash-loop spam class).
3. Item 3 cleanup job via bootstrap `tidy` step, dry-run on swan, then apply.
4. Item 2 duperemove timer (after cleanup, off-hours).
5. Roll the bootstrap step out to the other user hosts.
