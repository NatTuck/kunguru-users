#!/usr/bin/env bash
# webui/ensure.sh  (run as root on the user's host over `sudo bash -s`)
#
# Converges a per-tenant Hermes WebUI (pinned to our fork of
# nesquena/hermes-webui; see notes/webui-identity.md) for
# USERNAME:
#   * clone/update the WebUI into ~/.local/apps/hermes-webui
#   * a user systemd unit running server.py on WEBUI_PORT, bound to WEBUI_HOST
#   * trusted-header auth: the gateway's nginx authenticates the app session
#     and forwards the owning username as Remote-User; no WebUI password is set
#
# Idempotent / converge-only: never deletes tenant state.
#
# Env:
#   USERNAME (required)          HERMES_ACTION (ensure | stop; default ensure)
#   WEBUI_PORT (required)        WEBUI_HOST (bind address; default 127.0.0.1)
#   WEBUI_DEFAULT_MODEL          default LLM for new WebUI chats (a gateway
#                                model id); exported to the WebUI as
#                                HERMES_WEBUI_DEFAULT_MODEL
#   WEBUI_TRUSTED_PROXIES        WEBUI_LOGOUT_URL (both optional)
#   WEBUI_GROUP_PROFILE_MAP      JSON map pinning a group account's sessions to
#                                the root profile, e.g. {"ops":"default"}
#                                (exported as HERMES_WEBUI_GROUP_PROFILE_MAP)
set -euo pipefail

: "${USERNAME:?missing required env: USERNAME}"
action="${HERMES_ACTION:-ensure}"

if [[ ! "$USERNAME" =~ ^[a-z][a-z0-9-]{0,31}$ ]]; then
  echo "error: invalid linux username '$USERNAME'" >&2
  exit 1
fi
if ! id "$USERNAME" >/dev/null 2>&1; then
  echo "error: linux account '$USERNAME' does not exist (run account/ensure.sh first)" >&2
  exit 1
fi

home="$(getent passwd "$USERNAME" | cut -d: -f6)"
uid="$(id -u "$USERNAME")"
agent_dir="${home}/.hermes/hermes-agent"
repo_dir="${home}/.local/apps/hermes-webui"
# The WebUI source. Pinned to our fork/branch until the trusted-user-identity
# patch is upstream (nesquena/hermes-webui#8522); see notes/webui-identity.md.
webui_repo="${WEBUI_REPO:-https://github.com/NatTuck/hermes-webui.git}"
webui_ref="${WEBUI_REF:-kunguru/trusted-user-identity}"
unit="${home}/.config/systemd/user/hermes-webui.service"

