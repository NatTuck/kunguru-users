# ensure-fluxer.sh  (run as root on the gateway host, via BOOTSTRAP_SSH_USER)
#
# Converges a full Fluxer instance (self-hosted, AGPL) on this host:
#   * /opt/fluxer/{compose.yaml,fluxer.env} rendered from the tracked,
#     secret-free templates in fluxer/<instance>/ (like olla/<instance>/)
#   * the container is up and healthy (/_health on 127.0.0.1:FLUXER_PORT)
#   * first-start setup, once (idempotent and resumable step by step):
#       - setup token -> account identity = username (no email; locked after
#         the first account)
#       - the first admin account (operator socket, no captcha) + a password
#         set via a one-time reset link (/api/v1/auth/reset is not captcha-gated)
#       - instance config: captcha off, registration closed (no admin
#         registration URLs), direct messages on, setup marked configured
#   * the admin account is the app's default admin user `kunguru` (user id 1 in
#     kunguru-users). Its bootstrap-only password is stored host-side in
#     /etc/kunguru/fluxer/admin.env (0600) and never printed. The app later
#     adopts this Fluxer account for the kunguru user and pushes the shared
#     kunguru password into it, so admin.env goes stale by design.
#   * a full-capability ("*") admin API key for the app is minted once from
#     the admin session and stored in /etc/kunguru/fluxer/api-key.env (0600):
#     the app reads FLUXER_API_KEY from its own env (~/.config/kunguru-users.env).
#
# Fluxer runs in PROXY mode behind the gateway nginx (which owns 80/443 and
# terminates TLS); Fluxer serves plain HTTP on 127.0.0.1:FLUXER_PORT. Voice and
# video (bundled LiveKit) stay ON and use the public 7881/tcp + 7882/udp ports.
#
# The HTTP API sits behind the edge at /api/v1/... (the edge strips /api and
# the API mounts its routes at /v1). Discovery is at /.well-known/fluxer.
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
api_key_env="${state_dir}/api-key.env"
# The app's default admin account (ADMIN_USERNAME in server/db.ts) is also the
# Fluxer instance's admin account: one Fluxer account per individual kunguru
# user, no platform-only extra account. Older revisions of this script created
# the admin as `kunguru_admin`; the converge pass renames it (Fluxer usernames
# cannot contain hyphens), keyed off whatever name admin.env recorded.
admin_user="kunguru"
# API prefix as seen through the edge (nginx -> 127.0.0.1:FLUXER_PORT -> edge).
api="/api/v1"
api_base_url="http://127.0.0.1:${port}${api}"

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
# Run a command inside the fluxer container. stdin MUST be /dev/null: this
# script is piped into `sudo bash -s` by bootstrap.sh, so the script text is
# on stdin; an exec that inherits stdin would swallow the rest of the script
# (bash then reads EOF and exits 0 partway through).
compose_exec() {
  "${compose[@]}" exec -T fluxer "$@" </dev/null
}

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
"${compose[@]}" up -d </dev/null
log "fluxer container started; waiting for /_health ..."
healthy=0
for i in $(seq 1 120); do
  if [[ "$(curl -fsS -m 3 "http://127.0.0.1:${port}/_health" 2>/dev/null || true)" == "OK" ]]; then
    healthy=1
    break
  fi
  sleep 3
done
(( healthy )) || fail "fluxer did not become healthy at http://127.0.0.1:${port}/_health"
compose_exec fluxerd health >/dev/null || fail "fluxerd health failed"
log "fluxer healthy"

# --- API helper: tiny python HTTP client (JSON in/out; no jq dependency) ---
# fluxer_http METHOD PATH [JSON_BODY] [AUTH_TOKEN] -> prints response body
# A bare session token is sent as `Authorization: <token>` (the API parses a
# header without a scheme as a session token).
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
except (urllib.error.URLError, OSError) as e:
    sys.stderr.write("request to %s failed: %s\n" % (path, e))
    sys.exit(1)
PY
}

# json_field EXPR: read JSON on stdin and print EXPR evaluated against `d`
# (e.g. "d.get('token','')" or "d['users'][0]['id']"); prints "" on any error.
json_field() {
  python3 -c '
import json, sys
expr = sys.argv[1]
try:
    d = json.load(sys.stdin)
    v = eval(expr, {"d": d, "next": next, "len": len})
    print("" if v is None else v)
except Exception:
    print("")
' "$1"
}

# login_as USER PASSWORD: print the session token (empty on failure).
# /auth/login is captcha-gated, but the instance has captcha off; if it is ever
# turned back on the call fails and the caller falls back to a reset link.
# The body is built with json.dumps so a hand-edited admin.env containing
# quotes or backslashes cannot break the request.
login_as() {
  local body
  body="$(FLUXER_LOGIN="$1" FLUXER_PW="$2" python3 -c 'import json, os; print(json.dumps({"login": os.environ["FLUXER_LOGIN"], "password": os.environ["FLUXER_PW"]}))')"
  fluxer_http POST "${api}/auth/login" "$body" 2>/dev/null | json_field "d.get('token','')"
}

# resolve_user_id USERNAME: print the Fluxer user id (empty when absent).
resolve_user_id() {
  # $1 username, $2 auth token (body is empty: GET)
  fluxer_http GET "${api}/admin/users?resolve=$1" "" "$2" 2>/dev/null \
    | json_field "(next((u['id'] for u in (d.get('users') or []) if u.get('username') == '$1'), ''))"
}

# account_exists USERNAME: 0 when the account exists, else 1. Probes over the
# operator socket with `fluxerd users reset-link`, which only succeeds for an
# existing account; the minted link is discarded and no password is changed.
account_exists() {
  local url
  url="$(compose_exec fluxerd users reset-link "$1" 2>/dev/null | tail -1 | tr -d '\r\n' || true)"
  [[ "$url" == *"token="* ]]
}

# write_admin_env NAME: record NAME as the admin account in admin.env (0600)
# and in the shell state, so the recorded name can never drift from the real
# account again.
write_admin_env() {
  ( umask 077; printf 'FLUXER_ADMIN_USERNAME=%s\nFLUXER_ADMIN_PASSWORD=%s\n' "$1" "$admin_login_pw" > "$admin_env" )
  chmod 0600 "$admin_env"
  admin_env_user="$1"
  admin_login_user="$1"
}

# full_admins: print "<username> <id>" for every account holding the `*` admin
# ACL (one per line). Needs an admin session.
full_admins() {
  fluxer_http GET "${api}/admin/users?acl=*&limit=200" "" "$1" 2>/dev/null \
    | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for u in d.get("users") or []:
    print(u.get("username"), u.get("id"))
'
}

# Probe the discovery document (/.well-known/fluxer, proxied to the API by the
# edge) and print shell assignments describing the setup state:
#   configured       1 once the admin finished setup (the wizard is retired)
#   locked           1 once the sign-in identity can no longer change
#   identity         "username" | "email" (the mode in effect)
#   tag              "none" | "random"
#   token_required   1 while the setup token is still needed to choose identity
discovery_state() {
  fluxer_http GET /.well-known/fluxer 2>/dev/null | python3 -c '
import json, re, sys
try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
setup = (d.get("app_public") or {}).get("setup") or {}
feat = d.get("features") or {}
def word(v):
    v = v if isinstance(v, str) else ""
    return v if re.fullmatch(r"[a-z_]+", v) else ""
print("configured=%d" % (1 if setup.get("configured") else 0))
print("locked=%d" % (1 if setup.get("account_identity_locked") else 0))
print("token_required=%d" % (1 if setup.get("setup_token_required") else 0))
print("identity=%s" % word(feat.get("account_identity")))
print("tag=%s" % word(feat.get("tag_style")))
'
}

# Re-read the setup state into the local variables.
refresh_discovery() {
  local state
  state="$(discovery_state || true)"
  configured=0; locked=0; token_required=0; identity=""; tag=""
  eval "$state"
}

refresh_discovery

# --- admin account state (shared by first-start and the converge pass) ---
mkdir -p "$state_dir"
chmod 0700 "$state_dir"
admin_env_user=""
admin_pw=""
if [[ -f "$admin_env" ]]; then
  admin_env_user="$(sed -n 's/^FLUXER_ADMIN_USERNAME=//p' "$admin_env" | tail -1)"
  admin_pw="$(sed -n 's/^FLUXER_ADMIN_PASSWORD=//p' "$admin_env" | tail -1)"
fi
if [[ -z "$admin_pw" ]]; then
  admin_pw="$(openssl rand -hex 16)"
  ( umask 077; printf 'FLUXER_ADMIN_USERNAME=%s\nFLUXER_ADMIN_PASSWORD=%s\n' "$admin_user" "$admin_pw" > "$admin_env" )
  chmod 0600 "$admin_env"
fi

# The password we hold belongs to whichever account admin.env names (the old
# `kunguru_admin` on an instance bootstrapped before the rename).
admin_login_user="${admin_env_user:-$admin_user}"
admin_login_pw="$admin_pw"

session=""
if (( configured )); then
  log "fluxer setup already configured (converge pass only)"
else
  log "running first-start setup for ${domain}"

  # 1. Account identity = username, no tags (no email on this deployment).
  #    Locked once any account exists, so this must happen before the admin
  #    account is created. On a resumed run the identity may already be set
  #    (and locked): verify it is username rather than failing.
  if (( locked )); then
    if [[ "$identity" == "username" ]]; then
      log "account identity already 'username' (locked); skipping"
    else
      fail "account identity is locked to '${identity:-email}' and cannot be switched to username; reset the fluxer-data volume to start over"
    fi
  else
    setup_token="$(compose_exec fluxerd setup-token 2>/dev/null | tail -1 | tr -d '\r\n' || true)"
    if [[ -n "$setup_token" ]]; then
      fluxer_http PUT "${api}/instance/setup/account-identity" \
        "{\"mode\":\"username\",\"tag_style\":\"none\",\"setup_token\":\"${setup_token}\"}" >/dev/null \
        || fail "could not set the account identity mode"
      log "account identity mode set to username"
    else
      # No setup token: either the identity was already chosen or the admin
      # bootstrap already happened. Confirm the mode below before creating an
      # account (creating the first account locks the identity).
      log "no setup token available; checking the account identity in effect"
    fi
    refresh_discovery
    [[ "$identity" == "username" ]] \
      || fail "account identity is '${identity:-unknown}' (expected username); refusing to create the first account"
  fi

  # 2. Admin account via the operator socket (no captcha), then a password via
  #    its one-time reset link (/api/v1/auth/reset is not captcha-gated). The
  #    reset link is a query parameter: <base>/reset/?token=<token>.
  reset_url="$(compose_exec fluxerd users create "$admin_login_user" --admin 2>/dev/null | tail -1 | tr -d '\r\n' || true)"
  if [[ -z "$reset_url" ]]; then
    # The account already exists (partial earlier run): mint a fresh reset link.
    reset_url="$(compose_exec fluxerd users reset-link "$admin_login_user" 2>/dev/null | tail -1 | tr -d '\r\n' || true)"
  fi
  reset_token="$(printf '%s' "$reset_url" | sed -n 's/.*[?&#]token=\([^&#]*\).*/\1/p')"
  if [[ -z "$reset_token" ]]; then
    # Never echo the link itself: it carries a one-time reset token.
    shown="$(printf '%s' "${reset_url:-<empty>}" | sed 's/token=[^&#]*/token=<redacted>/')"
    fail "could not extract the reset token for ${admin_login_user} (got: ${shown})"
  fi
  session="$(fluxer_http POST "${api}/auth/reset" \
    "{\"token\":\"${reset_token}\",\"password\":\"${admin_login_pw}\"}" \
    | json_field "d.get('token','')" || true)"
  [[ -n "$session" ]] || fail "could not set the admin password via the reset link"
  log "admin account ${admin_login_user} ready (password in ${admin_env})"

  # 3. Instance config: captcha off (registration is closed, so nothing to
  #    challenge), registration closed with no admin-issued URLs, direct
  #    messages on, and setup marked configured (retires the setup token).
  fluxer_http PATCH "${api}/admin/instance/config" \
    '{"captcha":{"provider":"none"},"registration":{"mode":"closed","admin_registration_urls_enabled":false},"policy":{"direct_messages_disabled":false},"app_public":{"setup":{"configured":true}}}' \
    "$session" >/dev/null || fail "could not converge the instance configuration"
  log "instance config converged (captcha off, registration closed, DMs on, setup configured)"
fi

# ---------------------------------------------------------------------------
# Converge (idempotent; runs on every pass): the admin account is the kunguru
# user, and the app holds a full-capability admin API key.
#
# The bootstrap does NOT own the admin password after first start: the app
# adopts the `kunguru` Fluxer account and pushes the shared kunguru password
# into it, so admin.env's password goes stale by design. A re-run therefore
# never resets that password — a failed sign-in with the stored value is
# expected and only matters when the API key has to be minted.
#
# It also never creates an admin account while any admin-ish account exists:
# before creating it probes BOTH the recorded name and `kunguru`, so a stale
# admin.env name cannot silently produce a second admin account.
# ---------------------------------------------------------------------------
if [[ -z "$session" ]]; then
  session="$(login_as "$admin_login_user" "$admin_login_pw" || true)"
fi
if [[ -z "$session" && "$admin_login_user" != "$admin_user" ]]; then
  # The recorded name may be stale (a hyphenated name the first run wrote, or
  # an account that was renamed): try the canonical admin name with the same
  # stored password before giving up on a session.
  session="$(login_as "$admin_user" "$admin_login_pw" || true)"
  if [[ -n "$session" ]]; then
    log "signed in as ${admin_user} (admin.env recorded ${admin_login_user})"
  fi
fi
if [[ -z "$session" ]]; then
  # No password login: either the account does not exist (fresh volume with a
  # stale admin.env) or it exists and the app changed its password. Only the
  # API key needs a session, so skip everything else when it is already there.
  if [[ -f "$api_key_env" ]] && grep -q '^FLUXER_API_KEY=.' "$api_key_env" 2>/dev/null; then
    log "could not sign in as ${admin_login_user} with the stored bootstrap password (expected once the app manages it); ${api_key_env} is present, nothing to do"
    log "ensure-fluxer complete: https://${domain}/ (admin: ${admin_user}, app key in ${api_key_env})"
    exit 0
  fi
  # The app key has to be minted, which needs an admin session. Only create an
  # admin when NEITHER the recorded name NOR `kunguru` exists: if any admin-ish
  # account is there it has a password the app may own, and creating a second
  # one would leave two admins (the bug this guard exists for).
  if account_exists "$admin_login_user"; then
    fail "cannot sign in as ${admin_login_user} and the account exists (the app manages this account's password, so the bootstrap will not reset it); set the password via the operator socket (docker compose exec fluxer fluxerd users reset-link ${admin_login_user}) or restore ${api_key_env} from the app env, then re-run"
  fi
  if account_exists "$admin_user"; then
    fail "cannot sign in as ${admin_login_user} and an account named ${admin_user} already exists; refusing to create a second admin account — reconcile the admin account by hand, then re-run"
  fi
  reset_url="$(compose_exec fluxerd users create "$admin_user" --admin 2>/dev/null | tail -1 | tr -d '\r\n' || true)"
  if [[ -z "$reset_url" || "$reset_url" != *"token="* ]]; then
    fail "the admin account ${admin_user} is missing and could not be created (fluxerd users create failed); fix the operator socket and re-run"
  fi
  reset_token="$(printf '%s' "$reset_url" | sed -n 's/.*[?&#]token=\([^&#]*\).*/\1/p')"
  session="$(fluxer_http POST "${api}/auth/reset" \
    "{\"token\":\"${reset_token}\",\"password\":\"${admin_login_pw}\"}" \
    | json_field "d.get('token','')" || true)"
  [[ -n "$session" ]] || fail "could not set the admin password via the reset link"
  write_admin_env "$admin_user"
  log "created the missing admin account ${admin_user} (password in ${admin_env})"
fi

# A Fluxer instance should have exactly one full-capability admin account (the
# app's `kunguru` user). More than one is the duplicate-admin bug: stop and let
# a human delete one rather than guessing which to keep. Checked BEFORE any
# rename so admin.env is never rewritten while the state is ambiguous.
admins="$(full_admins "$session" || true)"
if [[ -n "$admins" ]]; then
  admin_count="$(printf '%s\n' "$admins" | grep -c . || true)"
  if (( admin_count > 1 )); then
    fail "multiple full-capability admin accounts exist in Fluxer: $(printf '%s' "$admins" | tr '\n' ';' | sed 's/;$//'); delete the extra account(s) so only '${admin_user}' remains and re-run"
  fi
fi

# The recorded admin name and `kunguru` must be the same account. Rename the
# recorded account only when `kunguru` does not already exist; if both exist,
# stop — deleting one is a human decision.
if [[ "$admin_login_user" != "$admin_user" ]]; then
  legacy_id="$(resolve_user_id "$admin_login_user" "$session")"
  target_id="$(resolve_user_id "$admin_user" "$session")"
  if [[ -n "$legacy_id" && -z "$target_id" ]]; then
    fluxer_http PATCH "${api}/admin/users/${legacy_id}/username" \
      "{\"username\":\"${admin_user}\"}" "$session" >/dev/null \
      || fail "could not rename the legacy admin account ${admin_login_user} to ${admin_user}"
    write_admin_env "$admin_user"
    log "renamed legacy admin ${admin_login_user} -> ${admin_user}"
  elif [[ -n "$legacy_id" && -n "$target_id" ]]; then
    fail "two admin accounts exist: '${admin_login_user}' (id ${legacy_id}) and '${admin_user}' (id ${target_id}); delete one and re-run"
  elif [[ -z "$legacy_id" && -n "$target_id" ]]; then
    # The recorded name does not exist but `kunguru` does: record the real name.
    recorded_name="$admin_login_user"
    write_admin_env "$admin_user"
    log "admin account is ${admin_user} (id ${target_id}); admin.env recorded ${recorded_name}, updated to ${admin_user}"
  else
    fail "admin.env names '${admin_login_user}' but neither '${admin_login_user}' nor '${admin_user}' exists in Fluxer; cannot reconcile the admin account"
  fi
fi

# Keep admin.env's recorded name in step with the account actually in use.
if [[ "$admin_env_user" != "$admin_user" ]]; then
  write_admin_env "$admin_user"
fi

# The full-capability admin API key the app uses (minted once; the secret is
# shown only at creation, so it lives in api-key.env).
if [[ -f "$api_key_env" ]] && grep -q '^FLUXER_API_KEY=.' "$api_key_env" 2>/dev/null; then
  log "fluxer admin API key already present (${api_key_env})"
else
  key_json="$(fluxer_http POST "${api}/admin/api-keys" \
    '{"name":"kunguru-users","acls":["*"]}' "$session")" \
    || fail "could not mint the admin API key for the app"
  api_key="$(printf '%s' "$key_json" | json_field "d.get('key','')")"
  [[ -n "$api_key" ]] || fail "the admin API key response had no key: ${key_json}"
  ( umask 077; printf 'FLUXER_API_KEY=%s\nFLUXER_API_URL=%s\n' "$api_key" "$api_base_url" > "$api_key_env" )
  chmod 0600 "$api_key_env"
  log "minted the app's full-capability admin API key (${api_key_env})"
fi

log "ensure-fluxer complete: https://${domain}/ (admin: ${admin_user}, password in ${admin_env}, app key in ${api_key_env})"
