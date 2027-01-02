# Kunguru git checkout helpers.
#
# Shared by the ensure scripts that manage a per-tenant git checkout
# (webui/ensure.sh, hermes/ensure.sh). They run as ROOT on the user's host over
# `sudo bash -s`, so this library is prepended to their stdin payload by the
# app's provisioning transport (server/transport/run.ts `prelude`), the same
# way scripts/lib/common.sh is prepended by scripts/bootstrap/bootstrap.sh.
# It has no side effects when sourced and needs no other library.
#
#   git_checkout_converge <dir> <repo> <ref>
#       Converge <dir> to the tip of <ref> in <repo>, always as a shallow
#       (depth 1) checkout, then run git_checkout_hygiene. A clone that is not
#       shallow (drifted full history) is converted in place: a depth-1 fetch
#       re-shallows it and the gc in hygiene drops the old history. Any failure
#       returns non-zero (no swallowed errors). Sets GIT_CHECKOUT_CHANGED=1
#       when HEAD moved (or the checkout was created), 0 otherwise.
#
#   git_checkout_hygiene <dir>
#       Sweep stale git temp packs and repack. Never fails the caller: a
#       hygiene problem is a warning. Skips `git gc` while a git lock or a
#       hermes update lock/marker is present (an update may be in flight).
#
#   git_checkout_trigger_tidy
#       Ask the host's tidy + dedupe units (installed by the bootstrap `tidy`
#       step) to run after a source change. Best-effort: warns and returns 0
#       when the units are not installed or the start fails.
#
# Git commands run as the checkout's owning user (via runuser when we are
# root), so converging a tenant checkout never leaves root-owned objects.

if ! declare -F log >/dev/null 2>&1; then
  log() { printf '[git-checkout] %s\n' "$*"; }
fi
if ! declare -F warn >/dev/null 2>&1; then
  warn() { printf '[git-checkout][warn] %s\n' "$*" >&2; }
fi

# _git_checkout_owner DIR: prints "user uid home" for the account that owns DIR
# (or its nearest existing ancestor, for a checkout about to be cloned).
_git_checkout_owner() {
  local probe="$1" owner uid home
  while [[ ! -e "$probe" && "$probe" != "/" ]]; do
    probe="$(dirname "$probe")"
  done
  uid="$(stat -c %u "$probe" 2>/dev/null || echo 0)"
  owner="$(stat -c %U "$probe" 2>/dev/null || echo root)"
  home="$(getent passwd "$owner" 2>/dev/null | cut -d: -f6)"
  [[ -n "$home" ]] || home="/"
  printf '%s %s %s\n' "$owner" "$uid" "$home"
}

# _git_checkout_run CWD ARGS...: run `git -C CWD ARGS...` as the owner of CWD.
# Honours GIT_CHECKOUT_TIMEOUT (seconds) when set: the git command is bounded
# (the timeout wraps git itself, not the runuser wrapper, so it takes effect).
_git_checkout_run() {
  local cwd="$1"
  shift
  local owner uid home
  read -r owner uid home <<<"$(_git_checkout_owner "$cwd")"
  local -a runner=()
  if [[ -n "${GIT_CHECKOUT_TIMEOUT:-}" ]] && command -v timeout >/dev/null 2>&1; then
    runner=(timeout "${GIT_CHECKOUT_TIMEOUT}")
  fi
  if [[ "$(id -u)" == "0" && "$uid" != "0" && -n "$owner" ]]; then
    runuser -u "$owner" -- env -i \
      HOME="$home" USER="$owner" LOGNAME="$owner" SHELL=/bin/bash \
      GIT_TERMINAL_PROMPT=0 \
      PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      ${runner[@]+"${runner[@]}"} git -C "$cwd" "$@"
  else
    GIT_TERMINAL_PROMPT=0 ${runner[@]+"${runner[@]}"} git -C "$cwd" "$@"
  fi
}

