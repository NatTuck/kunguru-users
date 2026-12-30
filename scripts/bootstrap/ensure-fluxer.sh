# ensure-fluxer.sh  (run as root on the gateway host, via BOOTSTRAP_SSH_USER)
#
# Converges a full Fluxer instance (self-hosted, AGPL) on this host:
#   * /opt/fluxer/{compose.yaml,fluxer.env} rendered from the tracked,
#     secret-free templates in fluxer/<instance>/ (like olla/<instance>/)
#   * the container is up and healthy (/_health on 127.0.0.1:FLUXER_PORT)
#   * first-start setup, once (idempotent):
#       - setup token -> account identity = username (no email; locked after
#         the first account)
#       - the first admin account (operator socket, no captcha) + a password
#         set via a one-time reset link (/v1/auth/reset is not captcha-gated)
#       - instance config: captcha off, registration closed (no admin
#         registration URLs), direct messages on, setup marked configured
#   * the admin password is stored host-side in /etc/kunguru/fluxer/admin.env
#     (0600) and printed once
#
# Fluxer runs in PROXY mode behind the gateway nginx (which owns 80/443 and
# terminates TLS); Fluxer serves plain HTTP on 127.0.0.1:FLUXER_PORT. Voice and
# video (bundled LiveKit) stay ON and use the public 7881/tcp + 7882/udp ports.
#
# Idempotent: existing config/volume/accounts are adopted, never clobbered.
#
# Env:
#   FLUXER_DOMAIN (required)          e.g. fluxer.kunguru.net
#   FLUXER_PORT (8080)                loopback port nginx proxies to
#   FLUXER_VERSION (2026.1229.162338) pinned image tag
#   FLUXER_LIVEKIT_NODE_IP            public IP voice/video advertises (default: this host's)
#   FLUXER_BACKUP_SCHEDULE (daily) FLUXER_BACKUP_KEEP (7) FLUXER_BACKUP_HOUR (3)
#   FLUXER_COMPOSE_TEMPLATE_B64       tracked compose.yaml.tmpl (base64)
#   FLUXER_ENV_TEMPLATE_B64           tracked fluxer.env.tmpl (base64)

need FLUXER_DOMAIN
need FLUXER_COMPOSE_TEMPLATE_B64
need FLUXER_ENV_TEMPLATE_B64

domain="$FLUXER_DOMAIN"
port="${FLUXER_PORT:-8080}"
version="${FLUXER_VERSION:-2026.1229.162338}"
backup_schedule="${FLUXER_BACKUP_SCHEDULE:-daily}"
backup_keep="${FLUXER_BACKUP_KEEP:-7}"
backup_hour="${FLUXER_BACKUP_HOUR:-3}"
livekit_ip="${FLUXER_LIVEKIT_NODE_IP:-}"

dir="/opt/fluxer"
compose_file="${dir}/compose.yaml"
env_file="${dir}/fluxer.env"
state_dir="/etc/kunguru/fluxer"
admin_env="${state_dir}/admin.env"
admin_user="kunguru-admin"

# --- Docker + compose ---
if ! cmd_exists docker; then
  log "installing docker"
  apt_ensure docker.io docker-compose-v2 || apt_ensure docker.io
fi
if ! systemctl is-active --quiet docker; then
  log "starting docker daemon"
  svc_ensure docker
fi
compose=(docker compose -f "$compose_file")
if ! docker compose version >/dev/null 2>&1; then
  if cmd_exists docker-compose; then
    compose=(docker-compose -f "$compose_file")
  else
    fail "neither 'docker compose' nor 'docker-compose' is available"
  fi
fi
apt_ensure curl python3 ca-certificates openssl

# Voice/video advertises the host's public IP by default (set explicitly via
# FLUXER_LIVEKIT_NODE_IP when the machine's public address isn't discoverable).
if [[ -z "$livekit_ip" ]]; then
  livekit_ip="$(curl -fsS -m 5 https://api.ipify.org 2>/dev/null || true)"
fi
[[ -n "$livekit_ip" ]] || fail "could not determine the public IP for voice; set FLUXER_LIVEKIT_NODE_IP"

# --- render the tracked templates into /opt/fluxer ---
mkdir -p "$dir"
render() {
  local b64="$1" out="$2"
  local tmp; tmp="$(mktemp)"
  printf '%s' "$b64" | base64 -d > "$tmp"
  sed -i \
    -e "s|__FLUXER_DOMAIN__|${domain}|g" \
    -e "s|__FLUXER_VERSION__|${version}|g" \
    -e "s|__FLUXER_PORT__|${port}|g" \
    -e "s|__FLUXER_LIVEKIT_NODE_IP__|${livekit_ip}|g" \
    -e "s|__FLUXER_BACKUP_SCHEDULE__|${backup_schedule}|g" \
    -e "s|__FLUXER_BACKUP_KEEP__|${backup_keep}|g" \
    -e "s|__FLUXER_BACKUP_HOUR__|${backup_hour}|g" \
    "$tmp"
  if [[ -f "$out" ]] && cmp -s "$out" "$tmp"; then
    log "unchanged: $out"
  else
    install -m 0644 -o root -g root "$tmp" "$out"
    log "wrote: $out"
  fi
  rm -f "$tmp"
}
render "$FLUXER_COMPOSE_TEMPLATE_B64" "$compose_file"
render "$FLUXER_ENV_TEMPLATE_B64" "$env_file"

