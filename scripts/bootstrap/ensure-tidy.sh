# ensure-tidy.sh  (run as root on a user host, via BOOTSTRAP_SSH_USER)
#
# Converges the host-level disk hygiene for kunguru tenant hosts:
#   * duperemove installed (reflink dedupe of identical per-tenant copies)
#   * the data filesystem checked for reflink support (fails loudly if not)
#   * /usr/local/sbin/kunguru-tidy.sh (safe cache/stale-version/tmp_pack cleanup)
#   * /usr/local/sbin/kunguru-duperemove.sh (duperemove wrapper with df logging)
#   * systemd timers:
#       kunguru-tidy.timer      daily  TIDY_SCHEDULE   (default *-*-* 03:30:00)
#       duperemove-home.timer   weekly DEDUPE_SCHEDULE (default Sun *-*-* 03:00:00)
#     The duperemove service Wants=kunguru-tidy.service, so a dedupe run always
#     cleans first and hashes the post-cleanup tree.
#   * one cleanup run now: dry-run unless TIDY_APPLY=1
#
# The app's hermes/webui update scripts start kunguru-tidy.service and
# duperemove-home.service after a source update, so the tree is cleaned and
# deduped right after it changes.
#
# Env:
#   TIDY_CACHE_AGE_DAYS  age cutoff for cache/browser/tool cleanup (default 14)
#   TIDY_SCHEDULE        OnCalendar for kunguru-tidy.timer (default *-*-* 03:30:00)
#   DEDUPE_SCHEDULE      OnCalendar for duperemove-home.timer (default Sun *-*-* 03:00:00)
#   TIDY_APPLY           1 = run the cleanup for real now; default 0 = dry-run
#
# Idempotent: re-running rewrites the scripts/units only when they differ and
# re-enables the timers.

set -euo pipefail

age_days="${TIDY_CACHE_AGE_DAYS:-14}"
tidy_schedule="${TIDY_SCHEDULE:-*-*-* 03:30:00}"
dedupe_schedule="${DEDUPE_SCHEDULE:-Sun *-*-* 03:00:00}"
tidy_apply="${TIDY_APPLY:-0}"

# TIDY_CACHE_AGE_DAYS is interpolated into the unit's ExecStart; reject junk
# here instead of writing a broken unit.
[[ "$age_days" =~ ^[0-9]+$ ]] || fail "TIDY_CACHE_AGE_DAYS must be a non-negative integer, got '${age_days}'"
[[ "$tidy_apply" == "0" || "$tidy_apply" == "1" ]] || fail "TIDY_APPLY must be 0 or 1, got '${tidy_apply}'"
[[ -n "$tidy_schedule" ]] || fail "TIDY_SCHEDULE must not be empty"
[[ -n "$dedupe_schedule" ]] || fail "DEDUPE_SCHEDULE must not be empty"

tidy_bin="/usr/local/sbin/kunguru-tidy.sh"
dupe_bin="/usr/local/sbin/kunguru-duperemove.sh"
unit_dir="/etc/systemd/system"
hash_dir="/var/lib/duperemove"

# --- reflink support check (before installing anything) ----------------------
# Resolve the filesystem that actually holds /home. /home is usually not a
# mountpoint itself, so `findmnt /home` fails -- use -T (target path lookup).
# xfs_info and tune2fs take the DEVICE (`xfs_info /home` fails: "Is a directory").
# `|| true` matters: `read` returns 1 on empty input, which would abort under
# set -e before the fallback below gets a chance to run.
data_dev=""; data_fstype=""
read -r data_dev data_fstype < <(findmnt -T /home -no SOURCE,FSTYPE 2>/dev/null || true) || true
if [[ -z "${data_dev:-}" || -z "${data_fstype:-}" ]]; then
  data_fstype="$(stat -f -c '%T' /home 2>/dev/null || true)"
  data_dev="$(df --output=source /home 2>/dev/null | tail -1 | tr -d ' ' || true)"
fi
if [[ -z "${data_dev:-}" || -z "${data_fstype:-}" ]]; then
  fail "could not resolve the filesystem holding /home (findmnt -T /home / stat -f / df)"
fi
log "data filesystem for /home: ${data_dev} (${data_fstype})"