# _git_checkout_locked DIR: succeeds (0) when a git or hermes-update lock is
# held for DIR, i.e. another operation may be mid-flight.
_git_checkout_locked() {
  local dir="$1"
  local gd="${dir}/.git"
  local owner uid home
  read -r owner uid home <<<"$(_git_checkout_owner "$dir")"
  local name
  for name in index.lock HEAD.lock config.lock packed-refs.lock shallow.lock; do
    [[ -e "${gd}/${name}" ]] && return 0
  done
  # A gc.pid left by a killed gc is stale; only a recent one means a gc runs.
  if [[ -e "${gd}/gc.pid" ]] &&
     [[ -n "$(find "${gd}/gc.pid" -maxdepth 0 -mmin -60 -print 2>/dev/null)" ]]; then
    return 0
  fi
  if [[ -d "${gd}/refs" ]]; then
    [[ -n "$(find "${gd}/refs" -name '*.lock' -print -quit 2>/dev/null)" ]] && return 0
  fi
  # Hermes's update locks are flock files that exist permanently: probe them.
  local lock
  for lock in "${gd}/hermes-update.lock" "${gd}/hermes-pack-tidy.lock" \
              "${home}/.hermes/hermes-agent/.git/hermes-update.lock" \
              "${home}/.hermes/.hermes-update.lock"; do
    if [[ -e "$lock" ]] && ! flock -n "$lock" true 2>/dev/null; then
      return 0
    fi
  done
  # Update markers are created while an update runs and removed when it ends;
  # one left behind by a killed update is stale, so age-gate them (a live
  # update is covered by the flock probe above in any case).
  local marker
  for marker in "${home}/.hermes/.hermes-update-in-progress" \
                "${home}/.hermes/.hermes-update-paused-gateways.lock" \
                "${gd}/hermes-update-pull"; do
    if [[ -e "$marker" ]]; then
      if [[ -n "$(find "$marker" -maxdepth 0 -mmin -120 -print 2>/dev/null)" ]]; then
        return 0
      fi
    fi
  done
  return 1
}

# _git_checkout_prune_refs DIR REF: drop every ref that would keep the old
# (pre-re-shallow) history reachable, so the following gc can actually reclaim
# it: remote-tracking refs other than origin/<REF> (plus the origin/HEAD
# symref), every tag (tag accumulation: gmhart's WebUI had 1851), and every
# local branch except the one we are about to reset to <REF>. The reflogs are
# expired by git_checkout_hygiene. Best-effort: warnings only.
#
# Deleting a tenant-created branch/tag is destructive, so every one is logged
# (the converge output is the job log). Cosmetic consequence: with no tags left
# the WebUI's version string shows a bare commit SHA instead of a tag name.
_git_checkout_prune_refs() {
  local dir="$1" ref="$2"
  local keep_remote="refs/remotes/origin/${ref}"

  # Remote-tracking refs: only origin/<REF> may survive. (A ref with the same
  # name as <REF> is kept — for a tag ref, the tag loop below then removes it,
  # which is fine: the tip we need is already in FETCH_HEAD.)
  local rref
  while IFS= read -r rref; do
    [[ -z "$rref" || "$rref" == "$keep_remote" ]] && continue
    if _git_checkout_run "$dir" update-ref -d "$rref" >/dev/null 2>&1; then
      log "deleted remote-tracking ref ${rref} in ${dir}"
    else
      warn "could not delete ref ${rref} in ${dir}"
    fi
  done < <(_git_checkout_run "$dir" for-each-ref --format='%(refname)' refs/remotes 2>/dev/null || true)
  local headref="${dir}/.git/refs/remotes/origin/HEAD"
  if [[ -e "$headref" || -L "$headref" ]]; then
    _git_checkout_run "$dir" symbolic-ref -d refs/remotes/origin/HEAD >/dev/null 2>&1 \
      || rm -f "$headref" 2>/dev/null || warn "could not delete ${headref}"
  fi

  # Tags: none are needed for a pinned deploy checkout, and they pin history.
  local tag
  while IFS= read -r tag; do
    [[ -z "$tag" ]] && continue
    if _git_checkout_run "$dir" tag -d "$tag" >/dev/null 2>&1; then
      log "deleted tag ${tag} in ${dir}"
    else
      warn "could not delete tag ${tag} in ${dir}"
    fi
  done < <(_git_checkout_run "$dir" tag -l 2>/dev/null || true)

  # Local branches: keep only <REF>. A branch that is currently checked out
  # cannot be deleted with -D, so detach HEAD first — unless HEAD is already on
  # <REF> (the normal case: converge checks out <REF> before pruning).
  local cur_branch
  cur_branch="$(_git_checkout_run "$dir" symbolic-ref -q --short HEAD 2>/dev/null || true)"
  if [[ -n "$cur_branch" && "$cur_branch" != "$ref" ]]; then
    _git_checkout_run "$dir" checkout --detach -q >/dev/null 2>&1 || true
  fi
  local bref
  while IFS= read -r bref; do
    [[ -z "$bref" ]] && continue
    local bname="${bref#refs/heads/}"
    [[ "$bname" == "$ref" ]] && continue
    if _git_checkout_run "$dir" branch -D "$bname" >/dev/null 2>&1; then
      log "deleted local branch ${bname} in ${dir}"
    else
      warn "could not delete local branch ${bname} in ${dir}"
    fi
  done < <(_git_checkout_run "$dir" for-each-ref --format='%(refname)' refs/heads 2>/dev/null || true)
}

