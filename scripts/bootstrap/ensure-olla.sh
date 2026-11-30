# ensure-olla.sh  (run as root on the gateway host, via BOOTSTRAP_SSH_USER)
#
# Converges the Olla LLM gateway (github.com/NatTuck/olla) on the public hub:
#   * the binary (pinned release) + its endpoint profiles under /etc/olla
#   * a system user `olla` and the directories it owns
#   * host-owned secrets: session secret, dashboard password hash, the
#     edge -> upstream bearer token, and the app's own API key
#   * the keys file (operator entry for the app; tenant entries are converged
#     by the app itself through scripts/llm/ensure-keys.sh)
#   * the tracked config (config.yaml.tmpl rendered with the dashboard hash)
#   * olla.service enabled and answering on 127.0.0.1:OLLA_PORT
#
# Idempotent: existing secrets/config/keys are adopted, never clobbered.
#
# Env:
#   OLLA_REPO           default NatTuck/olla
#   OLLA_VERSION        release tag to install (e.g. v0.1.0-kunguru.4)
#   OLLA_ASSET_URL      explicit release archive (skips the API lookup)
#   OLLA_LOCAL_BINARY   install this binary instead of downloading one
#   OLLA_PORT (40114)   OLLA_BIND (127.0.0.1)
#   OLLA_DOMAIN         public name, for the one-time banner
#   OLLA_PROFILES_DIR   default /etc/olla/profiles
#   OLLA_UPSTREAM_URL / OLLA_UPSTREAM_NAME / OLLA_UPSTREAM_TOKEN
#   OLLA_APP_KEY        optional; generated and printed when empty
#   OLLA_DASHBOARD_PASSWORD  optional; generated and printed when empty
#   OLLA_CONFIG_TEMPLATE_B64  tracked config template (required on a fresh host)
#
# The keys file holds hashes only; the plaintext app key is written to
# /etc/olla/app-key (0600) and must be copied to the app's env as OLLA_APP_KEY.

set -euo pipefail

repo="${OLLA_REPO:-NatTuck/olla}"
version="${OLLA_VERSION:-}"
port="${OLLA_PORT:-40114}"
bind="${OLLA_BIND:-127.0.0.1}"
domain="${OLLA_DOMAIN:-}"
profiles_dir="${OLLA_PROFILES_DIR:-/etc/olla/profiles}"
dir="/etc/olla"
usage_dir="/var/lib/olla"
conf="${dir}/config.yaml"
keys_file="${dir}/keys.yaml"
app_key_file="${dir}/app-key"
hash_file="${dir}/dashboard-hash"
session_secret="${dir}/session-secret"
upstream_token="${dir}/raven-token"
unit="/etc/systemd/system/olla.service"
binary="/usr/local/bin/olla"

umask 077

# --- prerequisites -----------------------------------------------------------
apt_ensure ca-certificates curl tar python3 openssl

if ! id olla >/dev/null 2>&1; then
  log "creating system user olla"
  useradd --system --user-group --home "${usage_dir}" --shell /usr/sbin/nologin olla
fi

install -d -m 0750 -o root -g olla "${dir}"
install -d -m 0755 -o root -g root "${profiles_dir}"
install -d -m 0700 -o olla -g olla "${usage_dir}"

# --- binary + profiles -------------------------------------------------------
install_release() {
  local url="$1" tmp
  tmp="$(mktemp -d)"
  log "downloading ${url}"
  curl -fsSL "$url" -o "${tmp}/olla.tar.gz" || fail "could not download ${url}"
  tar -xzf "${tmp}/olla.tar.gz" -C "${tmp}" || fail "could not extract ${url}"
  [[ -f "${tmp}/olla" ]] || fail "archive has no olla binary"
  install -m 0755 -o root -g root "${tmp}/olla" "${binary}"
  if [[ -d "${tmp}/config/profiles" ]]; then
    cp -a "${tmp}/config/profiles/." "${profiles_dir}/"
    chown -R root:root "${profiles_dir}"
    log "installed endpoint profiles into ${profiles_dir}"
  fi
  rm -rf "${tmp}"
}