# --- bring the container up (converge; a config change recreates it) ---
"${compose[@]}" up -d
log "fluxer container started; waiting for /_health ..."
healthy=0
for i in $(seq 1 60); do
  if [[ "$(curl -fsS -m 3 "http://127.0.0.1:${port}/_health" 2>/dev/null || true)" == "OK" ]]; then
    healthy=1
    break
  fi
  sleep 3
done
(( healthy )) || fail "fluxer did not become healthy at http://127.0.0.1:${port}/_health"
"${compose[@]}" exec -T fluxer fluxerd health >/dev/null || fail "fluxerd health failed"
log "fluxer healthy"

# --- API helper: tiny python HTTP client (JSON in/out; no jq dependency) ---
# fluxer_http METHOD PATH [JSON_BODY] [AUTH_TOKEN] -> prints response body
fluxer_http() {
  local method="$1" path="$2" body="${3:-}" token="${4:-}"
  FLUXER_METHOD="$method" FLUXER_PATH="$path" FLUXER_BODY="$body" FLUXER_TOKEN="$token" \
  FLUXER_BASE="http://127.0.0.1:${port}" python3 - <<'PY'
import json, os, sys, urllib.error, urllib.request
base = os.environ["FLUXER_BASE"]
path = os.environ["FLUXER_PATH"]
method = os.environ["FLUXER_METHOD"]
body = os.environ.get("FLUXER_BODY", "")
token = os.environ.get("FLUXER_TOKEN", "")
headers = {"Accept": "application/json"}
if body:
    headers["Content-Type"] = "application/json"
if token:
    headers["Authorization"] = token
data = body.encode() if body else None
req = urllib.request.Request(base + path, data=data, method=method, headers=headers)
try:
    with urllib.request.urlopen(req, timeout=30) as resp:
        sys.stdout.write(resp.read().decode() or "")
except urllib.error.HTTPError as e:
    sys.stderr.write(e.read().decode() or "")
    sys.exit(1)
PY
}

# Is setup already finished? (/.well-known/fluxer -> app_public.setup.configured)
setup_configured() {
  fluxer_http GET /.well-known/fluxer 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print("1" if (d.get("app_public") or {}).get("setup", {}).get("configured") else "0")
except Exception:
    print("0")
'
}

if [[ "$(setup_configured)" == "1" ]]; then
  log "fluxer setup already configured (no-op)"
else
  log "running first-start setup for ${domain}"

  # 1. Setup token + account identity = username (no email -> username sign-in,
  #    locked once the first account exists).
  setup_token="$("${compose[@]}" exec -T fluxer fluxerd setup-token 2>/dev/null | tail -1 | tr -d '\r\n')"
  [[ -n "$setup_token" ]] || fail "could not read the setup token from fluxerd"
  fluxer_http PUT /v1/instance/setup/account-identity \
    "{\"mode\":\"username\",\"tag_style\":\"none\",\"setup_token\":\"${setup_token}\"}" >/dev/null \
    || fail "could not set the account identity mode"
  log "account identity mode set to username"

  # 2. Admin account via the operator socket (no captcha), then a password via
  #    its one-time reset link (/v1/auth/reset is not captcha-gated).
  mkdir -p "$state_dir"
  chmod 0700 "$state_dir"
  admin_pw=""
  if [[ -f "$admin_env" ]]; then
    admin_pw="$(sed -n 's/^FLUXER_ADMIN_PASSWORD=//p' "$admin_env" | tail -1)"
  fi
  if [[ -z "$admin_pw" ]]; then
    admin_pw="$(openssl rand -hex 16)"
    umask 077
    printf 'FLUXER_ADMIN_USERNAME=%s\nFLUXER_ADMIN_PASSWORD=%s\n' "$admin_user" "$admin_pw" > "$admin_env"
    chmod 0600 "$admin_env"
  fi

  reset_url=""
  if reset_url="$("${compose[@]}" exec -T fluxer fluxerd users create "$admin_user" --admin 2>/dev/null | tail -1 | tr -d '\r\n')"; then
    [[ -n "$reset_url" ]] || reset_url=""
  else
    reset_url=""
  fi
  if [[ -z "$reset_url" ]]; then
    # The account already exists (partial earlier run): mint a fresh reset link.
    reset_url="$("${compose[@]}" exec -T fluxer fluxerd users reset-link "$admin_user" 2>/dev/null | tail -1 | tr -d '\r\n')"
  fi
  reset_token="$(printf '%s' "$reset_url" | sed -n 's/.*#token=\([A-Za-z0-9_-]*\).*/\1/p')"
  [[ -n "$reset_token" ]] || fail "could not extract the reset token for ${admin_user} (got: ${reset_url:-<empty>})"

  session="$(fluxer_http POST /v1/auth/reset \
    "{\"token\":\"${reset_token}\",\"password\":\"${admin_pw}\"}" \
    | python3 -c 'import json,sys; print((json.load(sys.stdin) or {}).get("token",""))')"
  [[ -n "$session" ]] || fail "could not set the admin password via the reset link"
  log "admin account ${admin_user} ready (password in ${admin_env})"

  # 3. Instance config: captcha off (registration is closed, so nothing to
  #    challenge), registration closed with no admin-issued URLs, direct
  #    messages on, and setup marked configured (retires the setup token).
  fluxer_http PATCH /v1/admin/instance/config \
    '{"captcha":{"provider":"none"},"registration":{"mode":"closed","admin_registration_urls_enabled":false},"policy":{"direct_messages_disabled":false},"app_public":{"setup":{"configured":true}}}' \
    "$session" >/dev/null || fail "could not converge the instance configuration"
  log "instance config converged (captcha off, registration closed, DMs on, setup configured)"
fi

log "ensure-fluxer complete: https://${domain}/ (admin: ${admin_user}, password in ${admin_env})"