# _git_checkout_drop_stale_keeps DIR: a pack-*.keep left behind by an
# interrupted fetch or gc (e.g. gmhart's "fetch-pack ... on swan", months old)
# pins its pack against gc forever. A keep file is only meaningful while the
# fetch/gc that wrote it is running, so drop keep files older than 24h. (A
# keep file never protects data from being lost, only from being repacked, so
# removing a stale one is safe: gc still keeps everything reachable.)
_git_checkout_drop_stale_keeps() {
  local dir="$1"
  local packdir="${dir}/.git/objects/pack"
  [[ -d "$packdir" ]] || return 0
  local keep
  while IFS= read -r -d '' keep; do
    if rm -f "$keep" 2>/dev/null; then
      log "removed stale pack keep file: ${keep}"
    else
      warn "could not remove stale pack keep file: ${keep}"
    fi
  done < <(find "$packdir" -maxdepth 1 -type f -name 'pack-*.keep' -mmin +1440 -print0 2>/dev/null)
}

# git_checkout_hygiene DIR: sweep stale temp packs, then repack (pruning
# unreachable objects). A shallow checkout also drops its reflogs so the old
# (pre-re-shallow) history becomes collectable. Best-effort, always returns 0.
git_checkout_hygiene() {
  local dir="$1"
  [[ -d "${dir}/.git" ]] || return 0

  # A killed `git fetch` leaves tmp_pack_* in objects/pack forever. A fetch in
  # flight is never a day old, so age-gate the sweep at 24h.
  local packdir="${dir}/.git/objects/pack"
  if [[ -d "$packdir" ]]; then
    local f
    while IFS= read -r -d '' f; do
      if rm -f "$f" 2>/dev/null; then
        log "removed stale git temp pack: ${f}"
      else
        warn "could not remove stale git temp pack: ${f}"
      fi
    done < <(find "$packdir" -maxdepth 1 -type f -name 'tmp_pack_*' -mmin +1440 -print0 2>/dev/null)
  fi

  # Stale pack .keep files pin their packs against gc. Swept here (not only in
  # converge) so checkouts that are only hygiene-converged — hermes-agent is
  # deliberately never re-shallowed — also get them dropped (9 on swan, 442 MiB).
  _git_checkout_drop_stale_keeps "$dir"

  if _git_checkout_locked "$dir"; then
    log "skipping git gc for ${dir}: a git or hermes update lock is held"
    return 0
  fi

  local shallow
  shallow="$(_git_checkout_run "$dir" rev-parse --is-shallow-repository 2>/dev/null || true)"
  if [[ "$shallow" == "true" ]]; then
    _git_checkout_run "$dir" reflog expire --expire=now --all >/dev/null 2>&1 || true
  fi

  local t0=$SECONDS
  # A gc on a large partial clone can be slow; bound it so a provisioning step
  # does not hang on it. (gc is safe to retry, so a timeout just warns.)
  if GIT_CHECKOUT_TIMEOUT="${GIT_CHECKOUT_GC_TIMEOUT:-300}" \
      _git_checkout_run "$dir" gc --prune=now --quiet >/dev/null 2>&1; then
    log "git gc finished for ${dir} in $((SECONDS - t0))s"
  else
    warn "git gc failed or timed out for ${dir}; continuing"
  fi
  return 0
}

