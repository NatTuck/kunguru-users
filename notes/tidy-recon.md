# Tidy recon — answers for the disk-usage / dedupe plan

Read-only investigation (2027-01-01) for `notes/tidy-up-disk-usage-and-deup.md`.
Hosts: `kunguru@swan` (user host) and `kunguru@drongo.kunguru.net` (gateway), both
passwordless `sudo -n`. Local repo at `/home/nat/Code/kunguru-users`.

## TL;DR / blockers

- **swan `/` is XFS with `reflink=1`** — duperemove is viable. ✅
- **`hermes pm gc` exists** on every tenant (all 11 have `pm gc` in `pm/cli.py`). ✅
- `duperemove` is not installed but is in apt (0.11.2-3+b1, trixie main). ✅
- **Branch base:** `feature/fluxer` (PR #2) already contains `main` + its 3 local
  commits; `main` is 3 commits ahead of `origin/main` (unpushed). See §B8.
- Item 4 (`ensure-apps.sh` start limit) is **already implemented** (commit
  `0ae927e`, in main and feature/fluxer); only kez and elisha still run the old
  units on swan → a re-converge is all that is needed.
- Heremes updates already do some of the git hygiene itself (`hermes update`
  runs `tidy_partial_clone_packs`, `prune_stale_shallow_grafts`,
  `heal_shallow_history`, `clear_git_debris`). We should not fight it: the helper
  should handle the WebUI + the XMPP plugin + a post-update sweep, and for
  `hermes-agent` only the tmp_pack sweep + `gc` when shallow.

## A1. Filesystem / reflink on swan

```
$ findmnt -no SOURCE,FSTYPE,OPTIONS /home
/dev/vda1 xfs rw,relatime,attr2,inode64,logbufs=8,logbsize=32k,noquota
$ sudo xfs_info /dev/vda1
meta-data=... = reflink=1    bigtime=1 inobtcount=1 nrext64=1
$ sudo xfs_db -r -c version /dev/vda1
versionnum ... = V5,...,RMAPBT,REFLINK,INOBTCNT,BIGTIME,NREXT64
```
Note: `xfs_info /home` fails (`cannot open /home: Is a directory`) — must pass the
device (`$(findmnt -no SOURCE /home)`) or `/`. Same for `xfs_db`.

`duperemove`: not installed; `apt-cache policy duperemove` → 0.11.2-3+b1 from
debian trixie main (Installed-Size 278 kB, deps libc6/libglib2.0/libsqlite3).

`df -h /`: `/dev/vda1 95G 92G 3.0G 97% /` (drongo: 74G, 39G used, 55%).

## A2. `hermes pm gc`

Exists, and every tenant has it (`grep -c '"gc"' pm/cli.py` = 1 for all 11
tenants). `hermes pm gc --help` prints only `-h` — **no flags, no dry-run**.

What it deletes (read from `hermes-agent/pm/cli.py` `cmd_gc` / `_gc_store` and
`hermes_cli/runtime_state.py` `collect_generations`):
- store entries nothing references (`_gc_store`): `fetch-<sha>` download-cache
  dirs, orphaned package versions from an older lock, expired partials; it holds
  `store.install_lock()` and reloads facts, and prints `removing <name>` per
  entry.
- unselected lease-managed dependency generations older than 24 h
  (`collect_generations`, `min_age_seconds=86400`) that have no live lease
  (`leases_held`); skips if it cannot take `runtime_lock`.
- PM runtime generations and orphan install-state dirs.
- Prints `gc: removed N, kept M; removed G dependency generations, R PM runtime
  generations, O install state dir(s)`.

Layout confirmed: `~/.hermes/installs/<install_key>/environments/<gen>/venv`,
selected generation recorded in `facts.json` (`packages.venv.environment`).
Example (nat): 2 generations, 851M + 859M, selected `a2eaec7f…`; ndinda 5,
gmhart 5, nica 5, kez 8, nerdscripts 3, wangu/elisha/jeff/ops/ndinda-operations 2.
Lease files: `~/.hermes/installs/<key>/leases/environments/<gen>/<id>` (0-byte
flock files), install lock `~/.hermes/installs/<key>/.install.lock` (flock).
There is **no** `--dry-run` — the plan's "dry-run first" must be done by the
tidy script itself (report sizes, skip the call) or by running on one tenant.

`~/.hermes/tools` is NOT touched by `pm gc` (the store is `~/.hermes/tools`,
per `pm/paths.py` `writable_store_root`). Stale tool versions (e.g. nat has
`node-26.7.0` and `python-3.14.7` while `facts.json` pins `node-26.12.1` /
`python-3.14.9+20261021`; ndinda/gmhart/nica/nerdscripts also have unpinned
`chromium-1208`, `cua-driver-0.21.0`, `node-26.7.0`, `python-3.14.7`,
`npm-12.0.2`, `uv-0.12.3`) are the plan's "older revision" cleanup target and
must be done by the tidy script by comparing `tools/facts.json` entries to dirs.

## A3. Tenants / disk (abbreviated; full per-tenant du was skipped per instructions)

`/home` entries: nat 17G, ndinda 14G, gmhart 12G, nica 12G, nerdscripts 9.6G,
snacks 8.3G, wangu 7.6G, kez 7.4G, jeff 5.6G, elisha 4.6G, ops 4.5G,
ndinda-operations 4.2G, batcave 960M, crow 898M, plus `kunguru`/`griome`/
`agent-test-group` (24K each). `sudo du -xh --max-depth=1 /home` reports 107G
(XFS shared-extent accounting; `df` says 92G used).

Tenants with `.hermes` (and thus tidy targets): nat, ndinda, gmhart, nica, kez,
nerdscripts, wangu, elisha, jeff, ops, ndinda-operations. snacks/batcave/crow
have no `.hermes` (they have `~/.local/apps` only).

Per-tenant du of the main targets (from recon run):
- `~/.hermes/tools`: 1.5–2.9G each (nat 2.1G, ndinda 2.9G, gmhart/nica 2.9G,
  nerdscripts 2.5G, wangu 2.1G, jeff 2.2G, elisha/kez/ops/ndinda-operations 1.5G)
- `~/.hermes/cache`: 0.4–1.7G each (mostly `cache/uv/archive-v0`, 1.4G on nat)
- `~/.hermes/installs`: 0.8–3.9G each (kez 3.9G, ndinda 2.9G, gmhart/nica 2.7G)
- `~/.npm`: 85M–1.1G (nat 1.1G, mostly `_cacache`)
- `~/.cache`: 29M–2.8G (nat 2.8G: mise 821M, uv 887M, ms-playwright 656M,
  electron 110M, huggingface 142M, pnpm 166M, node-gyp 65M; ndinda 1.5G)
- `~/.local`: 0.2–4.1G (nat 4.1G)

Git checkouts (all tenants):
- `~/.hermes/hermes-agent`: **`is-shallow-repository=false`** everywhere;
  `.git` 242M–1.4G (nat 1.3G, ndinda 1.4G, nica 1.3G, gmhart 1.3G, nerdscripts 1.2G,
  wangu 1005M, kez 391M, elisha 392M, jeff 371M, ops 242M, ndinda-operations 268M);
  worktree 323M + `node_modules` ~394–451M. Partial clone with
  `remote.origin.partialclonefilter=blob:none`, `remote.origin.fetch` =
  `+refs/heads/main:refs/remotes/origin/main`, `maintenance.commit-graph.enabled=false`.
  `count-objects`: nat packs 29 size-pack 1.21 GiB (prune-packable 6), jeff 27
  packs 357M, nerdscripts 43 packs 1.18 GiB.
- `~/.local/apps/hermes-webui`: **shallow=true** everywhere, but **drifted big**
  for some: nat `.git` 1.7G (17 `tmp_pack_*`, `garbage 1.56 GiB`, packs 4 /
  size-pack 44M, prune-packable 27), ndinda 1.2G (12 tmp_packs, garbage 905M,
  packs 4 / 275M), nica 393M (4 tmp_packs, garbage 348M), gmhart 288M (packs 4 /
  275M, no tmp_packs — just non-shallow-ish pack), kez 30M, elisha 30M, ops 30M,
  ndinda-operations 30M, nerdscripts 45M, wangu 45M, jeff 45M.
  Branch: `master` for nat/ndinda/gmhart/nica/nerdscripts/wangu/jeff;
  `kunguru/trusted-user-identity` for kez/elisha/ops/ndinda-operations.
  Remote `https://github.com/NatTuck/hermes-webui.git`.
- `~/.hermes/plugins/hermes-xmpp-plugin`: shallow, 316K–2.4M, branch `main`.

## A4. Dedupe / timers already present on swan

- No `duperemove`, no tidy/dedupe units or timers. `systemctl list-timers --all`
  = standard Debian set only (systemd-tmpfiles-clean, dpkg-db-backup, logrotate,
  certbot, man-db, apt-daily(-upgrade), xfs_scrub_all, e2scrub_all, fstrim).
  `/etc/systemd/system/` has only sshd + wants links (no olla/nginx units on
  swan — those live on drongo).
- Per-user: only `hermes-xmpp-watchdog.timer` (5 min) plus app units.
- Systemd 257 (Debian 13). `fuser` is **missing**; `lsof` and `flock` exist;
  `du` exists. uv/npm/pnpm are not on root's PATH (they live in
  `~/.hermes/tools/uv-*/uv`, `~/.hermes/tools/npm-*/bin`, etc.) — the tidy
  script must use per-user paths like `webui/ensure.sh`'s `run_as_user` does.