have_binary=0
if [[ -x "${binary}" ]]; then
  if [[ -z "${version}" ]]; then
    have_binary=1
    log "${binary} present (no OLLA_VERSION pinned; keeping it)"
  elif "${binary}" --version 2>/dev/null | grep -q "${version#v}"; then
    have_binary=1
    log "olla ${version} already installed"
  fi
fi

if [[ -n "${OLLA_LOCAL_BINARY:-}" ]]; then
  [[ -f "${OLLA_LOCAL_BINARY}" ]] || fail "OLLA_LOCAL_BINARY not found: ${OLLA_LOCAL_BINARY}"
  install -m 0755 -o root -g root "${OLLA_LOCAL_BINARY}" "${binary}"
  log "installed ${binary} from ${OLLA_LOCAL_BINARY}"
elif (( have_binary )); then
  :
elif [[ -n "${OLLA_ASSET_URL:-}" ]]; then
  install_release "${OLLA_ASSET_URL}"
else
  [[ -n "${version}" ]] || fail "set OLLA_VERSION (a release tag) or OLLA_ASSET_URL/OLLA_LOCAL_BINARY"
  asset_url="$(curl -fsSL "https://api.github.com/repos/${repo}/releases/tags/${version}" 2>/dev/null \
    | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for a in data.get("assets", []):
    name = a.get("name", "")
    if "linux" in name and "amd64" in name and name.endswith((".tar.gz", ".tgz")):
        print(a["browser_download_url"])
        break
')" || true
  [[ -n "${asset_url}" ]] || fail "no linux/amd64 release asset for ${repo}@${version} (set OLLA_ASSET_URL)"
  install_release "${asset_url}"
fi

"${binary}" --version >/dev/null 2>&1 || fail "${binary} does not run"

# --- host-owned secrets ------------------------------------------------------
if [[ ! -f "${session_secret}" ]]; then
  openssl rand -hex 32 > "${session_secret}"
  chown olla:olla "${session_secret}"
  chmod 0600 "${session_secret}"
  log "generated ${session_secret}"
fi

if [[ -n "${OLLA_UPSTREAM_TOKEN:-}" ]]; then
  printf '%s\n' "${OLLA_UPSTREAM_TOKEN}" > "${upstream_token}"
  chown olla:olla "${upstream_token}"
  chmod 0600 "${upstream_token}"
  log "wrote ${upstream_token}"
elif [[ ! -f "${upstream_token}" ]]; then
  warn "no upstream token at ${upstream_token}; the gateway cannot reach ${OLLA_UPSTREAM_URL:-its upstream}"
fi

# Dashboard password hash (generated once; the password is printed once).
if [[ ! -f "${hash_file}" ]]; then
  dash_pass="${OLLA_DASHBOARD_PASSWORD:-}"
  if [[ -z "${dash_pass}" ]]; then
    dash_pass="$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 24)"
  fi
  printf '%s' "${dash_pass}" | "${binary}" --hash-password | sed -n 's/^password_hash=//p' > "${hash_file}"
  chown root:root "${hash_file}"
  chmod 0600 "${hash_file}"
  log "generated ${hash_file}"
  printf '\n===== Olla dashboard login (generated once -- save it) =====\n'
  printf 'url:      https://%s/internal/ui/\n' "${domain:-<OLLA_DOMAIN unset; add DNS + nginx vhost>}"
  printf 'password: %s\n' "${dash_pass}"
  printf '===========================================================\n'
else
  log "${hash_file} present (adopting existing dashboard password)"
fi

# The app's own gateway key (operator entry; never written by the app).
if [[ -n "${OLLA_APP_KEY:-}" ]]; then
  app_token="${OLLA_APP_KEY}"
elif [[ -f "${app_key_file}" ]]; then
  app_token="$(cat "${app_key_file}")"
else
  out="$("${binary}" --generate-key --key-name kunguru-app)"
  app_token="$(printf '%s\n' "${out}" | sed -n 's/^token=//p')"
  [[ -n "${app_token}" ]] || fail "could not generate the app key"
  printf '%s\n' "${app_token}" > "${app_key_file}"
  chown root:root "${app_key_file}"
  chmod 0600 "${app_key_file}"
  log "generated ${app_key_file}"
  printf '\n===== App gateway key (generated once -- copy to OLLA_APP_KEY) =====\n'
  printf 'OLLA_APP_KEY=%s\n' "${app_token}"
  printf '===================================================================\n'
