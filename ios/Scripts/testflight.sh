#!/bin/bash
# Preview release: builds the version on main and uploads it to App Store Connect.
# The Internal Testers group in TestFlight gets every uploaded build automatically.
# Run it after the release PR merges.
# Signing and upload use the Apple account signed in to Xcode on this Mac.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "$(git branch --show-current)" != "main" ] || [ -n "$(git status --porcelain)" ]; then
    echo "Release from a clean main." >&2
    exit 1
fi
git pull --ff-only
Scripts/prepare-llama.sh
bash Scripts/prepare-lingoboard.sh
Scripts/build-bridge.sh
# This is TalkMate's own release: its screens follow our update service once the signing
# certificate exists. Any other build of this repository runs the screens it shipped with.
export TALKMATE_SCREENS_UPDATES=official
# Never with the test settings of prove-screens.sh, nor with a check's older JavaScript.
env -u TALKMATE_SCREENS_UPDATES_URL -u TALKMATE_SCREENS_CERTIFICATE -u SCREENS_REUSE_NATIVE \
    -u EXPO_PUBLIC_PROOF_LABEL -u EXPO_PUBLIC_PROOF_CRASH Scripts/build-screens.sh
# Nothing is uploaded unless what is about to ship is as intended. Without a certificate in the
# repository, screen updates are off. With one they are on, and the app follows our own address
# on production and trusts only that certificate.
settings="Packages/TalkMateScreens/xcframeworks/TalkMateScreens.xcframework/ios-arm64/TalkMateScreens.framework/Expo.plist"
setting() { /usr/libexec/PlistBuddy -c "Print :$1" "$settings" 2>/dev/null | tr -d '[:space:]'; }
[ -f "$settings" ] || { echo "The screens framework has no Expo.plist to check." >&2; exit 1; }
node AppScreens/scripts/ota.mjs check-release --certificate AppScreens/keys/certificate.pem \
    --enabled "$(setting EXUpdatesEnabled)" --url "$(setting EXUpdatesURL)" \
    --built-certificate "$(setting EXUpdatesCodeSigningCertificate)" \
    --channel "$(setting EXUpdatesRequestHeaders:expo-channel-name)"

out="$PWD/.build-support/Release"
rm -rf "$out"
mkdir -p "$out"

xcodebuild archive -project TalkMate.xcodeproj -scheme TalkMate -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$out/TalkMate.xcarchive" -allowProvisioningUpdates

cat > "$out/ExportOptions.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>app-store-connect</string>
	<key>destination</key>
	<string>upload</string>
</dict>
</plist>
PLIST

xcodebuild -exportArchive -archivePath "$out/TalkMate.xcarchive" \
    -exportOptionsPlist "$out/ExportOptions.plist" -exportPath "$out/Export" -allowProvisioningUpdates

# The upload is in. Its screens' runtime version is registered, so publish-screens.sh accepts
# updates for this build. The runtime is the one the archived framework carries, which is what
# phones will send.
if [ "$(setting EXUpdatesEnabled)" != "false" ]; then
    info="$out/TalkMate.xcarchive/Info.plist"
    carried="$(find "$out/TalkMate.xcarchive/Products/Applications" -path '*TalkMateScreens.framework/*' -name fingerprint -type f | head -n 1)"
    if [ -n "$carried" ]; then
        runtime="$(cat "$carried")"
    else
        runtime="$(cd AppScreens && npx expo-updates runtimeversion:resolve --platform ios | node -p 'JSON.parse(require("fs").readFileSync(0, "utf8")).runtimeVersion')"
    fi
    version="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleShortVersionString' "$info" || true)"
    build="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleVersion' "$info" || true)"
    register=(node AppScreens/scripts/ota.mjs register --bucket talkmate-releases --runtime "$runtime"
        --version "$version" --build "$build"
        --commit "$(git rev-parse HEAD)")
    "${register[@]}" || {
        # Running this script again would upload the build again.
        echo "The build is uploaded, but its screens cannot be updated until this works, from $PWD:" >&2
        echo "  bunx wrangler login && ${register[*]}" >&2
        exit 1
    }
fi
