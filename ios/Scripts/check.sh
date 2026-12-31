#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_root="$PWD/.build-support"
# The Mac check wrapper sets this, and so does CI.
jobs="${TALKMATE_CI_JOBS:-}"
# CI prepares the packages separately. Keyboard development only needs the
# standalone simulator tests. Xcode still resolves all local Swift packages.
case "${1:-}" in
    "") target=all ;;
    --keyboard) target=keyboard ;;
    --prepared) target="${2:-all}" ;;
    *) echo "Usage: check.sh [--keyboard]" >&2; exit 1 ;;
esac
if [ "${1:-}" != --prepared ]; then
    Scripts/prepare-llama.sh
    bash Scripts/prepare-lingoboard.sh
    Scripts/build-bridge.sh
    if [ "$target" = keyboard ]; then
        [ -f Packages/TalkMateScreens/Package.swift ] || Scripts/build-screens.sh
    else
        Scripts/build-screens.sh
        (cd AppScreens && bun run typecheck && bun test)
    fi
fi
# CI runs the screens on Linux, the device and simulator jobs on separate Macs.
case "$target" in
    device|keyboard|corrections|clean-words|all) ;;
    *) echo "Unknown check target: $target" >&2; exit 1 ;;
esac
if [ "$target" = device ] || [ "$target" = all ]; then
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

    if [ "$target" = device ]; then exit 0; fi
fi

# Build the simulator app and keyboard once. The second Mac needs only the
# standalone test bundle, which compiles the keyboard sources directly.
scheme=TalkMate
replay="$target"
if [ "$target" = keyboard ]; then replay=all; fi
if [ "$target" = corrections ] || [ "$target" = keyboard ]; then scheme=TalkMateTests; fi
# Hosted Macs are disposable. Locally, always create a private test device.
choice="$(xcrun simctl list -j | node Scripts/pick-simulator.mjs "$(xcrun --sdk iphonesimulator --show-sdk-version)")"
read -r sim_runtime sim_type _ <<<"$choice"
device=""
if [ "${GITHUB_ACTIONS:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ]; then
    device=$(xcrun simctl list devices available -j | node -e '
        const devices = JSON.parse(require("fs").readFileSync(0)).devices[process.argv[1]] ?? [];
        console.log(devices.find(d => d.deviceTypeIdentifier === process.argv[2] && d.state === "Shutdown")?.udid ?? "");
    ' "$sim_runtime" "$sim_type")
fi
if [ -z "$device" ]; then
    device="$(xcrun simctl create "TalkMate tests" "$sim_type" "$sim_runtime")"
    trap 'xcrun simctl delete "$device"' EXIT
fi
# Xcode forwards TEST_RUNNER_ variables to the test process without the prefix.
export TEST_RUNNER_TALKMATE_TAP_REPLAY="$replay"
simulator_tests=(xcodebuild ${jobs:+-jobs "$jobs"} -project TalkMate.xcodeproj -scheme "$scheme" -configuration Debug
    -destination "id=$device" -derivedDataPath "$build_root/SimulatorBuild" -parallel-testing-enabled NO
    CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO)
"${simulator_tests[@]}" build-for-testing
if [ "$scheme" = TalkMateTests ]; then
    # The clean-words Mac also runs every other simulator test.
    simulator_tests+=(-only-testing:TalkMateTests/AutocorrectBenchmarkTests)
fi

# Xcode sometimes never reaches the test runner in the simulator, and waits most of an hour
# before it says so. The tests take a few minutes: a run that takes fifteen is stopped, and
# tried once more on a restarted simulator.
for attempt in 1 2; do
    log="$build_root/simulator-test.log"
    "${simulator_tests[@]}" test-without-building > >(tee "$log") 2>&1 &
    tests=$!
    (sleep 900 && kill "$tests") >/dev/null 2>&1 &
    limit=$!
    result=0
    wait "$tests" || result=$?
    if kill -0 "$limit" 2>/dev/null; then
        pkill -P "$limit" 2>/dev/null || true
        kill "$limit" 2>/dev/null || true
        if [ "$result" = 0 ] && ! grep -Fq "TalkMate replay complete: $replay" "$log"; then
            echo "Xcode did not report the expected $replay keyboard replay." >&2
            exit 1
        fi
        exit "$result"
    fi
    echo "The simulator tests did not finish in fifteen minutes (attempt $attempt)." >&2
    xcrun simctl shutdown "$device" || true
done
exit 1
