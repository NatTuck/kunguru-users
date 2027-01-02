#!/usr/bin/env bash
# kunguru bootstrap orchestrator.
#
# Converges the infrastructure that precedes user provisioning:
#   * passwordless ssh access for the controller (ssh-access)
#   * WireGuard hub adopt/verify (wireguard)
#   * Snikket containers on the gateway (snikket)   [if the instance has a snikket block]
#   * Fluxer on the gateway (fluxer)                [if the instance has a fluxer block]
#   * the Olla LLM gateway on the gateway (olla)
#   * nginx owning 80/443 + Snikket/Fluxer/Olla reverse proxies (nginx)
#   * disk hygiene on user hosts: duperemove + tidy/dedupe timers (tidy)
#
# Which messaging platforms a deployment runs is decided by its instance
# config (deploy/instances/<name>.json): a `snikket` / `fluxer` block present =
# enabled (and its bootstrap step + nginx vhost run); absent = disabled.
# group.conf carries the controller inventory and operational knobs; the
# instance is selected by INSTANCE=<name> in group.conf or --instance <name>.
#
# Run it from ANY machine that can reach the group over ssh (it does not need
# to be the host the web app runs on):
#
#   cp scripts/bootstrap/group.conf.example scripts/bootstrap/group.conf  # edit it
#   ./scripts/bootstrap/bootstrap.sh --check
#   ./scripts/bootstrap/bootstrap.sh --apply
#   ./scripts/bootstrap/bootstrap.sh --apply --only wireguard
#   ./scripts/bootstrap/bootstrap.sh --apply --only fluxer --instance kunguru.net
#   ./scripts/bootstrap/bootstrap.sh --apply --only tidy   # disk hygiene on user hosts
#
# Every step is idempotent and safe to re-run.

set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${DIR}/../lib/common.sh"
CONF="${DIR}/group.conf"

MODE="--check"
ONLY=""
WAIT_CERTS=0
INSTANCE_ARG=""
while (($#)); do
  case "$1" in
    --check) MODE="--check"; shift ;;
    --apply) MODE="--apply"; shift ;;
    --only) ONLY="${2:?--only requires a step name}"; shift 2 ;;
    --instance) INSTANCE_ARG="${2:?--instance requires a name}"; shift 2 ;;
    --wait-certs) WAIT_CERTS=1; shift ;;
    *) echo "usage: bootstrap.sh [--check|--apply] [--only step] [--instance name] [--wait-certs]" >&2; exit 1 ;;
  esac
done

if [[ ! -f "$CONF" ]]; then
  echo "missing inventory: $CONF (copy group.conf.example and edit)" >&2
  exit 1
fi
# shellcheck source=group.conf.example
source "$CONF"

need() { [[ -n "${!1:-}" ]] || { echo "group.conf: missing $1" >&2; exit 1; }; }
# Small local logger/abort helpers for the orchestrator itself. (lib/common.sh
# is prepended only to the remote ensure scripts via run_remote, so
# bootstrap.sh cannot rely on its log/warn/fail.)
log()  { printf '[bootstrap] %s\n' "$*"; }
warn() { printf '[bootstrap][warn] %s\n' "$*" >&2; }
fail() { printf '[bootstrap][error] %s\n' "$*" >&2; exit 1; }
need BOOTSTRAP_SSH_USER
need PUBLIC_IP
need PUBLIC_FQDN

