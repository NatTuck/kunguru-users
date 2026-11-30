# ensure-keys.sh  (run as root on the gateway host, over `sudo bash -s`)
#
# Converges the Olla API key file. The file holds two kinds of entries:
#   * operator entries -- anything the app did not write (e.g. the app's own
#     `kunguru-app` key). These are preserved byte-for-byte.
#   * app entries -- written by kunguru-users and marked with
#     `note: "kunguru-users"`. These are replaced wholesale by the desired set.
#
# Olla reloads the file when its mtime/size changes (checked at most once a
# second), so no restart is needed and a bad edit never locks anyone out.
#
# Env:
#   KEYS_FILE     absolute path on this host (e.g. /etc/olla/keys.yaml)
#   ENTRIES_B64   base64 of the desired app entries (YAML list items)
#   MODE          apply (default) | check | read
#   KEYS_OWNER    owner:group (default olla:olla)
#   KEYS_MODE     file mode (default 0600)
#
# read mode prints `name<TAB>sha256<TAB>managed` for every entry.
set -euo pipefail

: "${KEYS_FILE:?missing KEYS_FILE}"
MODE="${MODE:-apply}"
OWNER="${KEYS_OWNER:-olla:olla}"
FILE_MODE="${KEYS_MODE:-0600}"
ENTRIES_B64="${ENTRIES_B64:-}"

python3 - "$KEYS_FILE" "$ENTRIES_B64" "$MODE" "$OWNER" "$FILE_MODE" <<'PY'
import base64
import grp
import os
import pwd
import re
import sys
import tempfile

keys_file, entries_b64, mode, owner, file_mode = sys.argv[1:6]
desired = base64.b64decode(entries_b64).decode() if entries_b64 else ""
try:
    with open(keys_file) as f:
        existing = f.read()
except FileNotFoundError:
    existing = ""

# Entries are `- name:` items; everything before the first one is the document
# header (comments + `users:`), which we keep.
item_re = re.compile(r"^\s*-\s+name:\s*(.*)$")
managed_re = re.compile(r"^\s+note:\s*[\"']?kunguru-users[\"']?\s*$", re.M)
name_re = re.compile(r"^\s*-\s+name:\s*(.+?)\s*$", re.M)
hash_re = re.compile(r"^\s*key_sha256:\s*([0-9a-fA-F]{64})\s*$", re.M)

preamble = []
blocks = []
current = None
for line in existing.splitlines(keepends=True):
    if item_re.match(line):
        if current is not None:
            blocks.append(current)
        current = [line]
    elif current is None:
        preamble.append(line)
    else:
        current.append(line)
if current is not None:
    blocks.append(current)

header = "".join(preamble)
if not re.search(r"^\s*users:\s*$", header, re.M):
    header = (header.rstrip("\n") + "\n" if header.strip() else "") + "users:\n"

def entry_name(text):
    m = name_re.search(text)
    if not m:
        return None
    return m.group(1).strip().strip('"').strip("'")

def entry_hash(text):
    m = hash_re.search(text)
    return m.group(1).lower() if m else None

if mode == "read":
    for block in blocks:
        text = "".join(block)
        name = entry_name(text)
        h = entry_hash(text)
        if name and h:
            print(f"{name}\t{h}\t{1 if managed_re.search(text) else 0}")
    sys.exit(0)

preserved = []
dropped = 0
replaced = 0
# Names the app is writing now. An unmarked entry with one of these names (a key
# minted before the app owned the file) is replaced, not preserved, so the
# converge never produces duplicate entries.
desired_names = {
    n.strip().strip('"').strip("'")
    for n in re.findall(r"^\s*-\s+name:\s*(.+?)\s*$", desired, re.M)
}
for block in blocks:
    text = "".join(block)
    if managed_re.search(text):
        dropped += 1
        continue
    name = entry_name(text)
    if name is not None and name in desired_names:
        replaced += 1
        continue
    preserved.append(text if text.endswith("\n") else text + "\n")

if desired and not desired.endswith("\n"):
    desired += "\n"

rendered = header + "".join(preserved) + desired

if rendered == existing:
    print(f"[ok]     {keys_file}: already converged "
          f"({len(preserved)} operator, {len(desired_names)} app entries)")
    sys.exit(0)

if mode == "check":
    print(f"[drift]  {keys_file}: would write {len(desired_names)} app entries "
          f"({dropped} managed + {replaced} unmarked replaced, "
          f"{len(preserved)} operator entries preserved)")
    sys.exit(1)

if mode != "apply":
    print(f"unknown MODE {mode!r} (want apply|check|read)", file=sys.stderr)
    sys.exit(2)

directory = os.path.dirname(keys_file) or "."
fd, tmp = tempfile.mkstemp(prefix=".keys.", dir=directory)
try:
    with os.fdopen(fd, "w") as f:
        f.write(rendered)
    os.chmod(tmp, int(file_mode, 8))
    if ":" in owner:
        user, group = owner.split(":", 1)
        try:
            os.chown(tmp, pwd.getpwnam(user).pw_uid, grp.getgrnam(group).gr_gid)
        except KeyError as exc:
            raise SystemExit(f"keys file owner {owner!r} does not exist: {exc}")
    os.replace(tmp, keys_file)
except BaseException:
    try:
        os.unlink(tmp)
    except FileNotFoundError:
        pass
    raise

print(f"[changed] {keys_file}: {len(preserved)} operator entries preserved, "
      f"{len(desired_names)} app entries written "
      f"({dropped} managed + {replaced} unmarked replaced)")
PY