reflink_ok=0
case "$data_fstype" in
  xfs)
    if cmd_exists xfs_info; then
      if xfs_info "$data_dev" 2>/dev/null | grep -q 'reflink=1'; then reflink_ok=1; fi
    fi
    if (( ! reflink_ok )) && cmd_exists xfs_db; then
      if xfs_db -r -c version "$data_dev" 2>/dev/null | grep -q 'REFLINK'; then reflink_ok=1; fi
    fi
    ;;
  ext4|ext3)
    if tune2fs -l "$data_dev" 2>/dev/null | grep -qiE '(reflink|dedupe)'; then reflink_ok=1; fi
    ;;
  btrfs)
    # btrfs always supports reflinks
    reflink_ok=1
    ;;
  *)
    warn "unknown filesystem type '${data_fstype}' on ${data_dev}; assuming no reflink support"
    ;;
esac
if (( ! reflink_ok )); then
  fail "${data_dev} (${data_fstype}) does not report reflink support; duperemove cannot dedupe /home here. Stop and replan (see notes/tidy-up-disk-usage-and-deup.md)."
fi
log "reflink support confirmed on ${data_dev} (${data_fstype})"

# --- packages ----------------------------------------------------------------
apt_ensure duperemove
cmd_exists duperemove || fail "duperemove still missing after apt_ensure"

# --- kunguru-tidy.sh ---------------------------------------------------------
write_file "$tidy_bin" 0755 <<'@KUNGURU_TIDY_SCRIPT@'
#!/bin/bash
# kunguru-tidy.sh -- safe, conservative disk cleanup for kunguru tenant hosts.
#
# Installed as /usr/local/sbin/kunguru-tidy.sh by scripts/bootstrap/ensure-tidy.sh.
# Runs as root from kunguru-tidy.service (daily timer). Everything that needs a
# tenant's HOME (hermes CLI, uv, npm, pnpm) is executed as that tenant.
#
# Usage:
#   kunguru-tidy.sh [--apply] [--dry-run] [--user NAME] [--age-days N]
#
#   (default)         dry-run: report what would be freed, change nothing
#   --apply           perform the deletions
#   --dry-run         explicit dry-run (overrides --apply)
#   --user NAME       only process this tenant
#   --age-days N      age cutoff for cache/browser/tool cleanup (default 14,
#                     env TIDY_CACHE_AGE_DAYS)
#
# Rules -- never delete anything a user may be using right now:
#   * a busy tenant (update in progress, install lock held, hermes update/pm
#     process running) is skipped entirely;
#   * stale PM dependency generations -> `hermes pm gc` (Hermes' own GC; only
#     non-selected generations older than 24h with no live lease);
#   * ~/.hermes/tools -> versions NOT pinned in tools/facts.json, older than
#     age-days (pinned versions are never touched);
#   * uv caches -> `uv cache prune` (unreferenced entries only);
#   * npm -> `npm cache clean --force` only when no npm process is running for
#     the tenant; pnpm -> `pnpm store prune`;
#   * mise / huggingface / electron / node-gyp -> entries older than age-days;
#   * ms-playwright browsers -> keep the newest revision of each family, drop
#     older revisions past age-days;
#   * git temp packs (objects/pack/tmp_pack_*) older than 24h.
#   * user data (state.db, ~/.hermes/webui, sessions, projects, ~/.local/snacks,
#     Documents, work, Code, ...) is never touched.
#
# Exit: 0 always unless a catastrophic error (bad arguments). Per-item failures
# are logged and skipped.

set -u

DRY_RUN=1
ONLY_USER=""
AGE_DAYS="${TIDY_CACHE_AGE_DAYS:-14}"

usage() {
  sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
}

while (($#)); do
  case "$1" in
    --apply) DRY_RUN=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --user) ONLY_USER="${2:-}"; [[ -n "$ONLY_USER" ]] || { echo "--user requires a name" >&2; exit 2; }; shift 2 ;;
    --age-days) AGE_DAYS="${2:-}"; [[ "$AGE_DAYS" =~ ^[0-9]+$ ]] || { echo "--age-days requires a number" >&2; exit 2; }; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "usage: kunguru-tidy.sh [--apply] [--dry-run] [--user NAME] [--age-days N]" >&2; exit 2 ;;
  esac
done

command -v python3 >/dev/null 2>&1 || { echo "kunguru-tidy: python3 required" >&2; exit 1; }

TOTAL_FREED=0
ANY_FAIL=0

log()  { printf '[tidy] %s\n' "$*"; }
warn() { printf '[tidy][warn] %s\n' "$*" >&2; }

# bytes DIR...: apparent size in bytes (0 if missing).
bytes() {
  local t=0
  t="$(du -sb -- "$@" 2>/dev/null | awk '{s+=$1} END{print s+0}')"
  printf '%s' "${t:-0}"
}
# human N: human-readable byte count.
human() {
  numfmt --to=iec --suffix=B "${1:-0}" 2>/dev/null || printf '%sB' "${1:-0}"
}

