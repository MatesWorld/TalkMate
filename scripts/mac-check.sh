#!/bin/bash
# Share one build slot between local worktrees and the Mac's Actions runners.
# Use this for finite checks only. A development server would hold it indefinitely.
set -euo pipefail
export CARGO_BUILD_JOBS=4 CMAKE_BUILD_PARALLEL_LEVEL=4 RUST_TEST_THREADS=4 TALKMATE_CI_JOBS=4
exec /usr/bin/lockf -k "$HOME/Library/Caches/TalkMate-check.lock" nice -n 10 "$@"