fi
app_hash="$(printf '%s' "${app_token}" | "${binary}" --hash-key | sed -n 's/^key_sha256=//p')"
[[ -n "${app_hash}" ]] || fail "could not hash the app key"

# Keys file: seed the operator entry only when the file does not exist yet.
if [[ ! -f "${keys_file}" ]]; then
  cat > "${keys_file}" <<EOF
users:
  - name: "kunguru-app"
    key_sha256: ${app_hash}
    allowed_models: ["*"]
    allowed_providers: ["*"]
    max_concurrent: 16
    requests_per_minute: 600
    note: "operator"
EOF
  chown olla:olla "${keys_file}"
  chmod 0600 "${keys_file}"
  log "seeded ${keys_file} with the kunguru-app entry"
else
  log "${keys_file} present (adopting existing keys)"
fi

# --- tracked config ----------------------------------------------------------
if [[ -n "${OLLA_CONFIG_TEMPLATE_B64:-}" ]]; then
  dash_hash="$(cat "${hash_file}")"
  tmp="$(mktemp)"
  OLLA_CONFIG_TEMPLATE_B64="${OLLA_CONFIG_TEMPLATE_B64}" DASH_HASH="${dash_hash}" python3 - "$tmp" <<'PY'
import base64, os, sys
out = sys.argv[1]
tpl = base64.b64decode(os.environ["OLLA_CONFIG_TEMPLATE_B64"]).decode()
open(out, "w").write(tpl.replace("@OLLA_DASHBOARD_PASSWORD_HASH@", os.environ["DASH_HASH"]))
PY
  if [[ -f "${conf}" ]] && cmp -s "${conf}" "${tmp}"; then
    log "${conf} unchanged"
  else
    if ! OLLA_PROFILES_DIR="${profiles_dir}" "${binary}" --validate-config -c "${tmp}" >/dev/null; then
      rm -f "${tmp}"
      fail "olla rejected the rendered config (see olla --validate-config)"
    fi
    install -m 0640 -o root -g olla "${tmp}" "${conf}"
    log "wrote ${conf}"
  fi
  rm -f "${tmp}"
elif [[ ! -f "${conf}" ]]; then
  fail "no ${conf} and no OLLA_CONFIG_TEMPLATE_B64 (pass the tracked template)"
fi

# --- systemd unit ------------------------------------------------------------
tmp="$(mktemp)"
cat > "${tmp}" <<EOF
[Unit]
Description=Olla LLM gateway
Documentation=https://github.com/${repo}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=olla
Group=olla
WorkingDirectory=${usage_dir}
# The bootstrap logger (before the config file is read) defaults to a file
# handler at ./logs; keep it on stdout, which systemd already captures.
Environment=OLLA_FILE_OUTPUT=false
Environment=OLLA_PROFILES_DIR=${profiles_dir}
ExecStart=${binary} -c ${conf}
Restart=on-failure
RestartSec=3
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=${usage_dir}

[Install]
WantedBy=multi-user.target
EOF
if [[ -f "${unit}" ]] && cmp -s "${unit}" "${tmp}"; then
  log "${unit} unchanged"
else
  install -m 0644 -o root -g root "${tmp}" "${unit}"
  log "wrote ${unit}"
fi
rm -f "${tmp}"

systemctl daemon-reload
systemctl enable olla >/dev/null 2>&1 || true
systemctl restart olla

# --- verify ------------------------------------------------------------------
up=0
for _ in $(seq 1 30); do
  code="$(curl -sS -m 2 -o /dev/null -w '%{http_code}' "http://${bind}:${port}/olla/health" 2>/dev/null || true)"
  if [[ -n "${code}" && "${code}" != "000" ]]; then
    up=1
    break
  fi
  sleep 1
done
if (( up )); then
  log "olla answering on http://${bind}:${port} (auth enforced; ${code} without a key)"
else
  warn "olla is not answering on ${bind}:${port} yet (journalctl -u olla)"
fi

log "ensure-olla complete (public: https://${domain:-<OLLA_DOMAIN unset>})"
