#!/usr/bin/env bash
# Installs the disk image builder into a Python environment of its own, for
# sign-macos.sh to use as DMGBUILD_PYTHON=<folder>/bin/python:
#
#   scripts/release/install-dmgbuild.sh <folder>
#
# dmgbuild needs Python 3.11 or newer, and the python3 that comes with macOS
# is older. GitHub's Macs keep newer ones in their tool cache; 3.14 is the one
# dmgbuild was tried with.
set -euo pipefail

cd "$(dirname "$0")/../.."

folder=$1
python=
for candidate in "${RUNNER_TOOL_CACHE:-}"/Python/3.14.*/*/bin/python3 \
  python3.14 python3.13 python3.12 python3.11 python3; do
  if "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 11))' 2>/dev/null; then
    python=$candidate
    break
  fi
done
if [ -z "$python" ]; then
  echo "ERROR: the disk image builder needs Python 3.11 or newer, and this machine has none." >&2
  exit 1
fi
"$python" --version

"$python" -m venv "$folder"
# The packages are checked against recorded hashes, and run nothing here.
"$folder/bin/pip" install --require-hashes --only-binary :all: --no-deps \
  -r scripts/release/dmg-requirements.txt
"$folder/bin/python" -c 'import dmgbuild'