# --- Instance config (platforms + domains) ---------------------------------
# deploy/instances/<name>.json decides which messaging platforms this
# deployment runs: a `snikket` / `fluxer` block present = enabled; absent =
# disabled. The name comes from --instance or INSTANCE= in group.conf.
# INSTANCE names deploy/instances/<name>.json; it is required (no built-in
# default) so a deployment can never silently adopt another one's identity.
INSTANCE="${INSTANCE_ARG:-${INSTANCE:-}}"
[[ -n "$INSTANCE" ]] || {
  echo "group.conf: missing INSTANCE (or pass --instance <name>): the instance JSON decides the platforms and domains" >&2
  exit 1
}
REPO_ROOT="$(cd "$DIR/../.." && pwd)"
INSTANCE_JSON="${REPO_ROOT}/deploy/instances/${INSTANCE}.json"
[[ -f "$INSTANCE_JSON" ]] || { echo "instance config not found: $INSTANCE_JSON" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 is required to read ${INSTANCE_JSON}" >&2; exit 1; }

# Stale group.conf Snikket identity (if any) is ignored: it lives in the
# instance JSON now. Warn rather than silently accept a divergence.
if [[ -n "${SNIKKET_HOST:-}" || -n "${SNIKKET_DOMAIN:-}" ]]; then
  echo "note: SNIKKET_HOST/SNIKKET_DOMAIN in group.conf are ignored; they come from ${INSTANCE_JSON}" >&2
  unset SNIKKET_HOST SNIKKET_DOMAIN
fi

# Parse the instance JSON into shell assignments (evaluated below). Empty
# values = platform absent. Exits non-zero on invalid JSON.
inst_vars="$(python3 - "$INSTANCE_JSON" <<'PY'
import json, shlex, sys
d = json.load(open(sys.argv[1]))
def block(key):
    b = d.get(key)
    if not isinstance(b, dict):
        return "", ""
    return str(b.get("host") or "").strip(), str(b.get("domain") or "").strip()
sh, sd = block("snikket")
fh, fd = block("fluxer")
out = {
    "SITES_CERT": str(d.get("sitesCert") or "").strip(),
    "SNIKKET_HOST": sh, "SNIKKET_DOMAIN": sd,
    "FLUXER_HOST": fh, "FLUXER_DOMAIN": fd,
}
for k, v in out.items():
    print(f"{k}={shlex.quote(v)}")
PY
)" || { echo "could not parse ${INSTANCE_JSON}" >&2; exit 1; }
eval "$inst_vars"

# Snikket/Fluxer enabled iff their block is present (host + domain non-empty).
SNIKKET_ENABLED=0; [[ -n "$SNIKKET_HOST" && -n "$SNIKKET_DOMAIN" ]] && SNIKKET_ENABLED=1
FLUXER_ENABLED=0;  [[ -n "$FLUXER_HOST"  && -n "$FLUXER_DOMAIN"  ]] && FLUXER_ENABLED=1
[[ -n "$SITES_CERT" ]] || { echo "${INSTANCE_JSON}: \"sitesCert\" is required (the shared TLS cert name)" >&2; exit 1; }

declare -A SSH_BY_HOST=()
for h in "${!HOST_ROLES[@]}"; do SSH_BY_HOST[$h]="${HOST_SSH[$h]:-$h}"; done

# A platform block's host must name a host in the inventory (server/config.ts
# enforces the same thing for the app); otherwise SSH_BY_HOST[$host] would fail
# later with an opaque "unbound variable".
if (( SNIKKET_ENABLED )) && [[ -z "${SSH_BY_HOST[$SNIKKET_HOST]:-}" ]]; then
  echo "${INSTANCE_JSON}: snikket.host '${SNIKKET_HOST}' is not a host in group.conf (HOST_ROLES/HOST_SSH)" >&2
  exit 1
fi
if (( FLUXER_ENABLED )) && [[ -z "${SSH_BY_HOST[$FLUXER_HOST]:-}" ]]; then
  echo "${INSTANCE_JSON}: fluxer.host '${FLUXER_HOST}' is not a host in group.conf (HOST_ROLES/HOST_SSH)" >&2
  exit 1
fi

HUB=""
for h in "${!HOST_ROLES[@]}"; do [[ "${HOST_ROLES[$h]}" == "hub" ]] && HUB="$h"; done
[[ -n "$HUB" ]] || { echo "group.conf: no host with role=hub" >&2; exit 1; }

ssh_addr() { echo "${SSH_BY_HOST[$1]}"; }

# run_remote USER SSH_HOST SCRIPT [KEY=VAL...]
# Pipes lib + env exports + script to `sudo bash -s` on the target.
run_remote() {
  local user="$1" rhost="$2" script="$3"
  shift 3
  {
    local kv name val
    for kv in "$@"; do
      name="${kv%%=*}"
      val="${kv#*=}"
      printf 'export %s=%q\n' "$name" "$val"
    done
    cat "$LIB"
    cat "$DIR/$script"
  } | ssh -o BatchMode=yes -o ConnectTimeout=10 "${user}@${rhost}" 'sudo -n bash -s'
}

