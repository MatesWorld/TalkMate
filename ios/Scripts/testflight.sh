#!/bin/bash
# Preview release: builds the version on main and uploads it to App Store Connect.
# The Internal Testers group in TestFlight gets every uploaded build automatically.
# After the release PR merges: testflight.sh [--check-only] <approved merge commit>
# Signing and upload use the Apple account signed in to Xcode on this Mac.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "$*" >&2; exit 1; }
check_only=no
if [ "${1:-}" = --check-only ]; then check_only=yes; shift; fi
[[ $# == 1 && ${1:-} =~ ^[0-9a-f]{40}$ ]] || fail "Usage: testflight.sh [--check-only] <full approved commit>"
commit="$1"
check_source() {
    local changes
    changes="$(git status --porcelain)"
    [ "$(git branch --show-current)" = main ] && [ "$(git rev-parse HEAD)" = "$commit" ] &&
        [ -z "$changes" ] || fail "Use a clean main at the approved commit. Nothing was uploaded."
    local main
    main="$(gh api repos/MatesWorld/TalkMate/commits/main --jq .sha)"
    [ "$commit" = "$main" ] || fail "The approved commit is not the current TalkMate main. Check the release again."
}
check_source

# Check local signing before compiling. Xcode can manage distribution certificates remotely.
local_config=Configuration/Local.xcconfig
[ -f "$local_config" ] && git check-ignore -q "$local_config" ||
    fail "Set up the ignored Configuration/Local.xcconfig on the release Mac first."
value() { awk -F= -v key="$1" '{sub(/\/\/.*/, ""); gsub(/[[:space:]]/, "")} $1 == key {print $2}' "$local_config"; }
team="$(value DEVELOPMENT_TEAM)"
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] && [ "$(value TALKMATE_BUNDLE_ID)" = com.talkmate.ios ] &&
    [ "$(value TALKMATE_APP_GROUP)" = group.com.talkmate.ios ] ||
    fail "Check the Apple team, TalkMate app ID and keyboard group in $local_config."
# A development certificate's name can end in a personal ID. Check the team on the archive.
identities="$(security find-identity -v -p codesigning)"
[[ "$identities" == *"Apple Development:"* || "$identities" == *"Apple Distribution:"* ]] ||
    fail "No valid Apple signing identity. Check Xcode Accounts."

plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1"; }
version="$(plist Configuration/App-Info.plist CFBundleShortVersionString)"
build="$(plist Configuration/App-Info.plist CFBundleVersion)"
check_version() {
    [ "$(plist "$1" CFBundleShortVersionString)" = "$version" ] &&
        [ "$(plist "$1" CFBundleVersion)" = "$build" ] || fail "$1 does not match $version ($build)."
}
check_version Configuration/Keyboard-Info.plist
certificate=AppScreens/keys/certificate.pem
git ls-files --error-unmatch "$certificate" >/dev/null 2>&1 && [ -s "$certificate" ] ||
    fail "Set up screen updates and merge the public certificate first. See AppScreens/keys/README.md."
openssl x509 -in "$certificate" -checkend 0 -noout >/dev/null || fail "Check the screen update certificate."
[ -f "$HOME/.config/talkmate/screens-signing-key.sealed" ] || fail "The sealed screen signing key is missing on this Mac."
export WRANGLER_CACHE_DIR="$PWD/.build-support/.wrangler/cache"
node AppScreens/scripts/ota.mjs check-store --bucket talkmate-releases ||
    fail "Check Cloudflare access before uploading to TestFlight."
echo "TalkMate $version ($build) at $commit passed preflight. The full tests run before archiving."
if [ "$check_only" = yes ]; then exit 0; fi

# Only TalkMate's own release follows our screen update service.
export TALKMATE_SCREENS_UPDATES=official
# Never with the test settings of prove-screens.sh, nor with a check's older JavaScript.
unset TALKMATE_SCREENS_UPDATES_URL TALKMATE_SCREENS_CERTIFICATE SCREENS_REUSE_NATIVE \
    EXPO_PUBLIC_PROOF_LABEL EXPO_PUBLIC_PROOF_CRASH
# Test the exact checkout with the official screen settings. The archive
# reuses the frameworks, bridge and offline model this check prepared.
../scripts/mac-check.sh Scripts/check.sh
check_source

out="$PWD/.build-support/Release"
rm -rf "$out"
mkdir -p "$out"

xcodebuild archive -project TalkMate.xcodeproj -scheme TalkMate -configuration Release \
    -clonedSourcePackagesDirPath "$PWD/.build-support/SourcePackages" \
    -destination 'generic/platform=iOS' -archivePath "$out/TalkMate.xcarchive" -allowProvisioningUpdates

# Check what Xcode actually archived, including the keyboard, before the irreversible upload.
app="$out/TalkMate.xcarchive/Products/Applications/TalkMate.app"
keyboard="$app/PlugIns/TalkMateKeyboard.appex"
check_version "$app/Info.plist"
check_version "$keyboard/Info.plist"
[ "$(plist "$app/Info.plist" CFBundleIdentifier)" = com.talkmate.ios ] &&
    [ "$(plist "$keyboard/Info.plist" CFBundleIdentifier)" = com.talkmate.ios.keyboard ] &&
    [ "$(plist "$out/TalkMate.xcarchive/Info.plist" ApplicationProperties:Team)" = "$team" ] ||
    fail "The archived app, keyboard or signing team does not match TalkMate."
framework="$app/Frameworks/TalkMateScreens.framework"
setting() { plist "$framework/Expo.plist" "$1" | tr -d '[:space:]'; }
node AppScreens/scripts/ota.mjs check-release --certificate "$certificate" \
    --enabled "$(setting EXUpdatesEnabled)" --url "$(setting EXUpdatesURL)" \
    --built-certificate "$(setting EXUpdatesCodeSigningCertificate)" \
    --channel "$(setting EXUpdatesRequestHeaders:expo-channel-name)"
# Use the runtime Expo reads on the phone. Recomputing it from the checkout
# could register a different version or conceal a missing fingerprint file.
runtime="$(setting EXUpdatesRuntimeVersion)"
if [ "$runtime" = file:fingerprint ]; then
    runtime="$(cat "$framework/EXUpdates.bundle/fingerprint")"
fi
[[ "$runtime" =~ ^[0-9a-f]{40}$ ]] || fail "Cannot identify the archived screens for updates."
# A cached framework can predate an update that phones will still prefer.
manifest="$framework/EXUpdates.bundle/app.manifest"
[ -f "$manifest" ] || manifest="$app/app.manifest"
embedded_at="$(node -e '
    const { commitTime } = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
    if (!Number.isSafeInteger(commitTime) || commitTime <= 0) process.exit(1);
    console.log(new Date(commitTime).toISOString());
' "$manifest")" || fail "Cannot determine when the archived screens were built."

cat > "$out/ExportOptions.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>app-store-connect</string>
	<key>destination</key>
	<string>upload</string>
	<key>manageAppVersionAndBuildNumber</key>
	<false/>
</dict>
</plist>
PLIST

check_source
xcodebuild -exportArchive -archivePath "$out/TalkMate.xcarchive" \
    -exportOptionsPlist "$out/ExportOptions.plist" -exportPath "$out/Export" -allowProvisioningUpdates

# Register the uploaded build without sending an update to any phone.
register=(node AppScreens/scripts/ota.mjs register --bucket talkmate-releases --runtime "$runtime"
    --version "$version" --build "$build" --commit "$commit" --embedded-at "$embedded_at")
"${register[@]}" || {
    echo "Already uploaded. Retry only screen registration from $PWD:" >&2
    echo "  bunx wrangler login && ${register[*]} && Scripts/publish-screens.sh sync" >&2
    exit 1
}
node AppScreens/scripts/screen-status.mjs sync ||
    echo "Already uploaded. Retry only the GitHub status with ios/Scripts/publish-screens.sh sync." >&2
