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

# Finish compiling before the simulator runs. On the hosted Mac even a
# single compiler worker alongside the simulator can stall both tasks.
swift test ${jobs:+--jobs "$jobs"} --package-path Packages/TalkMateCore --scratch-path "$build_root/core-tests"
swift test ${jobs:+--jobs "$jobs"} --package-path Packages/TalkMateStorage --scratch-path "$build_root/storage-tests"
# The bridge's Swift types against the examples the JavaScript side is checked with.
swift test ${jobs:+--jobs "$jobs"} --package-path Packages/TalkMateScreenContract --scratch-path "$build_root/contract-tests"

xcodebuild ${jobs:+-jobs "$jobs"} -project TalkMate.xcodeproj -target TalkMate -configuration Debug -sdk iphoneos \
    SYMROOT="$build_root/TargetBuild" OBJROOT="$build_root/Intermediates" CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO build
app="$build_root/TargetBuild/Debug-iphoneos/TalkMate.app"
Scripts/check-keyboard-clean.sh "$app"
# Without a scene configuration, React Native calls delegate.window during background snapshots.
plutil -extract UIApplicationSceneManifest.UISceneConfigurations.UIWindowSceneSessionRoleApplication.0 \
    raw -expect dictionary "$app/Info.plist" >/dev/null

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
        exit "$result"
    fi
    echo "The simulator tests did not finish in fifteen minutes (attempt $attempt)." >&2
    xcrun simctl shutdown "$device" || true
done
exit 1