- `uv cache prune --help` works (`--ci`, `--force`, `--cache-dir`); `uv cache
  dir` defaults to `/root/.cache/uv` for root → **must pass `--cache-dir`** (or
  run as the user with `HOME` set) for `~/.hermes/cache/uv` and `~/.cache/uv`.
- Playwright: `~/.cache/ms-playwright` has `chromium-1234`,
  `chromium_headless_shell-1234`, `ffmpeg-1011` on nat and nica (same set);
  `~/.hermes/tools/chromium-1208` is a separate (agent-browser) chromium pinned
  in `tools/facts.json`. The pinned revision for playwright is not in a simple
  `browsers.json` path we found; age-based + "keep the newest N / the one in
  tools/facts.json" is the safe rule.

## A5. Bootstrap conventions (how root units get installed)

`scripts/bootstrap/bootstrap.sh`:
- Sources `scripts/bootstrap/group.conf` (gitignored inventory; `HOST_ROLES`
  assoc array with roles `hub`/`peer`/`lanpeer`, `HOST_SSH`, `HOST_PEER_IP`,
  `BOOTSTRAP_SSH_USER=kunguru`, `INIT_SSH_USER`, `INSTANCE`, `OLLA_*`, `FLUXER_*`).
- Every step is `apply_step_<name>()` (or a pair) that calls
  `run_remote "$BOOTSTRAP_SSH_USER" "$(ssh_addr "$host")" ensure-<name>.sh KEY=VAL...`.
  `run_remote` exports `KEY=VAL` then cats `scripts/lib/common.sh` + the ensure
  script into `ssh … 'sudo -n bash -s'` — so the ensure script runs as root with
  `log/warn/fail/need/cmd_exists/apt_ensure/write_file/svc_ensure/svc_reload_if_any/
  ping_ok/hosts_ensure/is_domain_pointing_here` already defined. **No script is
  run locally; everything is remote.**
