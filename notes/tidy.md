# Disk tidy + dedupe on user hosts

Implementation notes for the plan in `notes/tidy-up-disk-usage-and-deup.md`
(recon findings: `notes/tidy-recon.md`).

## What runs

| Piece | Where | Schedule |
|---|---|---|
| `/usr/local/sbin/kunguru-tidy.sh` | user hosts | `kunguru-tidy.timer`, daily 03:30 (`TIDY_SCHEDULE`) |
| `/usr/local/sbin/kunguru-duperemove.sh` | user hosts | `duperemove-home.timer`, Sun 03:00 (`DEDUPE_SCHEDULE`) |
| `scripts/bootstrap/ensure-tidy.sh` | bootstrap `tidy` step | installed by `bootstrap.sh --apply --only tidy` |

The two timers are `Persistent=false` (a missed run does not replay at boot).
`duperemove-home.service` has `Wants=kunguru-tidy.service` / `After=` it, so a
dedupe run always cleans first and hashes the post-cleanup tree.

## Update trigger

The user-facing guarantee: when a tenant's hermes or webui source tree changes,
the host is cleaned and deduped right away, not only on the weekly timer.
`scripts/hermes/ensure.sh` (after `hermes update --yes` + the WebUI update) and
`scripts/webui/ensure.sh` (when the checkout actually moved to a new commit)
run, as root:

```
systemctl start --no-block kunguru-tidy.service duperemove-home.service
```

guarded on the units existing (a host that has not run the `tidy` bootstrap
step yet just logs a warning and continues; the update itself never fails
because of it).

## kunguru-tidy.sh

```
kunguru-tidy.sh [--apply] [--dry-run] [--user NAME] [--age-days N]
```

Default is dry-run; `--apply` performs the deletions. Tenants are users with
`~/.hermes` or `~/.local/apps`. Output is per-user journal lines plus a
`kunguru-tidy done: X freed` summary and a `df -h /` line.

Rules (all safe for live users):