# git_checkout_converge DIR REPO REF: see the header comment.
git_checkout_converge() {
  local dir="$1" repo="$2" ref="$3"
  GIT_CHECKOUT_CHANGED=0
  if [[ -z "$dir" || -z "$repo" || -z "$ref" ]]; then
    warn "git_checkout_converge: usage: <dir> <repo> <ref>"
    return 1
  fi

  local parent before="" after=""
  parent="$(dirname "$dir")"

  if [[ ! -d "${dir}/.git" ]]; then
    log "cloning ${repo} (${ref}) into ${dir}"
    _git_checkout_run "$parent" clone --depth 1 --single-branch --no-tags \
      --branch "$ref" "$repo" "$dir" || {
      warn "git clone failed: ${repo} (${ref}) -> ${dir}"
      return 1
    }
    GIT_CHECKOUT_CHANGED=1
  else
    before="$(_git_checkout_run "$dir" rev-parse HEAD 2>/dev/null || true)"
    if ! _git_checkout_run "$dir" remote set-url origin "$repo" 2>/dev/null; then
      # A checkout with no origin remote (cloned by hand, or a stray copy):
      # add it rather than failing the converge.
      _git_checkout_run "$dir" remote add origin "$repo" || {
        warn "git remote set-url/add origin failed for ${dir}"
        return 1
      }
    fi
    # Fetch only <ref> at depth 1 and never fetch tags: a deploy checkout needs
    # no other branch, and every extra ref (tags included) would keep the old
    # history reachable so the gc below could not reclaim it. Fetching at depth
    # 1 into a full-history checkout re-shallows it.
    _git_checkout_run "$dir" remote set-branches origin "$ref" >/dev/null 2>&1 || true
    _git_checkout_run "$dir" fetch --depth 1 --no-tags origin "$ref" || {
      warn "git fetch --depth 1 failed for ${dir} (${ref})"
      return 1
    }
    # Put HEAD on the branch named <ref> at the fetched tip first, so a dirty
    # worktree fails before anything is deleted. Deliberately no --force: a
    # local edit that collides with the new tip (or an untracked file at a
    # newly-tracked path) must fail loudly rather than silently discard tenant
    # state. `checkout -B` moves an existing same-named branch to FETCH_HEAD
    # without --force.
    if ! _git_checkout_run "$dir" checkout -q -B "$ref" FETCH_HEAD >/dev/null 2>&1; then
      warn "could not check out ${ref} (${dir} has local changes or untracked files that collide with the new tip); resolve them and re-run"
      return 1
    fi
    # Then drop every other ref that would pin the old history (tags, other
    # remote-tracking refs, stale local branches) so the gc can reclaim it.
    _git_checkout_prune_refs "$dir" "$ref"
    after="$(_git_checkout_run "$dir" rev-parse HEAD 2>/dev/null || true)"
    if [[ "$before" != "$after" ]]; then
      GIT_CHECKOUT_CHANGED=1
      log "updated ${dir}: ${before:0:12} -> ${after:0:12}"
    else
      log "unchanged ${dir} at ${after:0:12}"
    fi
  fi

  git_checkout_hygiene "$dir" || true
  return 0
}

# git_checkout_trigger_tidy: run the host's cleanup + dedupe units (best-effort).
# Starts each unit separately so a host that has only one of them (e.g. the
# dedupe unit was not installed) still gets the cleanup; `systemctl start
# --no-block` on an already-active oneshot is a no-op, so a re-trigger during a
# running tidy is harmless.
git_checkout_trigger_tidy() {
  if ! command -v systemctl >/dev/null 2>&1; then
    warn "systemd not available on this host; skipping post-update cleanup"
    return 0
  fi
  local started=0 unit
  for unit in kunguru-tidy.service duperemove-home.service; do
    if [[ ! -f "/etc/systemd/system/${unit}" ]]; then
      log "tidy unit not installed on this host: ${unit} (run bootstrap --only tidy)"
      continue
    fi
    if systemctl start --no-block "$unit"; then
      log "triggered ${unit}"
      started=1
    else
      warn "could not start ${unit}; continuing"
    fi
  done
  if [[ "$started" == "0" ]]; then
    warn "no tidy/dedupe unit installed on this host (run bootstrap --only tidy); skipping post-update cleanup"
  fi
  return 0
}
