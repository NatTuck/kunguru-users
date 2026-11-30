#!/usr/bin/env bash
# apply-config.sh
#
# Converges a gateway host's Olla config to the tracked desired state at
# olla/<instance>/config.yaml.tmpl.
#
# The template is secret-free: the dashboard password hash is substituted on
# the host from /etc/olla/dashboard-hash (seeded from the running config on the
# first apply, so adopting an existing gateway changes nothing). Every other
# secret is referenced by path.
#
# Usage:
#   scripts/olla/apply-config.sh --ssh kunguru@drongo [--instance kunguru.net] [--check]
#
# --check renders and validates the candidate and reports drift, changing
# nothing (no restart). Apply validates with `olla --validate-config` before
# replacing the live file, and leaves the previous file in place on failure.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

INSTANCE="${OLLA_INSTANCE:-kunguru.net}"
SSH_TARGET="${OLLA_SSH:-}"
CONF_PATH="${OLLA_CONFIG_PATH:-/etc/olla/config.yaml}"
MODE="--apply"

while (($#)); do
  case "$1" in
    --instance) INSTANCE="${2:?--instance requires a name}"; shift 2 ;;
    --ssh) SSH_TARGET="${2:?--ssh requires user@host}"; shift 2 ;;
    --config) CONF_PATH="${2:?--config requires a path}"; shift 2 ;;
    --check) MODE="--check"; shift ;;
    --apply) MODE="--apply"; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "usage: apply-config.sh --ssh user@host [--instance NAME] [--check|--apply]" >&2; exit 1 ;;
  esac
done

TEMPLATE="$DIR/olla/$INSTANCE/config.yaml.tmpl"
[[ -f "$TEMPLATE" ]] || { echo "missing template: $TEMPLATE" >&2; exit 1; }
[[ -n "$SSH_TARGET" ]] || { echo "missing --ssh user@host (or set OLLA_SSH)" >&2; exit 1; }

TPL_B64="$(base64 < "$TEMPLATE" | tr -d '\n')"

{
  printf 'export TPL_B64=%q\n' "$TPL_B64"
  printf 'export MODE=%q\n' "$MODE"
  printf 'export CONF_PATH=%q\n' "$CONF_PATH"
  cat <<'RSH'
set -euo pipefail
export OLLA_PROFILES_DIR="${OLLA_PROFILES_DIR:-/etc/olla/profiles}"
python3 - "$CONF_PATH" "$TPL_B64" "$MODE" <<'PY'
import base64, grp, os, re, subprocess, sys, tempfile, time

conf_path, tpl_b64, mode = sys.argv[1:4]
template = base64.b64decode(tpl_b64).decode()
hash_path = "/etc/olla/dashboard-hash"

def read(path):
    try:
        with open(path) as f:
            return f.read()
    except FileNotFoundError:
        return ""

# Resolve the dashboard hash: the host-owned file first, else the value already
# in the running config (first converge on an existing gateway).
dash_hash = read(hash_path).strip()
if not dash_hash:
    m = re.search(r"^\s+password_hash:\s*[\"']?([^\"'\s]+)[\"']?\s*$", read(conf_path), re.M)
    if not m:
        sys.exit(
            "no dashboard password hash: create /etc/olla/dashboard-hash "
            "(echo <password> | olla --hash-password) or run ensure-olla.sh"
        )
    dash_hash = m.group(1)
    if mode == "--apply":
        with open(hash_path, "w") as f:
            f.write(dash_hash + "\n")
        os.chmod(hash_path, 0o600)

rendered = template.replace("@OLLA_DASHBOARD_PASSWORD_HASH@", dash_hash)
existing = read(conf_path)

def validate(path):
    proc = subprocess.run(
        ["/usr/local/bin/olla", "--validate-config", "-c", path],
        capture_output=True, text=True,
    )
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout + proc.stderr)
        return False
    return True

if rendered == existing:
    print(f"[ok]     {conf_path}: already converged")
    sys.exit(0)

if mode == "--check":
    fd, tmp = tempfile.mkstemp(prefix=".config.check.", dir=os.path.dirname(conf_path) or ".")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(rendered)
        os.chmod(tmp, 0o640)
        if not validate(tmp):
            sys.exit(f"tracked config for this instance is invalid; {conf_path} unchanged")
    finally:
        os.unlink(tmp)
    print(f"[drift]  {conf_path}: differs from the tracked template (candidate validates)")
    sys.exit(1)

directory = os.path.dirname(conf_path) or "."
fd, tmp = tempfile.mkstemp(prefix=".config.", dir=directory)
try:
    with os.fdopen(fd, "w") as f:
        f.write(rendered)
    os.chmod(tmp, 0o640)
    try:
        os.chown(tmp, 0, grp.getgrnam("olla").gr_gid)
    except KeyError:
        pass
    if not validate(tmp):
        sys.exit(f"olla rejected the rendered config; {conf_path} left unchanged")
    os.replace(tmp, conf_path)
except BaseException:
    try:
        os.unlink(tmp)
    except FileNotFoundError:
        pass
    raise

subprocess.run(["systemctl", "restart", "olla"], check=True)
for _ in range(30):
    probe = subprocess.run(
        ["curl", "-sS", "-m", "2", "-o", "/dev/null", "-w", "%{http_code}",
         "http://127.0.0.1:40114/olla/health"],
        capture_output=True, text=True,
    )
    if probe.stdout.strip() not in ("", "000"):
        break
    time.sleep(1)
print(f"[changed] {conf_path}: converged and olla restarted")
PY
RSH
} | ssh -o BatchMode=yes -o ConnectTimeout=10 "$SSH_TARGET" 'sudo -n bash -s'