- `--only <step>` matches the `if [[ -z "$ONLY" || "$ONLY" == "<step>" ]]` lines
  in `do_apply`; add an `apply_step_tidy` and one such line. `--check` calls
  `do_check`, which prints inventory then `run_check` per host (a here-string of
  shell snippets: hostname, sudo, wg, docker, nginx, snikket, fluxer, olla) —
  add a `tidy:` line there (timers installed + duperemove present).
- Host selection: `HOST_ROLES[$h] == "peer"` are the user hosts (swan is `peer`
  in the live kunguru.net group.conf; drongo is `hub`). For `tidy`, iterate the
  peer hosts (same loop shape as `apply_step_wireguard_peers`).
- Example root-unit install: `ensure-olla.sh` uses `apt_ensure`, `write_file
  <path> <<EOF`, `systemctl daemon-reload`, `systemctl enable --now`.
- `scripts/lib/common.sh` is the shared lib for ensure scripts; a new
  `scripts/lib/git-checkout.sh` should follow the same "sourced by scripts that
  run as root over sudo bash -s" contract, **but note** the app's provisioning
  transport (`server/transport/run.ts` `runRemote`) sends **only the one script
  file** (+ exported env) — it does NOT prepend `scripts/lib/common.sh`. So a
  lib used by `scripts/webui/ensure.sh` / `scripts/hermes/ensure.sh` (run by the
  app via `server/provision.ts`, which reads `SCRIPTS_DIR/<scriptRel>` and pipes
  it) will not resolve unless the lib is inlined or the app's transport is taught
  to include it. **Either put the helper in each script or add a lib-prepend in
  `runRemote`/`provision.ts`.** (Bootstrap scripts do get `common.sh`.)