# tool_bin USER PKG REL: path to a PINNED tool entry from tools/facts.json
# (e.g. `tool_bin nat node bin` -> <tools>/node-26.12.1-linux-x64/bin). Falls
# back to the newest-mtime matching directory only when the facts file has no
# entry. (A lexicographic `ls | tail -1` picks the wrong one: node-26.7.0 sorts
# after node-26.12.1.)
tool_bin() {
  local u="$1" pkg="$2" rel="${3:-}"
  local h tools entry cand
  h="$(getent passwd "$u" | cut -d: -f6)"
  tools="${h}/.hermes/tools"
  entry="$(python3 - "${tools}/facts.json" "$pkg" <<'PY' 2>/dev/null || true
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
info = (d.get("packages") or {}).get(sys.argv[2])
if isinstance(info, dict) and info.get("entry"):
    print(info["entry"])
PY
)"
  if [[ -n "$entry" && -e "${tools}/${entry}${rel:+/$rel}" ]]; then
    printf '%s' "${tools}/${entry}${rel:+/$rel}"
    return 0
  fi
  cand="$(ls -dt "${tools}/${pkg}"-* 2>/dev/null | head -1)"
  if [[ -n "$cand" && -e "${cand}${rel:+/$rel}" ]]; then
    printf '%s' "${cand}${rel:+/$rel}"
    return 0
  fi
  return 1
}

# run_as USER CMD: run CMD as USER with a clean tenant-like environment
# (includes the pinned node bin so pnpm works).
run_as() {
  local u="$1"; shift
  local h uid nbin
  h="$(getent passwd "$u" | cut -d: -f6)"
  uid="$(id -u "$u")"
  nbin="$(tool_bin "$u" node bin 2>/dev/null || true)"
  runuser -u "$u" -- env -i \
    HOME="$h" USER="$u" LOGNAME="$u" SHELL=/bin/bash \
    XDG_RUNTIME_DIR="/run/user/${uid}" \
    HERMES_HOME="${h}/.hermes" \
    PATH="${nbin:+${nbin}:}${h}/.local/bin:${h}/.hermes/hermes-agent/venv/bin:${h}/.hermes/node/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    bash -c "cd '${h}' && $*"
}

# --- busy tenant detection ---------------------------------------------------
# hermes_busy_pid USER: prints the pid of a running `hermes update` / `hermes pm`
# process owned by USER. The hermes launcher passes its whole bootstrap code as a
# single huge argv element (`python3 -I -c '<code>' update --yes`), so the
# subcommand is a short argv element after that code -- matching on the full
# command line with pgrep gives false positives (the gateway's argv carries the
# same code, which mentions "hermes update" in its text).
hermes_busy_pid() {
  local u="$1"
  python3 - "$u" <<'PY' 2>/dev/null
import os, pwd, sys
try:
    uid = pwd.getpwnam(sys.argv[1]).pw_uid
except KeyError:
    sys.exit(1)
for pid in os.listdir('/proc'):
    if not pid.isdigit():
        continue
    try:
        if os.stat('/proc/' + pid).st_uid != uid:
            continue
        raw = open('/proc/' + pid + '/cmdline', 'rb').read()
    except OSError:
        continue
    args = raw.split(b'\0')
    if not any(len(a) > 500 for a in args):
        continue  # not a hermes launcher process
    tail = [a.decode('utf-8', 'replace') for a in args if len(a) <= 100]
    if any(t in ('update', 'pm') for t in tail):
        print(pid)
        sys.exit(0)
sys.exit(1)
PY
}

# user_has_argv USER NEEDLE...: true when a process of USER has some argv
# element (NUL-split /proc/<pid>/cmdline, so elements never contain a space)
# containing each NEEDLE. Used to avoid cleaning an npm/pnpm cache in use.
user_has_argv() {
  local u="$1"; shift
  python3 - "$u" "$@" <<'PY' 2>/dev/null
import os, pwd, sys
try:
    uid = pwd.getpwnam(sys.argv[1]).pw_uid
except KeyError:
    sys.exit(1)
needles = [n.encode() for n in sys.argv[2:]]
if not needles:
    sys.exit(1)
for pid in os.listdir('/proc'):
    if not pid.isdigit():
        continue
    try:
        if os.stat('/proc/' + pid).st_uid != uid:
            continue
        raw = open('/proc/' + pid + '/cmdline', 'rb').read()
    except OSError:
        continue
    argv = [a for a in raw.split(b'\0') if a]
    if all(any(n in a for a in argv) for n in needles):
        sys.exit(0)
sys.exit(1)
PY
}