# run_check USER SSH_HOST: non-destructive status read via a shell snippet.
run_check() {
  local user="$1" rhost="$2"
  local stmt='set -e
echo "  host: $(hostname)  distro: $(. /etc/os-release; echo $PRETTY_NAME)"
echo "  sudo:  $(sudo -n true 2>/dev/null && echo ok || echo FAIL)"
echo "  wg:    $(ip -brief addr show 2>/dev/null | grep -q wg && echo up || echo down)  $(systemctl is-active wg-quick@wg0 2>/dev/null || true)"
echo "  docker:$(command -v docker >/dev/null && docker --version || echo none)"
echo "  nginx: $(command -v nginx >/dev/null && nginx -v 2>&1 || echo none)"
  echo "  snikket:$(docker inspect snikket >/dev/null 2>&1 && echo containers-present || (test -d /etc/snikket && echo config-only || echo none))"
  echo "  fluxer: $(test -f /opt/fluxer/compose.yaml && echo config-present || echo none)  health=$(curl -fsS -m 3 http://127.0.0.1:'"${FLUXER_PORT:-8080}"'/_health 2>/dev/null || echo down)"
  echo "  olla:  $(systemctl is-active olla 2>/dev/null || echo none)"
  echo "  tidy:  $(test -x /usr/local/sbin/kunguru-tidy.sh && echo script-ok || echo no-script)  duperemove=$(command -v duperemove >/dev/null && echo ok || echo missing)  tidy-timer=$(systemctl is-enabled kunguru-tidy.timer 2>/dev/null | head -1 || true)  dedupe-timer=$(systemctl is-enabled duperemove-home.timer 2>/dev/null | head -1 || true)"'
  ssh -o BatchMode=yes -o ConnectTimeout=10 "${user}@${rhost}" 'sudo -n bash -s' <<<"$stmt"
}

user_can_sudo() {
  local user="$1" rhost="$2"
  ssh -o BatchMode=yes -o ConnectTimeout=10 "${user}@${rhost}" 'sudo -n true' 2>/dev/null
}

step() { echo; echo "===== step: $1 ====="; }

