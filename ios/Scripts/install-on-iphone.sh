#!/bin/bash
# Builds this checkout as it would ship and installs it on the iPhone connected to this Mac,
# to try something before it is released. It replaces the TalkMate on that iPhone and keeps
# what is in it. Nothing is uploaded, and nobody else gets it.
# Signing uses the Apple account signed in to Xcode, and Configuration/Local.xcconfig.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ ! -f Configuration/Local.xcconfig ]; then
    # It is not in git, so another worktree does not have it.
    main="$(git worktree list --porcelain | sed -n '1s/^worktree //p')/ios/Configuration/Local.xcconfig"
    [ -f "$main" ] || { echo "Configuration/Local.xcconfig is missing. Copy it from the checkout you release from." >&2; exit 1; }
    cp "$main" Configuration/Local.xcconfig
fi

found="$(mktemp)"
trap 'rm -f "$found"' EXIT
xcrun devicectl list devices --json-output "$found" >/dev/null
# Prints the id and name of the one iPhone to use, or says what to do.
phone="$(node -e '
  const stop = (text) => { console.error(text); process.exit(1); };
  const { devices = [] } = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).result ?? {};
  const phones = devices.filter((each) => each.hardwareProperties?.deviceType === "iPhone"
    && each.hardwareProperties.reality !== "simulated" && each.connectionProperties?.transportType);
  if (!phones.length) stop("No iPhone found. Connect it with a cable, unlock it and tap Trust, then run this again.");
  if (phones.length > 1) stop("More than one iPhone is connected. Leave only the one to install on.");
  const [{ hardwareProperties, deviceProperties = {} }] = phones;
  if (deviceProperties.developerModeStatus === "disabled")
    stop("Turn on Developer Mode on the iPhone (Settings, Privacy & Security, Developer Mode), then run this again.");
  console.log(hardwareProperties.udid + " " + (deviceProperties.name ?? "iPhone"));
' "$found")"
id="${phone%% *}"
echo "Building TalkMate for ${phone#* }. The first time takes a while."

Scripts/prepare-llama.sh
bash Scripts/prepare-lingoboard.sh
Scripts/build-bridge.sh
# Never with the test settings of prove-screens.sh, nor with a check's older JavaScript.
env -u TALKMATE_SCREENS_UPDATES_URL -u TALKMATE_SCREENS_CERTIFICATE -u SCREENS_REUSE_NATIVE \
    -u EXPO_PUBLIC_PROOF_LABEL -u EXPO_PUBLIC_PROOF_CRASH Scripts/build-screens.sh

out="$PWD/.build-support/iPhone"
xcodebuild build -quiet -project TalkMate.xcodeproj -scheme TalkMate -configuration Release \
    -destination "id=$id" -derivedDataPath "$out" -allowProvisioningUpdates -allowProvisioningDeviceRegistration
xcrun devicectl device install app --device "$id" "$out/Build/Products/Release-iphoneos/TalkMate.app"
echo "TalkMate is on ${phone#* }. Open it there."