- **Busy tenant → skipped entirely.** Live update marker
  (`~/.hermes/.hermes-update-in-progress` whose pid is alive), a held flock on
  `~/.hermes/hermes-agent/.git/hermes-update.lock`,
  `~/.hermes/.hermes-update-paused-gateways.lock`, or an
  `installs/*/.install.lock` / `tools/.install.lock`; an interrupted-update
  marker (`.git/hermes-update-pull`); a `hermes update` / `hermes pm` process
  for that user (detected from `/proc/<pid>/cmdline`, not `pgrep -f`, because
  the launcher passes its whole bootstrap code as one argv element and the
  gateway's argv mentions "hermes update").
  Note: `hermes-update.lock` and `.hermes-update-paused-gateways.lock` are
  persistent kernel-lock files that always exist — only a *held* flock counts.
  The interrupted-update marker `.git/hermes-update-pull` is only treated as
  busy while younger than 120 minutes (same age gate as the git helper); a
  live update is caught by the lock probes.
- **Stale PM dependency generations** → `hermes pm gc` as the tenant with
  `HERMES_HOME=~/.hermes`. Hermes' own GC has no dry-run flag, so in dry-run
  mode the script does NOT call it; it reports the count and size of
  non-selected `installs/<key>/environments/<gen>` dirs (compared against
  `facts.json` `packages.venv.environment`) and logs "would run hermes pm gc".
  `hermes pm gc` also sweeps the **`~/.hermes/tools` store**: every entry not
  referenced by `tools/facts.json` is removed (it prints `removing <name>` per
  entry). That is where the unpinned-version deletions normally happen — the
  `clean_tools` rule below then finds nothing left. The script logs the
  removed entry names and every `gc:` summary line (pm gc prints two when it
  keeps a leased generation; logging only the last one hid the removals in
  the first swan apply).
- **`~/.hermes/tools`** (the age-gated safety net; normally already emptied of
  unpinned versions by `hermes pm gc` above): directories whose name is not a
  pinned `entry` in `~/.hermes/tools/facts.json` AND whose mtime is older than
  `age-days` are removed. Pinned entries are never removed; a
  missing/unparsable `facts.json` — or one that parses but has no `entry`
  values — skips the rule with a warning (fail closed, so an empty pin set can
  never turn every tool directory into "unpinned").
- **uv caches**: `uv cache prune --cache-dir <dir>` (unreferenced entries only)
  for `~/.hermes/cache/uv` and `~/.cache/uv`. The uv/npm/pnpm/node binaries are
  resolved from the pinned `entry` in `tools/facts.json` (fallback: newest
  mtime) — never a lexicographic `ls | tail -1`, which picks `node-26.7.0` over
  `node-26.12.1`.
- **npm**: `npm cache clean --force` on `~/.npm/_cacache` only when no npm
  process is running for that user (matched on NUL-split argv elements:
  `npm install` / `npm ci` / `npm exec`); **pnpm**: `pnpm store prune`.
- **mise / huggingface / electron / node-gyp**: only top-level entries older
  than `age-days`.
- **ms-playwright browsers**: keep the newest revision of each family
  (`chromium-*`, `chromium_headless_shell-*`, `ffmpeg-*`); older revisions
  only past `age-days`.
- **Git temp packs**: `objects/pack/tmp_pack_*` older than 24h in the webui,
  hermes-agent and xmpp-plugin checkouts (killed fetches).
- Never touched: `state.db`, `~/.hermes/webui`, sessions, projects,
  `~/.local/snacks`, Documents/work/Code.

Retention knob: `TIDY_CACHE_AGE_DAYS` (default 14).

## What changed from the original plan

- **hermes-agent is NOT shallow-converted.** `hermes update` deliberately
  unshallows a checkout (`hermes_cli/update_lock.py` /
  `update_cmd.py` `heal_shallow_history`: "installer checkouts are shallow")
  and already runs its own pack hygiene (`tidy_partial_clone_packs`,
  `prune_stale_shallow_grafts`, `clear_git_debris`). Its `.git` is a
  `blob:none` partial clone (242M–1.4G), not the 8.8G full clone the plan
  assumed. The git helper therefore only converges the **WebUI** checkout (and
  the XMPP plugin) and runs a hygiene pass (tmp_pack sweep + `gc --prune=now`
  when no lock is held) on hermes-agent after an update. See
  `scripts/lib/git-checkout.sh`.
- **`hermes pm gc` has no flags / no dry-run** — handled as above. It also
  removes unpinned `~/.hermes/tools` store entries, so the tools cleanup in
  practice happens there (the age-gated `clean_tools` rule is the fallback for
  a tenant whose pm gc did not run).
- **duperemove flags**: `-h` is *human-readable output*; the hashfile option is
  `--hashfile=FILE` (its parent dir must exist). The wrapper runs
  `duperemove -r -d -q --hashfile=/var/lib/duperemove/hashfile /home` — `-q`
  keeps the journal small (the first version passed `-h <path>`, so duperemove
  scanned the path as an object, ignored the hashfile, and deduped in RAM with
  ~50k verbose journal lines and a 35G memory peak).
- **duperemove**: `ensure-tidy.sh` verifies reflink support first
  (`findmnt -T /home -no SOURCE,FSTYPE` — `/home` is not a mountpoint, so plain
  `findmnt /home` fails; then device → `xfs_info <dev> | grep reflink=1`,
  `xfs_db -r -c version` REFLINK as fallback, ext4 `tune2fs -l` reflink/dedupe,
  btrfs always) and **fails loudly** if the data filesystem cannot dedupe — do
  not silently skip (a host without reflink means stop and replan). swan is XFS
  with `reflink=1`.

## Bootstrap step

`scripts/bootstrap/bootstrap.sh --apply --only tidy` runs
`ensure-tidy.sh` on every non-hub host (`role=peer` or `role=lanpeer` —
Hermes instances live on the user servers, not the gateway; on a single-host
inventory the hub holds the tenants too, so it runs there). It:

1. checks reflink support (fails loudly if unsupported);
2. `apt_ensure duperemove`;
3. writes `/usr/local/sbin/kunguru-tidy.sh`, `/usr/local/sbin/kunguru-duperemove.sh`
   and the four systemd units/timers (`kunguru-tidy.service/.timer`,
   `duperemove-home.service/.timer`), daemon-reload, enables + starts both
   timers;
4. runs the cleanup once — dry-run unless `TIDY_APPLY=1`.

Knobs in `group.conf` (see `group.conf.example`): `TIDY_CACHE_AGE_DAYS` (14),
`TIDY_SCHEDULE` (`*-*-* 03:30:00`), `DEDUPE_SCHEDULE` (`Sun *-*-* 03:00:00`),
`TIDY_APPLY` (0). `TIDY_CACHE_AGE_DAYS` must be a non-negative integer and
`TIDY_APPLY` 0 or 1 (validated before the units are written).
`bootstrap.sh --check` reports the tidy state per host (script present,
duperemove present, timers enabled).

## Rollout (swan first)

1. `./scripts/bootstrap/bootstrap.sh --check` — review.
2. `./scripts/bootstrap/bootstrap.sh --apply --only tidy` (default dry-run) —
   inspect the per-tenant plan.
3. Set `TIDY_APPLY=1` in `group.conf` (or pass it) and re-run — confirm the
   `df` gain and that gateways/webui are still healthy.
4. `systemctl start duperemove-home.service` once manually; confirm `df` drops
   further.
5. Convert the nat WebUI checkout via `scripts/lib/git-checkout.sh`
   (`git_checkout_converge`), verify `hermes update --yes` still works, then
   roll out.
6. **Re-converge the app units (plan item 4).** kez and elisha on swan still
   run the pre-`0ae927e` unit template (`ConditionPathIsExecutable`, no
   `StartLimit*`, `Restart=always` — the crash-loop class). No new mechanism
   is needed: re-run `scripts/account/ensure-apps.sh` for those two tenants on
   swan (or trigger the app's repair path, whose `app-slots` step runs the same
   script) and confirm the units now carry `StartLimitIntervalSec=60`,
   `StartLimitBurst=5` and `ConditionFileIsExecutable`.
7. Verify `systemctl list-timers` and the journal lines from a tidy run.

## Operator notes / failure modes

- **Dirty WebUI checkout fails the converge.** `git_checkout_converge` runs
  `git checkout -q -B <ref> FETCH_HEAD` *without* `--force`, deliberately: a
  tenant's local edit that collides with the new tip (or an untracked file at
  a newly-tracked path) makes the `webui` step fail with "could not check out
  <ref> ... has local changes or untracked files that collide with the new
  tip" until the tenant (or an operator) cleans it up. The rest of the step
  (unit, restart) is skipped for that run; re-running the step after cleaning
  converges normally.
- **Bare-SHA WebUI version after tag pruning.** Converge deletes every tag
  (tags pin old history and defeat the re-shallow gc; gmhart's WebUI had
  1851). With no tags left, the WebUI's version string shows a bare commit
  SHA (e.g. `b3caae7`) instead of a tag name — cosmetic, not a failure.
- **`hermes update` unshallows hermes-agent on purpose** (`heal_shallow_history`):
  we never re-shallow hermes-agent, only sweep its temp packs / stale `.keep`
  files and `gc --prune=now` after an update.
- **`duperemove` hashfile**: the weekly timer reuses `/var/lib/duperemove/hashfile`
  (incremental hashing). It is root-owned (0700 dir) and can be large; it is
  not a cache the tidy job prunes.
