#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_root="$PWD/.build-support"
# The Mac check wrapper sets this, and so does CI.
jobs="${TALKMATE_CI_JOBS:-}"
# In CI prepare-ios has already supplied all three packages.
if [ "${1:-}" != --prepared ]; then
    Scripts/prepare-llama.sh
    bash Scripts/prepare-lingoboard.sh
    Scripts/build-bridge.sh
    Scripts/build-screens.sh
fi
(cd AppScreens && bun run typecheck && bun test)

# Give SwiftPM the full build budget before starting the simulator. Compiling
# TalkMateCore on one worker beside a running simulator can take over 20 minutes.
swift test ${jobs:+--jobs "$jobs"} --package-path Packages/TalkMateCore --scratch-path "$build_root/core-tests"
swift test ${jobs:+--jobs "$jobs"} --package-path Packages/TalkMateStorage --scratch-path "$build_root/storage-tests"
# The bridge's Swift types against the examples the JavaScript side is checked with.
swift test ${jobs:+--jobs "$jobs"} --package-path Packages/TalkMateScreenContract --scratch-path "$build_root/contract-tests"

check_device() {
    xcodebuild ${jobs:+-jobs "$jobs"} -project TalkMate.xcodeproj -target TalkMate -configuration Debug -sdk iphoneos \
        SYMROOT="$build_root/TargetBuild" OBJROOT="$build_root/Intermediates" CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO build
    Scripts/check-keyboard-clean.sh "$build_root/TargetBuild/Debug-iphoneos/TalkMate.app"
}

if [ "${GITHUB_ACTIONS:-}" != true ]; then
    check_device
fi

# The test scheme builds the simulator app and keyboard as well as the tests.
# Use our own simulator so the checks never touch a developer's open device.
choice="$(xcrun simctl list -j | node Scripts/pick-simulator.mjs "$(xcrun --sdk iphonesimulator --show-sdk-version)")"
read -r sim_runtime sim_type _ <<<"$choice"
device="$(xcrun simctl create "TalkMate tests" "$sim_type" "$sim_runtime")"
trap 'xcrun simctl delete "$device"' EXIT
simulator_tests=(xcodebuild ${jobs:+-jobs "$jobs"} -project TalkMate.xcodeproj -scheme TalkMateTests -configuration Debug
    -destination "id=$device" -derivedDataPath "$build_root/SimulatorBuild" -parallel-testing-enabled NO
    CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO)
"${simulator_tests[@]}" build-for-testing

# Only the iPhone build runs beside the simulator. It uses separate build
# folders and should run just once even if the simulator needs a retry.
device_checks=""
if [ "${GITHUB_ACTIONS:-}" = true ]; then
    jobs=1 check_device &
    device_checks=$!
fi

# Xcode sometimes never reaches the test runner in the simulator, and waits most of an hour
# before it says so. The tests take a few minutes: a run that takes fifteen is stopped, and
# tried once more on a restarted simulator.
for attempt in 1 2; do
    "${simulator_tests[@]}" test-without-building &
    tests=$!
    (sleep 900 && kill "$tests") >/dev/null 2>&1 &
    limit=$!
    result=0
    wait "$tests" || result=$?
    if kill -0 "$limit" 2>/dev/null; then
        pkill -P "$limit" 2>/dev/null || true
        kill "$limit" 2>/dev/null || true
        break
    fi
    echo "The simulator tests did not finish in fifteen minutes (attempt $attempt)." >&2
    xcrun simctl shutdown "$device" || true
    result=1
done
if [ -n "$device_checks" ]; then
    wait "$device_checks"
fi
exit "$result"
