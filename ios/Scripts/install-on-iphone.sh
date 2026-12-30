#!/bin/bash
# Both preview modes update the same TalkMate Dev app and keyboard.
# Never installs the App Store or TestFlight identity.
set -euo pipefail
cd "$(dirname "$0")/.."

found="$(mktemp)"
trap 'rm -f "$found"' EXIT
xcrun devicectl list devices --json-output "$found" >/dev/null
# Prints the id and name of the connected device, or says what to do.
phone="$(node -e '
  const stop = (text) => { console.error(text); process.exit(1); };
  const { devices = [] } = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).result ?? {};
  const phones = devices.filter((each) => ["iPhone", "iPad"].includes(each.hardwareProperties?.deviceType)
    && each.hardwareProperties.reality !== "simulated" && each.connectionProperties?.transportType);
  if (!phones.length) stop("Connect one iPhone or iPad to this Mac, unlock it and tap Trust.");
  if (phones.length > 1) stop("More than one device is connected. Leave only the one to install on.");
  const [{ hardwareProperties, deviceProperties = {} }] = phones;
  if (deviceProperties.developerModeStatus === "disabled")
    stop("Turn on Developer Mode in Settings under Privacy & Security, then run this again.");
  console.log(hardwareProperties.udid + " " + (deviceProperties.name ?? "iPhone"));
' "$found")"
id="${phone%% *}"
echo "Preparing TalkMate Dev for ${phone#* }."
bun Scripts/install-dev.ts "$id" "$@"