## A6. App units (item 4)

- `scripts/account/ensure-apps.sh` in `main` **and** `feature/fluxer` already
  has `StartLimitIntervalSec=60`, `StartLimitBurst=5`,
  `ConditionFileIsExecutable=%h/.local/apps/${slot}/run` (commit `0ae927e`
  "apps: fix the app-slot guard and bound the restart loop"). The drongo
  checkout at 0edbf26 also has 2 StartLimit lines.
- On swan, **10 of 12** tenants have the new template (nat, ndinda, gmhart,
  nica, wangu, jeff, nerdscripts, snacks, ops, ndinda-operations). **kez and
  elisha still have the OLD unit**: `ConditionPathIsExecutable=...`, no
  `StartLimit*`, `Restart=always`. Both are `inactive` now (kez's were stopped
  during the incident).
- So item 4 = re-run `scripts/account/ensure-apps.sh` (or the app's repair
  profile) for kez and elisha (or the whole fleet) to converge the unit text.
  `app-control.sh` has no converge action; the app's `REPAIR_PROFILE` starts
  with the `app-slots` step (`account/ensure-apps.sh`).

## A7. Where updates happen (the hook points)

- **WebUI checkout** is converged in two places, both with the same swallowed
  `git fetch --depth 1 … || true`:
  1. `scripts/webui/ensure.sh` (lines ~150–175): `git clone --depth 1 --branch
     $webui_ref` if missing, else `remote set-url` + `fetch --depth 1 origin
     $webui_ref` + `reset --hard FETCH_HEAD` (all `|| true`). Run by the app's
     `webui` step (`server/provision.ts` `PROFILES`, `scriptRel:
     "webui/ensure.sh"`), timeout 900 s.
  2. `scripts/hermes/ensure.sh` (`HERMES_UPDATE=1` or `HERMES_ACTION=update`,
     lines ~196–255): runs `hermes update --set-channel stable` then `hermes
     update --yes`, then updates the WebUI checkout inline with the same git
     lines, reinstalls its requirements with uv, repoints the unit's
     interpreter, restarts `hermes-webui`. This is the `AGENT_UPDATE_PROFILE`
     (`POST /users/:id/update`, `POST /users/update` fleet update).