# busy_reason USER: prints a reason and returns 0 when the tenant looks busy.
# Note: hermes-update.lock and .hermes-update-paused-gateways.lock are persistent
# kernel-lock files that always exist; only a HELD flock means an update is live.
busy_reason() {
  local u="$1" h p pid
  h="$(getent passwd "$u" | cut -d: -f6)"

  p="${h}/.hermes/.hermes-update-in-progress"
  if [[ -e "$p" ]]; then
    pid="$(head -n1 "$p" 2>/dev/null | tr -dc '0-9')"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      echo "update marker live (pid ${pid})"
      return 0
    fi
    # stale marker from a dead updater: ignore (hermes reclaims it on next update)
  fi

  for p in \
    "${h}/.hermes/hermes-agent/.git/hermes-update.lock" \
    "${h}/.hermes/.hermes-update-paused-gateways.lock"; do
    [[ -e "$p" ]] || continue
    if ! flock -n "$p" true 2>/dev/null; then
      echo "update lock held ${p#${h}/}"
      return 0
    fi
  done

  # An interrupted-update marker older than 2h is stale (the git helper
  # age-gates update markers at 120 min too); a live update is caught by the
  # lock probes above.
  p="${h}/.hermes/hermes-agent/.git/hermes-update-pull"
  if [[ -e "$p" && -n "$(find "$p" -maxdepth 0 -mmin -120 2>/dev/null)" ]]; then
    echo "interrupted-update marker present (hermes-update-pull)"
    return 0
  fi

  # A held flock on an install lock means an install/update is running.
  for p in "${h}/.hermes/installs"/*/.install.lock "${h}/.hermes/tools/.install.lock"; do
    [[ -e "$p" ]] || continue
    if ! flock -n "$p" true 2>/dev/null; then
      echo "install lock held ${p#${h}/}"
      return 0
    fi
  done
  if pid="$(hermes_busy_pid "$u")"; then
    echo "hermes update/pm process running (pid ${pid})"
    return 0
  fi
  return 1
}

# --- individual cleanup rules ------------------------------------------------

# Stale PM environments: Hermes' own GC (no dry-run, so dry-run only reports).
clean_pm_envs() {
  local u="$1" h="$2"
  local installs="${h}/.hermes/installs"
  [[ -d "$installs" ]] || return 0

  if (( DRY_RUN )); then
    local report
    report="$(python3 - "$installs" <<'PY' 2>/dev/null || true
import glob, json, os, sys
root = sys.argv[1]
stale = []
for facts in glob.glob(os.path.join(root, "*", "facts.json")):
    try:
        d = json.load(open(facts))
    except Exception:
        continue
    sel = ((d.get("packages") or {}).get("venv") or {}).get("environment") or ""
    sel_gen = os.path.basename(os.path.dirname(sel)) if sel else ""
    envdir = os.path.join(os.path.dirname(facts), "environments")
    for g in sorted(os.listdir(envdir)) if os.path.isdir(envdir) else []:
        if g == sel_gen:
            continue
        p = os.path.join(envdir, g)
        sz = 0
        for dp, _dn, fn in os.walk(p):
            for f in fn:
                try:
                    sz += os.path.getsize(os.path.join(dp, f))
                except OSError:
                    pass
        stale.append((p, sz))
total = sum(s for _, s in stale)
print("%d %d" % (len(stale), total))
PY
)"
    local n="${report%% *}" b="${report##* }"
    [[ -n "$n" ]] || { n=0; b=0; }
    if (( n > 0 )); then
      log "  pm envs: would run hermes pm gc (${n} non-selected generations, $(human "$b"))"
      TOTAL_FREED=$((TOTAL_FREED + b))
    fi
    # `hermes pm gc` also removes unpinned ~/.hermes/tools store entries; say
    # so in the dry-run plan too (apply does it via pm gc, not clean_tools).
    local tools="${h}/.hermes/tools" tfacts="${h}/.hermes/tools/facts.json"
    if [[ -f "$tfacts" ]]; then
      local unpinned
      unpinned="$(python3 - "$tfacts" "$tools" <<'PY' 2>/dev/null || true
import json, os, sys
facts, tools = sys.argv[1], sys.argv[2]
try:
    d = json.load(open(facts))
except Exception:
    sys.exit(0)
pins = {v["entry"] for v in (d.get("packages") or {}).values() if isinstance(v, dict) and v.get("entry")}
if not pins:
    sys.exit(0)
out = []
for name in sorted(os.listdir(tools)):
    p = os.path.join(tools, name)
    if not os.path.isdir(p) or name in pins:
        continue
    sz = 0
    for dp, _dn, fn in os.walk(p):
        for f in fn:
            try:
                sz += os.path.getsize(os.path.join(dp, f))
            except OSError:
                pass
    out.append((name, sz))
if out:
    print("%d %d %s" % (len(out), sum(s for _, s in out), ",".join(n for n, _ in out)))
PY
)"
      if [[ -n "$unpinned" ]]; then
        # (split into separate assignments: in `local a=.. b="${a#..}"` bash
        # expands every RHS before assigning any of them)
        local un ub unames rest
        un="${unpinned%% *}"
        rest="${unpinned#* }"
        ub="${rest%% *}"
        unames="${rest#* }"
        log "  pm envs: hermes pm gc would also remove ${un} unpinned tool entries ($(human "$ub")): ${unames}"
        TOTAL_FREED=$((TOTAL_FREED + ub))
      fi
    fi
    return 0
  fi

  local out
  if out="$(run_as "$u" 'hermes pm gc' 2>&1)"; then
    local summary removed
    # `hermes pm gc` also sweeps the ~/.hermes/tools store: every entry not
    # referenced by tools/facts.json is removed (it prints "removing <name>"
    # per entry). That means the unpinned-version deletions usually happen
    # HERE, not in clean_tools (which then finds nothing left). Log the names
    # and ALL `gc:` summary lines -- pm gc prints two of them when it keeps a
    # leased generation ("gc: removed N, kept M; ..." and "gc: kept 1 leased
    # generation(s) ..."), and keeping only the last hid the removals.
    removed="$(printf '%s\n' "$out" | grep -E '^removing ' | sed 's/^removing //' | tr '\n' ' ' | sed 's/ $//' || true)"
    [[ -n "$removed" ]] && log "  pm envs: hermes pm gc removed store entries: ${removed}"
    while IFS= read -r summary; do
      [[ -n "$summary" ]] && log "  pm envs: ${summary}"
    done < <(printf '%s\n' "$out" | grep -E '^gc:' || true)
    return 0
  fi
  warn "  pm envs: hermes pm gc failed for ${u}: $(printf '%s\n' "$out" | tail -1)"
  ANY_FAIL=1
}

# ~/.hermes/tools: drop versions NOT pinned in tools/facts.json, past age-days.
clean_tools() {
  local u="$1" h="$2"
  local tools="${h}/.hermes/tools"
  [[ -d "$tools" ]] || return 0
  local facts="${tools}/facts.json"
  if [[ ! -f "$facts" ]]; then
    warn "  tools: no facts.json for ${u}; skipping tools cleanup"
    return 0
  fi

  # Pinned entry directory names (one per line). Fail closed on parse errors.
  local pinned
  if ! pinned="$(python3 - "$facts" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
pk = d.get("packages") or {}
for name, info in pk.items():
    if not isinstance(info, dict):
        continue
    e = info.get("entry")
    if e:
        print(str(e))
PY
)"; then
    warn "  tools: could not parse ${facts}; skipping tools cleanup"
    return 0
  fi
  if [[ -z "$pinned" ]]; then
    # Fail closed: a facts.json with no `entry` values must never turn every
    # tool directory (including the pinned node/python/uv) into "unpinned".
    warn "  tools: no pinned entries in ${facts}; skipping tools cleanup"
    return 0
  fi

  local d name age_cutoff_size=0
  for d in "${tools}"/*; do
    [[ -d "$d" ]] || continue
    name="$(basename "$d")"
    [[ "$name" == "facts.json" || "$name" == ".install.lock" ]] && continue
    # Pinned (exact entry name, or "<package>-<version>" style match)?
    if printf '%s\n' "$pinned" | grep -qxF "$name"; then
      continue
    fi
    # Not older than the cutoff? skip.
    if [[ -z "$(find "$d" -maxdepth 0 -mtime +"$AGE_DAYS" 2>/dev/null)" ]]; then
      continue
    fi
    local sz; sz="$(bytes "$d")"
    if (( DRY_RUN )); then
      log "  tools: would remove unpinned ${name} ($(human "$sz"))"
    else
      rm -rf -- "$d" && log "  tools: removed unpinned ${name} ($(human "$sz"))" || { warn "  tools: could not remove ${d}"; ANY_FAIL=1; }
    fi
    TOTAL_FREED=$((TOTAL_FREED + sz))
  done
}

# uv caches: prune unreferenced entries only.
clean_uv() {
  local u="$1" h="$2" c uvbin
  uvbin="$(tool_bin "$u" uv uv 2>/dev/null || true)"
  [[ -n "$uvbin" && -x "$uvbin" ]] || uvbin=""
  [[ -n "$uvbin" ]] || { [[ -x "${h}/.hermes/bin/uv" ]] && uvbin="${h}/.hermes/bin/uv"; }
  for c in "${h}/.hermes/cache/uv" "${h}/.cache/uv"; do
    [[ -d "$c" ]] || continue
    if (( DRY_RUN )); then
      local sz; sz="$(bytes "$c")"
      log "  uv cache: would prune ${c#${h}/} (currently $(human "$sz"))"
      continue
    fi
    if [[ -z "$uvbin" ]]; then
      warn "  uv cache: no uv binary for ${u}; skipping ${c#${h}/}"
      continue
    fi
    local before after freed
    before="$(bytes "$c")"
    if run_as "$u" "'${uvbin}' cache prune --cache-dir '${c}'" >/dev/null 2>&1; then
      after="$(bytes "$c")"
      freed=$((before - after)); (( freed < 0 )) && freed=0
      log "  uv cache: pruned ${c#${h}/} freed $(human "$freed")"
      TOTAL_FREED=$((TOTAL_FREED + freed))
    else
      warn "  uv cache: uv cache prune failed for ${u} ${c#${h}/}"
      ANY_FAIL=1
    fi
  done
}

# npm cache + pnpm store prune.
clean_node_caches() {
  local u="$1" h="$2" npmbin pnpmbin
  npmbin="$(tool_bin "$u" npm bin/npm 2>/dev/null || true)"
  pnpmbin="$(tool_bin "$u" pnpm pnpm 2>/dev/null || true)"
  if [[ -z "$pnpmbin" || ! -x "$pnpmbin" ]]; then
    pnpmbin="$(tool_bin "$u" pnpm bin/pnpm 2>/dev/null || true)"
  fi
  [[ -n "$npmbin" && -x "$npmbin" ]] || npmbin=""
  [[ -n "$pnpmbin" && -x "$pnpmbin" ]] || pnpmbin=""

  if [[ -d "${h}/.npm/_cacache" ]]; then
    if user_has_argv "$u" npm install || user_has_argv "$u" npm ci || user_has_argv "$u" npm exec; then
      log "  npm cache: npm running for ${u}; skipping"
    elif (( DRY_RUN )); then
      local sz; sz="$(bytes "${h}/.npm/_cacache")"
      log "  npm cache: would clean ~/.npm/_cacache (currently $(human "$sz"))"
    elif [[ -n "$npmbin" ]]; then
      local before after freed
      before="$(bytes "${h}/.npm/_cacache")"
      run_as "$u" "'${npmbin}' cache clean --force" >/dev/null 2>&1 || true
      after="$(bytes "${h}/.npm/_cacache")"
      freed=$((before - after)); (( freed < 0 )) && freed=0
      log "  npm cache: cleaned ~/.npm/_cacache freed $(human "$freed")"
      TOTAL_FREED=$((TOTAL_FREED + freed))
    else
      log "  npm cache: no npm binary for ${u}; skipping"
    fi
  fi

  local pnpm_store="${h}/.local/share/pnpm"
  if [[ -d "$pnpm_store" || -d "${h}/.cache/pnpm" ]]; then
    if (( DRY_RUN )); then
      local sz=0; [[ -d "$pnpm_store" ]] && sz=$((sz + $(bytes "$pnpm_store")))
      [[ -d "${h}/.cache/pnpm" ]] && sz=$((sz + $(bytes "${h}/.cache/pnpm")))
      log "  pnpm store: would prune (currently $(human "$sz"))"
    elif [[ -n "$pnpmbin" ]]; then
      local before=0 after=0 freed
      [[ -d "$pnpm_store" ]] && before="$(bytes "$pnpm_store")"
      run_as "$u" "'${pnpmbin}' store prune" >/dev/null 2>&1 || true
      [[ -d "$pnpm_store" ]] && after="$(bytes "$pnpm_store")"
      freed=$((before - after)); (( freed < 0 )) && freed=0
      log "  pnpm store: pruned freed $(human "$freed")"
      TOTAL_FREED=$((TOTAL_FREED + freed))
    else
      log "  pnpm store: no pnpm binary for ${u}; skipping"
    fi
  fi
}

# Age-based cache dirs: only top-level entries older than age-days.
clean_age_caches() {
  local u="$1" h="$2" c entry sz
  for c in mise huggingface electron node-gyp; do
    [[ -d "${h}/.cache/${c}" ]] || continue
    while IFS= read -r -d '' entry; do
      sz="$(bytes "$entry")"
      if (( DRY_RUN )); then
        log "  cache/${c}: would remove $(basename "$entry") ($(human "$sz"))"
      else
        rm -rf -- "$entry" && log "  cache/${c}: removed $(basename "$entry") ($(human "$sz"))" || { warn "  cache/${c}: could not remove ${entry}"; ANY_FAIL=1; }
      fi
      TOTAL_FREED=$((TOTAL_FREED + sz))
    done < <(find "${h}/.cache/${c}" -mindepth 1 -maxdepth 1 -mtime +"$AGE_DAYS" -print0 2>/dev/null)
  done
}

# ms-playwright browsers: keep the newest revision of each family.
clean_browsers() {
  local u="$1" h="$2"
  local pw="${h}/.cache/ms-playwright"
  [[ -d "$pw" ]] || return 0
  local fam d base rev newest sz
  for fam in chromium chromium_headless_shell ffmpeg; do
    # Only directories named "<family>-<rev>".
    local -a dirs=()
    while IFS= read -r -d '' d; do dirs+=("$d"); done < <(find "$pw" -mindepth 1 -maxdepth 1 -type d -name "${fam}-*" -print0 2>/dev/null)
    ((${#dirs[@]})) || continue
    # Newest revision = highest trailing number.
    newest=""
    for d in "${dirs[@]}"; do
      base="$(basename "$d")"
      rev="${base##*-}"
      [[ "$rev" =~ ^[0-9]+$ ]] || continue
      if [[ -z "$newest" || "$rev" -gt "$newest" ]]; then newest="$rev"; fi
    done
    [[ -n "$newest" ]] || continue
    for d in "${dirs[@]}"; do
      base="$(basename "$d")"
      rev="${base##*-}"
      [[ "$rev" == "$newest" ]] && continue
      if [[ -z "$(find "$d" -maxdepth 0 -mtime +"$AGE_DAYS" 2>/dev/null)" ]]; then
        continue
      fi
      sz="$(bytes "$d")"
      if (( DRY_RUN )); then
        log "  browsers: would remove old ${base} ($(human "$sz"))"
      else
        rm -rf -- "$d" && log "  browsers: removed old ${base} ($(human "$sz"))" || { warn "  browsers: could not remove ${d}"; ANY_FAIL=1; }
      fi
      TOTAL_FREED=$((TOTAL_FREED + sz))
    done
  done
}

# Git temp packs older than 24h (killed fetches).
clean_git_tmp_packs() {
  local u="$1" h="$2" gd f sz
  for gd in \
    "${h}/.local/apps/hermes-webui/.git" \
    "${h}/.hermes/hermes-agent/.git" \
    "${h}/.hermes/plugins/hermes-xmpp-plugin/.git"; do
    [[ -d "${gd}/objects/pack" ]] || continue
    while IFS= read -r -d '' f; do
      sz="$(bytes "$f")"
      if (( DRY_RUN )); then
        log "  git tmp_pack: would remove $(basename "$f") ($(human "$sz")) in ${gd#${h}/}"
      else
        rm -f -- "$f" && log "  git tmp_pack: removed $(basename "$f") ($(human "$sz"))" || { warn "  git tmp_pack: could not remove ${f}"; ANY_FAIL=1; }
      fi
      TOTAL_FREED=$((TOTAL_FREED + sz))
    done < <(find "${gd}/objects/pack" -maxdepth 1 -type f -name 'tmp_pack_*' -mmin +1440 -print0 2>/dev/null)
  done
}

# --- per-tenant driver -------------------------------------------------------
tidy_tenant() {
  local u="$1" h
  h="$(getent passwd "$u" | cut -d: -f6)"
  [[ -d "$h" ]] || return 0

  local reason
  if reason="$(busy_reason "$u")"; then
    log "${u}: skipped (busy: ${reason})"
    return 0
  fi
  log "${u}: starting"
  clean_pm_envs "$u" "$h"
  clean_tools "$u" "$h"
  clean_uv "$u" "$h"
  clean_node_caches "$u" "$h"
  clean_age_caches "$u" "$h"
  clean_browsers "$u" "$h"
  clean_git_tmp_packs "$u" "$h"
}

main() {
  local mode="DRY-RUN (no changes)"
  (( DRY_RUN )) || mode="APPLY"
  log "kunguru-tidy start mode=${mode} age-days=${AGE_DAYS} host=$(hostname)"

  local u h tenants=()
  if [[ -n "$ONLY_USER" ]]; then
    id "$ONLY_USER" >/dev/null 2>&1 || { echo "kunguru-tidy: no such user: $ONLY_USER" >&2; exit 2; }
    tenants=("$ONLY_USER")
  else
    for h in /home/*; do
      [[ -d "$h/.hermes" || -d "$h/.local/apps" ]] || continue
      u="$(basename "$h")"
      id "$u" >/dev/null 2>&1 || continue
      tenants+=("$u")
    done
  fi

  for u in "${tenants[@]}"; do tidy_tenant "$u"; done

  log "kunguru-tidy done: $(human "$TOTAL_FREED") $( (( DRY_RUN )) && echo 'would be freed' || echo 'freed' )"
  df -h / | awk 'NR==1 || NR==2 {print "[tidy] " $0}'
  (( ANY_FAIL )) && log "kunguru-tidy finished with warnings (see above)"
  return 0
}

main
@KUNGURU_TIDY_SCRIPT@

# --- kunguru-duperemove.sh ---------------------------------------------------
write_file "$dupe_bin" 0755 <<'@KUNGURU_DUPE_SCRIPT@'
#!/bin/bash
# kunguru-duperemove.sh -- run duperemove over /home with a persistent hashfile
# and log start/end + df before/after to the journal. -d dedupes only, never
# deletes.
#
# Careful with the duperemove flags: `-h` is HUMAN-READABLE output, not
# hashfile (the first version of this script used `-h <path>`, so duperemove
# scanned the path as an object, ignored the hashfile and deduped in RAM with
# verbose output). The hashfile option is `--hashfile=FILE`; its parent dir
# must exist (ensure-tidy.sh creates /var/lib/duperemove). `-q` keeps the
# journal small (only errors + a short summary instead of one line per file).
set -u
log() { printf '[duperemove] %s\n' "$*"; }
df_line() { df -h / | awk 'NR==2{print $1" "$2" used="$3" avail="$4" ("$5" "$6")"}'; }
HASHFILE=/var/lib/duperemove/hashfile
mkdir -p "$(dirname "$HASHFILE")"
log "start $(date -Is) hashfile=$HASHFILE df: $(df_line)"
duperemove -r -d -q --hashfile="$HASHFILE" /home
rc=$?
log "done  $(date -Is) rc=$rc df: $(df_line)"
exit $rc
@KUNGURU_DUPE_SCRIPT@

install -d -m 0700 -o root -g root "$hash_dir"

# --- systemd units -----------------------------------------------------------
write_file "${unit_dir}/kunguru-tidy.service" 0644 <<EOF
[Unit]
Description=kunguru tenant disk cleanup (cache / stale tools / git tmp packs)
Documentation=file://${tidy_bin}

[Service]
Type=oneshot
ExecStart=${tidy_bin} --apply --age-days ${age_days}
Nice=19
IOSchedulingClass=idle
StandardOutput=journal
StandardError=journal
EOF

write_file "${unit_dir}/kunguru-tidy.timer" 0644 <<EOF
[Unit]
Description=Daily kunguru tenant disk cleanup

[Timer]
OnCalendar=${tidy_schedule}
# Not Persistent: a missed run does not replay at boot; the app starts the
# service directly right after a hermes/webui source update anyway.
Persistent=false
Unit=kunguru-tidy.service

[Install]
WantedBy=timers.target
EOF

write_file "${unit_dir}/duperemove-home.service" 0644 <<EOF
[Unit]
Description=duperemove reflink dedupe of /home
Documentation=file://${dupe_bin}
# Clean up first so the hashfile hashes the post-cleanup tree.
Wants=kunguru-tidy.service
After=kunguru-tidy.service

[Service]
Type=oneshot
ExecStart=${dupe_bin}
Nice=19
IOSchedulingClass=idle
StandardOutput=journal
StandardError=journal
EOF

write_file "${unit_dir}/duperemove-home.timer" 0644 <<EOF
[Unit]
Description=Weekly duperemove dedupe of /home

[Timer]
OnCalendar=${dedupe_schedule}
Persistent=false
Unit=duperemove-home.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable kunguru-tidy.timer >/dev/null 2>&1 || true
systemctl enable duperemove-home.timer >/dev/null 2>&1 || true
systemctl start kunguru-tidy.timer
systemctl start duperemove-home.timer
log "timers enabled: kunguru-tidy.timer (${tidy_schedule}), duperemove-home.timer (${dedupe_schedule})"

# --- one cleanup run now -----------------------------------------------------
if [[ "$tidy_apply" == "1" ]]; then
  log "running cleanup now (TIDY_APPLY=1): ${tidy_bin} --apply --age-days ${age_days}"
  "${tidy_bin}" --apply --age-days "${age_days}" || warn "kunguru-tidy reported warnings"
else
  log "cleanup dry-run now (set TIDY_APPLY=1 to apply): ${tidy_bin} --dry-run --age-days ${age_days}"
  "${tidy_bin}" --dry-run --age-days "${age_days}" || warn "kunguru-tidy dry-run reported warnings"
fi

log "ensure-tidy complete"
