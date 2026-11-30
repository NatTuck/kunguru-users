#!/usr/bin/env bash
# kunguru bootstrap orchestrator.
#
# Converges the infrastructure that precedes user provisioning:
#   * passwordless ssh access for the controller (ssh-access)
#   * WireGuard hub adopt/verify (wireguard)
#   * Snikket containers on the gateway (snikket)
#   * the Olla LLM gateway on the gateway (olla)
#   * nginx owning 80/443 + Snikket/Olla reverse proxies (nginx)
#
# Run it from ANY machine that can reach the group over ssh (it does not need
# to be the host the web app runs on):
#
#   cp scripts/bootstrap/group.conf.example scripts/bootstrap/group.conf  # edit it
#   ./scripts/bootstrap/bootstrap.sh --check
#   ./scripts/bootstrap/bootstrap.sh --apply
#   ./scripts/bootstrap/bootstrap.sh --apply --only wireguard
#
# Every step is idempotent and safe to re-run.

set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${DIR}/../lib/common.sh"
CONF="${DIR}/group.conf"

MODE="--check"
ONLY=""
WAIT_CERTS=0
while (($#)); do
  case "$1" in
    --check) MODE="--check"; shift ;;
    --apply) MODE="--apply"; shift ;;
    --only) ONLY="${2:?--only requires a step name}"; shift 2 ;;
    --wait-certs) WAIT_CERTS=1; shift ;;
    *) echo "usage: bootstrap.sh [--check|--apply] [--only step] [--wait-certs]" >&2; exit 1 ;;
  esac
done

if [[ ! -f "$CONF" ]]; then
  echo "missing inventory: $CONF (copy group.conf.example and edit)" >&2
  exit 1
fi
# shellcheck source=group.conf.example
source "$CONF"

need() { [[ -n "${!1:-}" ]] || { echo "group.conf: missing $1" >&2; exit 1; }; }
need BOOTSTRAP_SSH_USER
need PUBLIC_IP
need PUBLIC_FQDN

declare -A SSH_BY_HOST=()
for h in "${!HOST_ROLES[@]}"; do SSH_BY_HOST[$h]="${HOST_SSH[$h]:-$h}"; done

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
  echo "  olla:  $(systemctl is-active olla 2>/dev/null || echo none)"'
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
  need SNIKKET_DOMAIN
  need SNIKKET_ADMIN_EMAIL
  step "snikket (${SNIKKET_HOST})"
  run_remote "$BOOTSTRAP_SSH_USER" "${SSH_BY_HOST[$SNIKKET_HOST]}" ensure-snikket.sh \
    SNIKKET_DOMAIN="$SNIKKET_DOMAIN" SNIKKET_ADMIN_EMAIL="$SNIKKET_ADMIN_EMAIL" \
    SNIKKET_TWEAK_HTTP_PORT="${SNIKKET_TWEAK_HTTP_PORT:-5080}" \
    SNIKKET_TWEAK_HTTPS_PORT="${SNIKKET_TWEAK_HTTPS_PORT:-5443}"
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

apply_step_nginx() {
  step "nginx (${HUB} owns 80/443)"
  run_remote "$BOOTSTRAP_SSH_USER" "$(ssh_addr "$HUB")" ensure-nginx.sh \
    SNIKKET_DOMAIN="$SNIKKET_DOMAIN" \
    SNIKKET_TWEAK_HTTP_PORT="${SNIKKET_TWEAK_HTTP_PORT:-5080}" \
    SNIKKET_TWEAK_HTTPS_PORT="${SNIKKET_TWEAK_HTTPS_PORT:-5443}" \
    WG_IFACE="$WG_IFACE" DNAT_TARGETS="${DNAT_TARGETS:-10.0.1.2}" \
    OLLA_DOMAIN="${OLLA_DOMAIN:-}" \
    OLLA_PORT="${OLLA_PORT:-40114}"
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
  if [[ -z "$ONLY" || "$ONLY" == "snikket" ]]; then apply_step_snikket; fi
  if [[ -z "$ONLY" || "$ONLY" == "olla" ]]; then apply_step_olla; fi
  if [[ -z "$ONLY" || "$ONLY" == "nginx" ]]; then apply_step_nginx; fi

  # Snikket's cert-manager obtains certs on its OWN schedule (startup + hourly
  # anacron). We never force ACME runs here. When certs exist, converge nginx
  # to HTTPS. Without --wait-certs we just tell the operator what to do.
  if [[ -z "$ONLY" ]] && [[ -n "$SNIKKET_DOMAIN" ]]; then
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
  echo "  snikket domain: ${SNIKKET_DOMAIN:-<unset>} on ${SNIKKET_HOST}"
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