# hermes_python: the interpreter that carries the Hermes agent's dependencies.
# Upstream moved from the legacy in-tree venv to a PM-managed generation
# recorded in <HERMES_HOME>/installs/<key>/facts.json; fall back to the old
# in-tree venv for installs that predate the change.
hermes_python() {
  local facts env py
  for facts in "${home}/.hermes/installs"/*/facts.json; do
    [[ -f "$facts" ]] || continue
    env="$(python3 -c 'import json,sys
try:
    d = json.load(open(sys.argv[1]))
    print((d.get("packages", {}).get("venv", {}) or {}).get("environment") or "")
except Exception:
    print("")' "$facts" 2>/dev/null || true)"
    if [[ -n "$env" && -x "${env}/bin/python" ]]; then
      printf '%s' "${env}/bin/python"
      return 0
    fi
  done
  py="${agent_dir}/venv/bin/python"
  if [[ -x "$py" ]]; then
    printf '%s' "$py"
    return 0
  fi
  return 1
}

# run_as_user CMD...: run as USERNAME with a clean env, the per-user systemd
# manager socket, and cwd in the user's home.
run_as_user() {
  runuser -u "$USERNAME" -- env -i \
    HOME="$home" \
    USER="$USERNAME" LOGNAME="$USERNAME" SHELL=/bin/bash \
    XDG_RUNTIME_DIR="/run/user/${uid}" \
    PATH="${home}/.local/bin:${home}/.hermes/hermes-agent/venv/bin:${home}/.hermes/node/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    bash -c "cd '${home}' && $1"
}

if [[ "$action" == "stop" ]]; then
  echo "[ok] stopping hermes webui for ${USERNAME}"
  run_as_user 'systemctl --user disable --now hermes-webui >/dev/null 2>&1 || systemctl --user stop hermes-webui >/dev/null 2>&1 || true'
  exit 0
fi

# Start an already-configured WebUI without re-converging it (group-agent
# toggle "on"). A first-time enable uses the full `ensure` instead.
if [[ "$action" == "start" ]]; then
  echo "[ok] starting hermes webui for ${USERNAME}"
  run_as_user 'systemctl --user enable --now hermes-webui' || exit 1
  exit 0
fi

repair=0
[[ "$action" == "repair" ]] && repair=1

: "${WEBUI_PORT:?missing required env: WEBUI_PORT}"
webui_host="${WEBUI_HOST:-127.0.0.1}"
webui_proxies="${WEBUI_TRUSTED_PROXIES:-127.0.0.1/32}"
logout_url="${WEBUI_LOGOUT_URL:-}"
webui_default_model="${WEBUI_DEFAULT_MODEL:-}"
group_profile_map="${WEBUI_GROUP_PROFILE_MAP:-}"

# Optional unit line, emitted only when set (an empty value could be parsed as
# invalid JSON by the WebUI).
extra_env=""
if [[ -n "$group_profile_map" ]]; then
  # systemd processes quotes/escapes in unit values, so a JSON value must have
  # its quotes and backslashes escaped to survive into the environment.
  escaped_map="${group_profile_map//\\/\\\\}"
  escaped_map="${escaped_map//\"/\\\"}"
  extra_env="Environment=HERMES_WEBUI_GROUP_PROFILE_MAP=${escaped_map}"
fi

# --- lingering user manager (webui must survive logout/reboot) ---
loginctl enable-linger "$USERNAME"
for _ in $(seq 1 20); do
  [[ -S "/run/user/${uid}/systemd/private" ]] && break
  sleep 1
done

venv_py="$(hermes_python || true)"
if [[ -z "$venv_py" || ! -x "$venv_py" ]]; then
  echo "error: could not find a Python with the Hermes agent dependencies" >&2
  echo "       (looked under ${home}/.hermes/installs and ${agent_dir}/venv; run hermes/ensure.sh first)" >&2
  exit 1
fi

# --- clone or update the WebUI checkout ---
# Always a shallow (depth 1) checkout: git_checkout_converge (lib/git-checkout.sh,
# prepended to this script by the provisioning transport) clones or fetches the
# ref tip, re-shallows a drifted full-history clone, and sweeps stale temp packs.
# Failures are fatal: a stale checkout that silently stays put is how a new
# agent got paired with an old WebUI.
repo_changed=0
# A source change triggers the host tidy + dedupe units exactly once via the
# EXIT trap below, even if this script exits early after the change.
tidy_triggered=0
trigger_tidy_once() {
  if [[ "$tidy_triggered" == "1" ]]; then
    return 0
  fi
  tidy_triggered=1
  git_checkout_trigger_tidy || true
}
trap 'if [[ "${repo_changed:-0}" == "1" ]]; then trigger_tidy_once; fi' EXIT
before_commit="$(run_as_user "git -C '${repo_dir}' rev-parse HEAD" 2>/dev/null || true)"
before_req="$(sha256sum "${repo_dir}/requirements.txt" 2>/dev/null | cut -d' ' -f1 || true)"
if [[ ! -d "${repo_dir}/.git" ]]; then
  echo "[changed] cloning hermes-webui for ${USERNAME} (${webui_ref})"
  install -d -o "$USERNAME" "${home}/.local/apps"
fi
if ! git_checkout_converge "${repo_dir}" "${webui_repo}" "${webui_ref}"; then
  echo "error: could not converge the hermes-webui checkout at ${repo_dir}" >&2
  exit 1
fi
[[ "${GIT_CHECKOUT_CHANGED:-0}" == "1" ]] && repo_changed=1
after_commit="$(run_as_user "git -C '${repo_dir}' rev-parse HEAD" 2>/dev/null || true)"
[[ "$before_commit" != "$after_commit" ]] && repo_changed=1
after_req="$(sha256sum "${repo_dir}/requirements.txt" 2>/dev/null | cut -d' ' -f1 || true)"
req_changed=0
[[ "$before_req" != "$after_req" ]] && req_changed=1
webui_commit="$(run_as_user "git -C '${repo_dir}' rev-parse --short HEAD" 2>/dev/null || true)"
[[ -n "$webui_commit" ]] && echo "[ok] hermes-webui at ${webui_commit} (${webui_ref})"
if [[ ! -f "${repo_dir}/server.py" ]]; then
  echo "error: hermes-webui server.py missing at ${repo_dir}" >&2
  exit 1
fi

# --- deps: the agent environment already carries pyyaml/cryptography; top up ---
# uv moved with the PM layout (was ~/.hermes/bin/uv, now a store tool), so try
# both before giving up.
if (( repair == 0 )) || (( req_changed )); then
  for uv in "${home}/.hermes/bin/uv" "${home}/.hermes/tools"/*/uv; do
    if [[ -x "$uv" ]]; then
      run_as_user "'${uv}' pip install --quiet --python '${venv_py}' -r '${repo_dir}/requirements.txt' >/dev/null 2>&1 || true"
      break
    fi
  done
fi

# --- user systemd unit ---
install -d "${home}/.config/systemd/user"
before_unit="$(sha256sum "$unit" 2>/dev/null | cut -d' ' -f1 || true)"
cat > "$unit" <<UNIT
[Unit]
Description=Hermes WebUI (${USERNAME})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${repo_dir}
Environment=HERMES_HOME=${home}/.hermes
Environment=HERMES_WEBUI_AGENT_DIR=${agent_dir}
Environment=HERMES_WEBUI_PYTHON=${venv_py}
Environment=HERMES_WEBUI_STATE_DIR=${home}/.hermes/webui
Environment=HERMES_WEBUI_HOST=${webui_host}
Environment=HERMES_WEBUI_PORT=${WEBUI_PORT}
Environment=HERMES_WEBUI_TRUSTED_AUTH_HEADER=Remote-User
Environment=HERMES_WEBUI_TRUSTED_PROXY_CIDRS=${webui_proxies}
Environment=HERMES_WEBUI_TRUSTED_AUTH_LOGOUT_URL=${logout_url}
Environment=HERMES_WEBUI_DEFAULT_MODEL=${webui_default_model}
${extra_env}
ExecStart=${venv_py} ${repo_dir}/server.py
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
UNIT
chown "$USERNAME" "$unit"
after_unit="$(sha256sum "$unit" 2>/dev/null | cut -d' ' -f1 || true)"
unit_changed=0
[[ "$before_unit" != "$after_unit" ]] && unit_changed=1
run_as_user 'systemctl --user daemon-reload'
if (( repair )); then
  # Never start an off WebUI; restart a running one only when something changed.
  if (( repo_changed || req_changed || unit_changed )); then
    if run_as_user 'systemctl --user is-active hermes-webui' >/dev/null 2>&1; then
      run_as_user 'systemctl --user restart hermes-webui' >/dev/null
    fi
  fi
else
  if run_as_user 'systemctl --user is-active hermes-webui' >/dev/null 2>&1; then
    run_as_user 'systemctl --user restart hermes-webui' >/dev/null
  else
    run_as_user 'systemctl --user enable --now hermes-webui' >/dev/null
  fi
fi

sleep 3
if run_as_user 'systemctl --user is-active hermes-webui' >/dev/null 2>&1; then
  echo "[ok] hermes webui active for ${USERNAME} on ${webui_host}:${WEBUI_PORT}"
else
  echo "warning: hermes webui for ${USERNAME} not active; check 'journalctl --user -u hermes-webui'" >&2
fi

# The source tree changed: the EXIT trap installed above triggers the host
# tidy + dedupe units exactly once, after the WebUI has been restarted, so the
# tidy job inspects the tenant's tree in its final state. Best-effort.

echo "[ok] ensure-webui complete for ${USERNAME}"
