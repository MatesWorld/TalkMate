#!/usr/bin/env bash
# Gives people preview builds, or takes them away. The list lives in the
# private R2 bucket at testers/preview-codes.json ({ "<name>": "<code>" }),
# which the website's update feed reads on every tester's update check.
# Changes apply at once; nothing is deployed.
#
#   scripts/preview-tester.sh add <name>      prints the new code to send them
#   scripts/preview-tester.sh remove <name>
#   scripts/preview-tester.sh list
#
# Needs a wrangler login with write access to the talkmate-releases bucket.
set -euo pipefail

BUCKET=talkmate-releases
KEY=testers/preview-codes.json
ACTION="${1:-}"
NAME="${2:-}"

case "$ACTION" in
  add | remove) [ -n "$NAME" ] || { echo "Usage: $0 $ACTION <name>" >&2; exit 1; } ;;
  list) ;;
  *) echo "Usage: $0 add|remove <name> | list" >&2; exit 1 ;;
esac

wrangler() { bunx wrangler@4.127.0 "$@"; }
LIST=$(mktemp)
trap 'rm -f "$LIST"' EXIT
# No list yet means no testers.
wrangler r2 object get --remote "${BUCKET}/${KEY}" --file "$LIST" >/dev/null 2>&1 || echo "{}" >"$LIST"

python3 - "$LIST" "$ACTION" "$NAME" <<'PY'
import json, re, secrets, sys

path, action, name = sys.argv[1:]
codes = json.load(open(path))
name = re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")
if action == "list":
    for tester, code in sorted(codes.items()):
        print(f"{tester}: {code}")
    sys.exit()
if action == "add":
    if name in codes:
        sys.exit(f"{name} is already a tester: {codes[name]}")
    codes[name] = f"{name}-{secrets.token_hex(4)}"
    print(f"Preview code for {name}: {codes[name]}")
elif name not in codes:
    sys.exit(f"{name} is not a tester.")
else:
    del codes[name]
    print(f"Removed {name}.")
json.dump(codes, open(path, "w"), indent=2)
PY

if [ "$ACTION" != "list" ]; then
  wrangler r2 object put --remote "${BUCKET}/${KEY}" --file "$LIST" --content-type application/json >/dev/null
fi
