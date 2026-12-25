#!/bin/bash
# Copies the WebGPU bench page to a phone's App Group (DEBUG builds only read it). The page runs
# the engine files the keyboard ships (ios/Resources/GPUEngine), from the installed build.
#   deploy.sh --device <udid> [--wav <16 kHz wav>]
# UDID and WAV_PATH may also come from the environment.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
UDID="${UDID:-}"
WAV_PATH="${WAV_PATH:-}"
GROUP_ID="${TALKMATE_APP_GROUP:-group.com.talkmate.ios}"
DEST_DIR="Library/Caches/webgpu-bench"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --wav) WAV_PATH="${2:-}"; shift 2 ;;
    --device) UDID="${2:-}"; shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$UDID" ]]; then
  echo "Give the phone: --device <udid> or UDID=<udid> (see: xcrun devicectl list devices)" >&2
  exit 2
fi
if [[ -n "$WAV_PATH" && ! -f "$WAV_PATH" ]]; then
  echo "No such file: $WAV_PATH" >&2
  exit 2
fi

copy_to_phone() {
  xcrun devicectl device copy to --device "$UDID" \
    --domain-type appGroupDataContainer --domain-identifier "$GROUP_ID" \
    --source "$1" --destination "$DEST_DIR/$2" >/dev/null
}

if command -v node >/dev/null 2>&1; then
  for f in gpu.js gguf.js cohere.js llm.js; do
    node --check "$SCRIPT_DIR/../../Resources/GPUEngine/$f"
  done
  node -e 'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))' "$SCRIPT_DIR/cases.json"
  echo "JS syntax check passed"
else
  echo "Warning: node not found, skipping JS syntax check" >&2
fi

for f in index.html cases.json; do
  copy_to_phone "$SCRIPT_DIR/$f" "$f"
done
echo "Deployed the page to $GROUP_ID/$DEST_DIR"

if [[ -n "$WAV_PATH" ]]; then
  copy_to_phone "$WAV_PATH" sample_22s.wav
  echo "Deployed sample_22s.wav to $GROUP_ID/$DEST_DIR"
fi
