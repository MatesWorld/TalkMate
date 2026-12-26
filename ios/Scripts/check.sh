#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_root="$PWD/.build-support"
# The Mac check wrapper sets this, and so does CI.
jobs="${TALKMATE_CI_JOBS:-}"
# In CI prepare-ios has already supplied all three packages.
if [ "${1:-}" != --prepared ]; then
    Scripts/prepare-llama.sh
    Scripts/build-bridge.sh
    Scripts/build-screens.sh
fi
(cd AppScreens && bun run typecheck && bun test)

# Use our own simulator so the checks never touch a developer's open device.
choice="$(xcrun simctl list -j | node Scripts/pick-simulator.mjs "$(xcrun --sdk iphonesimulator --show-sdk-version)")"
read -r sim_runtime sim_type _ <<<"$choice"
device="$(xcrun simctl create "TalkMate tests" "$sim_type" "$sim_runtime")"
trap 'xcrun simctl delete "$device"' EXIT
# On a fresh Mac the first boot takes minutes. Start it during the package
# tests and device build. Xcode waits for this same simulator before testing.
if [ "${GITHUB_ACTIONS:-}" = true ]; then
    xcrun simctl boot "$device"
fi

swift test ${jobs:+--jobs "$jobs"} --package-path Packages/TalkMateCore --scratch-path "$build_root/core-tests"
swift test ${jobs:+--jobs "$jobs"} --package-path Packages/TalkMateStorage --scratch-path "$build_root/storage-tests"
# The bridge's Swift types against the examples the JavaScript side is checked with.
swift test ${jobs:+--jobs "$jobs"} --package-path Packages/TalkMateScreenContract --scratch-path "$build_root/contract-tests"
xcodebuild ${jobs:+-jobs "$jobs"} -project TalkMate.xcodeproj -target TalkMate -configuration Debug -sdk iphoneos \
    SYMROOT="$build_root/TargetBuild" OBJROOT="$build_root/Intermediates" CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO build
Scripts/check-keyboard-clean.sh "$build_root/TargetBuild/Debug-iphoneos/TalkMate.app"
# The test scheme builds the simulator app and keyboard as well as the tests.
xcodebuild ${jobs:+-jobs "$jobs"} -project TalkMate.xcodeproj -scheme TalkMateTests -configuration Debug \
    -destination "id=$device" -derivedDataPath "$build_root/SimulatorBuild" -parallel-testing-enabled NO \
    CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO test