apply_step_ssh_access() {
  [[ -z "$INIT_SSH_USER" ]] && { echo "INIT_SSH_USER unset; skipping ssh-access"; return; }
  need CONTROLLER_SSH_KEY
  [[ -f "${CONTROLLER_SSH_KEY/#\~/$HOME}" ]] || { echo "controller key not found: $CONTROLLER_SSH_KEY" >&2; exit 1; }
  local pub
  pub="$(cat "${CONTROLLER_SSH_KEY/#\~/$HOME}")"
  local h
  for h in "${!HOST_ROLES[@]}"; do
    step "ssh-access: $h"
    run_remote "$INIT_SSH_USER" "$(ssh_addr "$h")" ensure-ssh-access.sh \
      BOOTSTRAP_SSH_USER="$BOOTSTRAP_SSH_USER" PUBKEY="$pub"
    user_can_sudo "$BOOTSTRAP_SSH_USER" "$(ssh_addr "$h")" \
      || { echo "ssh-access verify FAILED for ${BOOTSTRAP_SSH_USER}@$h" >&2; exit 1; }
  done
}

# WG_HOSTS: name=ip for every group host, used for /etc/hosts on hub + peers.
build_wg_hosts() {
  local out="" h
  for h in "${!HOST_PEER_IP[@]}"; do out+="${h}=${HOST_PEER_IP[$h]} "; done
  [[ -n "$HUB" ]] && out+="${HUB}=${WG_HUB_IP} "
  echo "$out"
}

apply_step_wireguard() {
  local reach=() h
  for h in "${!HOST_PEER_IP[@]}"; do reach+=("${HOST_PEER_IP[$h]}"); done
  step "wireguard (hub ${HUB})"
  run_remote "$BOOTSTRAP_SSH_USER" "$(ssh_addr "$HUB")" ensure-wireguard.sh \
    HOSTNAME_BOOTSTRAP="$HUB" \
    WG_IFACE="$WG_IFACE" WG_HUB_IP="$WG_HUB_IP" \
    WG_SUBNET="$WG_SUBNET" WG_PORT="$WG_PORT" \
    REACH_HOSTS="${reach[*]}" \
    WG_HOSTS="$(build_wg_hosts)" \
    WG_NAT_IFACE="${WG_NAT_IFACE:-}"
}

# Bring up hosts with role=peer (they dial the hub), then add them as peers on
# the hub. Key exchange: each peer generates its key and prints the public key.
apply_step_wireguard_peers() {
  local peers=() h
  for h in "${!HOST_ROLES[@]}"; do
    [[ "${HOST_ROLES[$h]}" == "peer" ]] && peers+=("$h")
  done
  ((${#peers[@]})) || { log "no peer-role hosts"; return 0; }

  local hubpub
  hubpub="$(ssh -o BatchMode=yes -o ConnectTimeout=10 \
    "${BOOTSTRAP_SSH_USER}@$(ssh_addr "$HUB")" \
    "sudo -n wg show ${WG_IFACE} public-key" 2>/dev/null)"
  [[ -n "$hubpub" ]] || fail "could not read hub ${WG_IFACE} public key"

  local specs=() out pub
  for h in "${peers[@]}"; do
    step "wireguard peer: $h"
    out="$(run_remote "$BOOTSTRAP_SSH_USER" "$(ssh_addr "$h")" ensure-wireguard-peer.sh \
      WG_IFACE="$WG_IFACE" WG_PEER_IP="${HOST_PEER_IP[$h]}" WG_SUBNET="$WG_SUBNET" \
      WG_HUB_PUBKEY="$hubpub" WG_HUB_ENDPOINT="${PUBLIC_IP}:${WG_PORT}" \
      WG_PEER_DEFAULT_GATEWAY="${WG_PEER_DEFAULT_GATEWAY:-0}" \
      WG_HOSTS="$(build_wg_hosts)" 2>&1)"
    printf '%s\n' "$out"
    pub="$(printf '%s\n' "$out" | sed -n 's/.*peer public key: //p' | tail -1)"
    [[ -n "$pub" ]] || fail "could not read peer public key for $h"
    specs+=("${h}=${pub}=${HOST_PEER_IP[$h]}")
  done

  step "wireguard (hub ${HUB}) add peers"
  run_remote "$BOOTSTRAP_SSH_USER" "$(ssh_addr "$HUB")" ensure-wireguard.sh \
    HOSTNAME_BOOTSTRAP="$HUB" WG_IFACE="$WG_IFACE" WG_HUB_IP="$WG_HUB_IP" \
    WG_SUBNET="$WG_SUBNET" WG_PORT="$WG_PORT" \
    WG_HOSTS="$(build_wg_hosts)" WG_NAT_IFACE="${WG_NAT_IFACE:-}" \
    WG_PEERS="${specs[*]}"
}

apply_step_snikket() {
  if (( ! SNIKKET_ENABLED )); then
    echo "== snikket: disabled in instance '${INSTANCE}' (no snikket block) =="
    return 0
  fi
  need SNIKKET_ADMIN_EMAIL
  step "snikket (${SNIKKET_HOST})"
  run_remote "$BOOTSTRAP_SSH_USER" "${SSH_BY_HOST[$SNIKKET_HOST]}" ensure-snikket.sh \
    SNIKKET_DOMAIN="$SNIKKET_DOMAIN" SNIKKET_ADMIN_EMAIL="$SNIKKET_ADMIN_EMAIL" \
    SNIKKET_TWEAK_HTTP_PORT="${SNIKKET_TWEAK_HTTP_PORT:-5080}" \
    SNIKKET_TWEAK_HTTPS_PORT="${SNIKKET_TWEAK_HTTPS_PORT:-5443}"
}

# apply_step_fluxer: converge a full Fluxer instance on FLUXER_HOST from the
# tracked, secret-free templates in fluxer/<instance>/.
apply_step_fluxer() {
  if (( ! FLUXER_ENABLED )); then
    echo "== fluxer: disabled in instance '${INSTANCE}' (no fluxer block) =="
    return 0
  fi
  local tpl_dir="${FLUXER_TEMPLATE_DIR:-fluxer/${INSTANCE}}"
  local compose_tpl="${REPO_ROOT}/${tpl_dir}/compose.yaml.tmpl"
  local env_tpl="${REPO_ROOT}/${tpl_dir}/fluxer.env.tmpl"
  [[ -f "$compose_tpl" ]] || { echo "missing Fluxer compose template: $compose_tpl" >&2; exit 1; }
  [[ -f "$env_tpl" ]] || { echo "missing Fluxer env template: $env_tpl" >&2; exit 1; }
  step "fluxer (${FLUXER_HOST})"
  run_remote "$BOOTSTRAP_SSH_USER" "${SSH_BY_HOST[$FLUXER_HOST]}" ensure-fluxer.sh \
    FLUXER_DOMAIN="$FLUXER_DOMAIN" \
    FLUXER_PORT="${FLUXER_PORT:-8080}" \
    FLUXER_VERSION="${FLUXER_VERSION:-2026.1229.162338}" \
    FLUXER_LIVEKIT_NODE_IP="${FLUXER_LIVEKIT_NODE_IP:-$PUBLIC_IP}" \
    FLUXER_BACKUP_SCHEDULE="${FLUXER_BACKUP_SCHEDULE:-daily}" \
    FLUXER_BACKUP_KEEP="${FLUXER_BACKUP_KEEP:-7}" \
    FLUXER_BACKUP_HOUR="${FLUXER_BACKUP_HOUR:-3}" \
    FLUXER_COMPOSE_TEMPLATE_B64="$(base64 < "$compose_tpl" | tr -d '\n')" \
    FLUXER_ENV_TEMPLATE_B64="$(base64 < "$env_tpl" | tr -d '\n')"
}

apply_step_olla() {
  local ohost="${OLLA_HOST:-$HUB}"
  local template="${OLLA_CONFIG_TEMPLATE:-}"
  local tpl_b64=""
  if [[ -n "$template" ]]; then
    local tpl_path="$DIR/../$template"
    [[ -f "$tpl_path" ]] || { echo "missing OLLA_CONFIG_TEMPLATE: $tpl_path" >&2; exit 1; }
    tpl_b64="$(base64 < "$tpl_path" | tr -d '\n')"
  fi
  step "olla (${ohost})"
  run_remote "$BOOTSTRAP_SSH_USER" "${SSH_BY_HOST[$ohost]}" ensure-olla.sh \
    OLLA_REPO="${OLLA_REPO:-NatTuck/olla}" \
    OLLA_VERSION="${OLLA_VERSION:-}" \
    OLLA_PORT="${OLLA_PORT:-40114}" \
    OLLA_BIND="${OLLA_BIND:-127.0.0.1}" \
    OLLA_DOMAIN="${OLLA_DOMAIN:-}" \
    OLLA_PROFILES_DIR="${OLLA_PROFILES_DIR:-/etc/olla/profiles}" \
    OLLA_UPSTREAM_URL="${OLLA_UPSTREAM_URL:-}" \
    OLLA_UPSTREAM_NAME="${OLLA_UPSTREAM_NAME:-raven}" \
    OLLA_UPSTREAM_TOKEN="${OLLA_UPSTREAM_TOKEN:-}" \
    OLLA_APP_KEY="${OLLA_APP_KEY:-}" \
    OLLA_CONFIG_TEMPLATE_B64="$tpl_b64"
}

# apply_step_tidy: disk hygiene on every user host: duperemove, the
# kunguru-tidy cleanup script, and the tidy/dedupe systemd timers. Runs on every
# non-hub host (role=peer or role=lanpeer -- Hermes instances live on the user
# servers, not the gateway); on a single-host inventory (all roles on one
# machine) the hub holds the tenants too, so it runs there.
# TIDY_APPLY=1 in group.conf runs the cleanup for real during the step (default
# dry-run so the operator can inspect the plan first).
apply_step_tidy() {
  local targets=() h
  for h in "${!HOST_ROLES[@]}"; do
    [[ "${HOST_ROLES[$h]}" == "hub" ]] && continue
    targets+=("$h")
  done
  if ((${#HOST_ROLES[@]} == 1)); then
    targets=("$HUB")
  fi
  ((${#targets[@]})) || { log "tidy: no user hosts (non-hub) in the inventory; nothing to do"; return 0; }

  for h in "${targets[@]}"; do
    step "tidy (user host ${h})"
    run_remote "$BOOTSTRAP_SSH_USER" "$(ssh_addr "$h")" ensure-tidy.sh \
      TIDY_CACHE_AGE_DAYS="${TIDY_CACHE_AGE_DAYS:-14}" \
      TIDY_SCHEDULE="${TIDY_SCHEDULE:-*-*-* 03:30:00}" \
      DEDUPE_SCHEDULE="${DEDUPE_SCHEDULE:-Sun *-*-* 03:00:00}" \
      TIDY_APPLY="${TIDY_APPLY:-0}"
  done
}

apply_step_nginx() {
  step "nginx (${HUB} owns 80/443)"
  run_remote "$BOOTSTRAP_SSH_USER" "$(ssh_addr "$HUB")" ensure-nginx.sh \
    SNIKKET_DOMAIN="$SNIKKET_DOMAIN" \
    SNIKKET_TWEAK_HTTP_PORT="${SNIKKET_TWEAK_HTTP_PORT:-5080}" \
    SNIKKET_TWEAK_HTTPS_PORT="${SNIKKET_TWEAK_HTTPS_PORT:-5443}" \
    WG_IFACE="$WG_IFACE" DNAT_TARGETS="${DNAT_TARGETS:-10.0.1.2}" \
    OLLA_DOMAIN="${OLLA_DOMAIN:-}" \
    OLLA_PORT="${OLLA_PORT:-40114}" \
    SITES_CERT="$SITES_CERT" \
    FLUXER_DOMAIN="${FLUXER_DOMAIN:-}" \
    FLUXER_PORT="${FLUXER_PORT:-8080}" \
    FLUXER_CERT="$SITES_CERT"
}

# Wait for Snikket's cert-manager to obtain certs (proxied through nginx :80).
snikket_cert_ready() {
  local h="$SNIKKET_HOST" data dom="${SNIKKET_DOMAIN}"
  data="$(ssh -o BatchMode=yes -o ConnectTimeout=10 \
    "${BOOTSTRAP_SSH_USER}@$(ssh_addr "$h")" \
    "sudo -n SNIKKET_DOMAIN='${dom}' bash -s" <<'EOF'
set -e
d=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/snikket"}}{{.Source}}{{end}}{{end}}' snikket 2>/dev/null)
[[ -n "$d" && -f "$d/letsencrypt/live/${SNIKKET_DOMAIN}/fullchain.pem" ]] && echo ready || echo pending
EOF
  )" 2>/dev/null
  [[ "$data" == ready ]]
}

do_apply() {
  [[ -z "$ONLY" || "$ONLY" == "ssh-access" ]] && apply_step_ssh_access

  # A single host has no peers to reach, so WireGuard is skipped by default
  # (SKIP_WIREGUARD=1 forces the skip on a multi-host setup; --only wireguard
  # still runs it explicitly).
  local skip_wg=0
  if ((${#HOST_ROLES[@]} == 1)); then skip_wg=1; fi
  if [[ "${SKIP_WIREGUARD:-0}" == "1" ]]; then skip_wg=1; fi
  if [[ "$ONLY" == "wireguard" || "$ONLY" == "wireguard-peers" ]]; then skip_wg=0; fi
  if (( skip_wg )); then
    echo "== wireguard: skipped (single host or SKIP_WIREGUARD=1) =="
  else
    if [[ -z "$ONLY" || "$ONLY" == "wireguard" ]]; then
      apply_step_wireguard
      apply_step_wireguard_peers
    fi
    [[ "$ONLY" == "wireguard-peers" ]] && apply_step_wireguard_peers
  fi
  if [[ "$ONLY" == "snikket" && $SNIKKET_ENABLED -eq 0 ]]; then
    echo "instance '${INSTANCE}' has no snikket block; snikket is disabled" >&2; exit 1
  fi
  if [[ "$ONLY" == "fluxer" && $FLUXER_ENABLED -eq 0 ]]; then
    echo "instance '${INSTANCE}' has no fluxer block; fluxer is disabled" >&2; exit 1
  fi
  if [[ -z "$ONLY" || "$ONLY" == "snikket" ]]; then apply_step_snikket; fi
  if [[ -z "$ONLY" || "$ONLY" == "fluxer" ]]; then apply_step_fluxer; fi
  if [[ -z "$ONLY" || "$ONLY" == "olla" ]]; then apply_step_olla; fi
  if [[ -z "$ONLY" || "$ONLY" == "tidy" ]]; then apply_step_tidy; fi
  if [[ -z "$ONLY" || "$ONLY" == "nginx" ]]; then apply_step_nginx; fi

  # Snikket's cert-manager obtains certs on its OWN schedule (startup + hourly
  # anacron). We never force ACME runs here. When certs exist, converge nginx
  # to HTTPS. Without --wait-certs we just tell the operator what to do.
  if [[ -z "$ONLY" ]] && (( SNIKKET_ENABLED )); then
    if (( WAIT_CERTS )); then
      echo; echo "===== waiting for Snikket certificates (own schedule; HTTP-01 via nginx) ====="
      local i=0
      while ! snikket_cert_ready; do
        i=$((i + 1))
        if (( i > 60 )); then
          echo "timed out after ~15 min; cert-manager retries hourly, so rerun later:" >&2
          echo "  ./scripts/bootstrap/bootstrap.sh --apply --only nginx" >&2
          exit 1
        fi
        echo "  ... not yet (${i}); checking again in 15s"
        sleep 15
      done
      echo "  Snikket certs present."
      apply_step_nginx
    else
      echo
      echo "NOTE: Snikket cert-manager obtains certs on its own hourly schedule."
      echo "Once they exist, enable the HTTPS vhost by re-running:"
      echo "  ./scripts/bootstrap/bootstrap.sh --apply --only nginx"
    fi
  fi
}

do_check() {
  echo "== group inventory =="
  echo "  hub:            $HUB ($PUBLIC_FQDN / $PUBLIC_IP)"
  echo "  ssh user:       $BOOTSTRAP_SSH_USER (init via ${INIT_SSH_USER:-<none>})"
  echo "  instance:       ${INSTANCE} (${INSTANCE_JSON})"
  if (( SNIKKET_ENABLED )); then
    echo "  snikket:        enabled — ${SNIKKET_DOMAIN} on ${SNIKKET_HOST}"
  else
    echo "  snikket:        disabled (no snikket block)"
  fi
  if (( FLUXER_ENABLED )); then
    echo "  fluxer:         enabled — ${FLUXER_DOMAIN} on ${FLUXER_HOST}"
  else
    echo "  fluxer:         disabled (no fluxer block)"
  fi
  echo "  olla:           ${OLLA_DOMAIN:-<unset>} on ${OLLA_HOST:-$HUB}"
  if ((${#HOST_ROLES[@]} == 1)) || [[ "${SKIP_WIREGUARD:-0}" == "1" ]]; then
    echo "  wireguard:      skipped (single host or SKIP_WIREGUARD=1)"
  else
    echo "  wireguard:      hub ${HUB} (${WG_HUB_IP:-<unset>})"
  fi
  for h in "${!HOST_ROLES[@]}"; do
    echo "== ${h} [${HOST_ROLES[$h]}] =="
    run_check "$BOOTSTRAP_SSH_USER" "$(ssh_addr "$h")" || \
      echo "  (unreachable as ${BOOTSTRAP_SSH_USER}; run --apply ssh-access)" 
  done
}

case "$MODE" in
  --check) do_check ;;
  --apply) do_apply ;;
  *) echo "usage: bootstrap.sh [--check|--apply] [--only step]"; exit 1 ;;
esac
