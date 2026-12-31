#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
revision=1579b02545274244eb159d204218d8dfab37baf0
source_dir="$PWD/.build-support/llama.cpp"
# A framework from an older checkout can still link after a security update.
# Keep the stamp beside the output and write it only after both builds succeed.
stamp="$source_dir/build-apple/llama-version"
version="$revision"
architectures=''
if [ "${GITHUB_ACTIONS:-}" = true ] && [ "$(uname -m)" = arm64 ]; then
    # The upstream script sets both CMake's slice list and the packaging loop.
    architectures='s/arm64[; ]x86_64/arm64/g'
    version="$revision-arm64"
fi
if [ -d "$source_dir/build-apple/llama.xcframework" ] && [ "$(cat "$stamp" 2>/dev/null)" = "$version" ]; then
    exit 0
fi
mkdir -p .build-support
fresh=0
if [ ! -d "$source_dir/.git" ]; then
    git clone --no-checkout --filter=blob:none https://github.com/ggml-org/llama.cpp.git "$source_dir"
    fresh=1
fi
if ! git -C "$source_dir" cat-file -e "$revision^{commit}" 2>/dev/null; then
    git -C "$source_dir" fetch --depth 1 origin "$revision"
fi
# A --no-checkout clone reports every file as deleted, so only check existing checkouts.
if [ "$fresh" = 0 ] && [ -n "$(git -C "$source_dir" status --porcelain --untracked-files=no)" ]; then
    echo "llama.cpp has local changes. Preserve or remove those changes before rebuilding." >&2
    exit 1
fi
git -C "$source_dir" checkout --detach "$revision"
cd "$source_dir"
rm -f "$stamp"
# Upstream passes an explicit -j for every CPU, overriding CMake's job limit.
# Apply the check budget without changing the pinned checkout.
sed -e 's/^JOBS_PER_BUILD=.*/JOBS_PER_BUILD=${TALKMATE_CI_JOBS:-4}/' -e "$architectures" build-xcframework.sh |
    bash -s -- ios-device ios-sim
echo "$version" > "$stamp"