- **hermes-agent** itself is updated by `hermes update --yes` (upstream). It
  already does its own hygiene:
  - `update_cmd.py:1880` `_check.report_pack_tidy(PROJECT_ROOT)` →
    `git_pack_tidy.tidy_partial_clone_packs` (time-boxed 60 s merge/erase of
    duplicate promisor packs, state in `.git/hermes-pack-tidy.json`);
  - `prune_stale_shallow_grafts`, `repair_broken_shallow_boundaries`,
    `release_dead_index_lock`, `_check.clear_git_debris` (removes stale
    `.git/*.lock` and aborted `tmp_pack_*` at update start);
  - `_heal_stale_shallow_checkout` → `gitlock.heal_shallow_history` **unshallows**
    a shallow checkout before the fetch (deliberate: "installer checkouts are
    shallow", `update_cmd.py:675`, `gitlock.py:643`). So converting hermes-agent
    to shallow would be undone on the next `hermes update`. **Do not shallow
    hermes-agent**; the plan's 8.8G→300M expectation for hermes-agent `.git`
    does not hold on this version (actual is 242M–1.4G, and it is a
    blob:none partial clone whose `.git` is mostly needed promisor packs).
  - `convert_treeless_checkout` handles tree:0→blob:none.
- **XMPP plugin**: `scripts/hermes/ensure.sh` ~line 356: `git clone --depth 1`
  else `fetch --depth 1 origin main && reset --hard FETCH_HEAD || true`.
- Locks/markers to respect for "busy tenant" checks:
  - update: `~/.hermes/.hermes-update-in-progress` (MARKER_NAME,
    `hermes_cli/update_lock.py`), `~/.hermes/hermes-agent/.git/hermes-update.lock`
    (exists on nat, dated Oct 25), `~/.hermes/hermes-agent/.git/hermes-update-pull`,
    `~/.hermes/.hermes-update-paused-gateways.lock`.
  - PM/install: `~/.hermes/installs/<key>/.install.lock` (flock, also
    `hermes_cli/runtime_state.py:40` `runtime_lock`), `~/.hermes/tools/.install.lock`,
    `~/.hermes/installs/<key>/locks/`, per-generation lease files under
    `~/.hermes/installs/<key>/leases/environments/<gen>/`.
  - processes: `pgrep -u <user> -f 'hermes update'`, `gateway run`,
    `hermes-webui/server.py` (running as the tenant).
- A natural "after update" hook: at the end of `scripts/hermes/ensure.sh`'s
  `did_update` block (after `hermes update --yes` + WebUI update), run the tidy
  helper for that one tenant + a `duperemove` invocation for its home (or just
  mark it for the weekly timer). Note the app's provisioning transport only sends
  one script file (see §A5) — so the hook must be inlined into `hermes/ensure.sh`
  or the transport taught to prepend a lib.

## A8. Branch base

```
$ git status --short
?? notes/fluxer-bot-plan.md
?? notes/tidy-up-disk-usage-and-deup.md
$ git branch -vv
* feature/fluxer  0edbf26 [origin/feature/fluxer]
  main            6f601cf [origin/main: ahead 3]
$ git log --oneline -4 main
6f601cf notes: ironbeard.com's new gateway is chipmunk.ironbeard.com
0ae927e apps: fix the app-slot guard and bound the restart loop
a812a74 xmpp: fix the watchdog and the Snikket fd limit that wedged the agents
5930c44 (origin/main) Move the LLM gateway from Bifrost to Olla
$ git merge-base --is-ancestor main feature/fluxer   → yes
```
- `feature/fluxer` = `main` + 14 commits (PR #2, open, pushed at 0edbf26).
- `main` is 3 commits **ahead** of `origin/main` (unpushed: `a812a74`,
  `0ae927e`, `6f601cf`).
- `scripts/account/ensure-apps.sh`, `scripts/lib/`, `scripts/webui/ensure.sh`,
  `scripts/hermes/ensure.sh` all exist in `origin/main`; `scripts/lib/` has only
  `common.sh`. No `scripts/bootstrap/ensure-tidy.sh` anywhere.
- Recommendation: create `feature/tidy` **from `feature/fluxer`** so the tidy
  work stacks on the open PR without re-showing main's unpushed commits; or, if
  the user merges PR #2 first, rebase onto `main`. Do not branch from
  `origin/main` (it lacks `0ae927e`'s ensure-apps fix and the xmpp watchdog fix).

## B. Repo facts summary (see §A5 for bootstrap specifics)

- `bootstrap.sh` steps: `ssh-access`, `wireguard`, `wireguard-peers`, `snikket`,
  `fluxer`, `olla`, `nginx`; `do_apply` gates each on `-z "$ONLY" || "$ONLY" ==
  "<step>"`; `do_check` prints inventory + per-host `run_check`.
- `group.conf.example`/`.single.example` are tracked; `group.conf` is gitignored
  (live kunguru.net inventory: drongo hub, swan peer, INSTANCE=kunguru.net).
- Root actions: all through `run_remote … 'sudo -n bash -s'`; `common.sh` gives
  `apt_ensure`, `write_file`, `svc_ensure`, `log/warn/fail/need`.
- `ensure-olla.sh` is the closest template for installing a root systemd unit
  (`apt_ensure …`, `write_file /etc/systemd/system/x.service <<EOF`,
  `systemctl daemon-reload && systemctl enable --now x.timer`).
- App-side provisioning (`server/provision.ts` `PROFILES` + `runJob`) reads one
  script from `SCRIPTS_DIR` per step and pipes it (plus `export KEY=VAL`) to
  `sudo -n bash -s` on the host; `scripts/lib/common.sh` is **not** prepended
  there. Per-step timeouts: hermes 3 600 s, webui 900 s, else 120 s.
- `pnpm test` = `node --import tsx --test server/*.test.ts`; `pnpm typecheck`;
  `node scripts/check-config.mjs`.
