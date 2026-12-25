#!/usr/bin/env bash
# Signs the Mac app a build job made, and packs it as the installer (a
# notarized disk image) and the update bundle. For the Release workflow's
# signing job, which gives it Apple's credentials:
#
#   scripts/release/sign-macos.sh <TalkMate.app.tar> <version> <output folder>
#
# The certificate lives in a keychain of its own, deleted when this ends.
# DMGBUILD_PYTHON is a Python with dmg-requirements.txt installed.
set -euo pipefail

cd "$(dirname "$0")/../.."

unsigned=$1
version=$2
output=$3
: "${APPLE_CERTIFICATE:?}" "${APPLE_CERTIFICATE_PASSWORD:?}"
: "${APPLE_API_KEY:?}" "${APPLE_API_KEY_ID:?}" "${APPLE_API_ISSUER:?}"
: "${DMGBUILD_PYTHON:?}" "${RUNNER_TEMP:?}"

entitlements=src-tauri/Entitlements.plist
# Only here: builds from source are signed ad hoc (tauri.conf.json).
team=8G499CP4AF
identity="Developer ID Application: ANSHUMAN MANDER ($team)"

umask 077
work=$(mktemp -d "$RUNNER_TEMP/sign.XXXXXX")
keychain="$work/signing.keychain-db"
cleanup() {
  security delete-keychain "$keychain" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

keychain_password=$(openssl rand -hex 32)
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 7200 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
base64 --decode <<<"$APPLE_CERTIFICATE" >"$work/certificate.p12"
security import "$work/certificate.p12" -k "$keychain" -f pkcs12 \
  -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign >/dev/null
rm "$work/certificate.p12"
security set-key-partition-list -S apple-tool:,apple: -s \
  -k "$keychain_password" "$keychain" >/dev/null
# codesign builds the certificate chain from the search list.
security list-keychains -d user -s "$keychain" login.keychain-db
printf '%s\n' "$APPLE_API_KEY" >"$work/notary.p8"
# Nothing started below needs these.
unset APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_API_KEY keychain_password

sign() {
  codesign --force --timestamp --keychain "$keychain" --sign "$identity" "$@"
}

# umask 077 would leave the app readable only by whoever installs it.
umask 022
/usr/bin/tar -xpf "$unsigned" -C "$work"
app="$work/TalkMate.app"

# From the inside out, as Tauri signs: libraries, ServeMate, then the app.
for library in "$app"/Contents/Frameworks/*.dylib; do
  sign --options runtime "$library"
done
sign --options runtime --entitlements "$entitlements" \
  "$app/Contents/MacOS/talkmate-server"
sign --options runtime --entitlements "$entitlements" "$app"

check_app() {
  codesign --verify --deep --strict --verbose=2 "$1"
  local details
  details=$(codesign --display --verbose=2 "$1" 2>&1)
  if [[ $details != *"TeamIdentifier=$team"* ]]; then
    echo "ERROR: the app is not signed by $team." >&2
    exit 1
  fi
}
check_app "$app"

mkdir -p "$output"
bundle="$output/TalkMate.app.tar.gz"
# Without macOS's extra metadata, which the updater would unpack as files.
COPYFILE_DISABLE=1 /usr/bin/tar --no-xattrs --no-mac-metadata \
  -czf "$bundle" -C "$work" TalkMate.app
mkdir "$work/unpacked"
/usr/bin/tar -xzf "$bundle" -C "$work/unpacked"
check_app "$work/unpacked/TalkMate.app"

dmg="$output/TalkMate_${version}_aarch64.dmg"
"$DMGBUILD_PYTHON" -m dmgbuild -s src-tauri/dmg/settings.py \
  -D app="$app" TalkMate "$dmg"
sign "$dmg"

notary=(--key "$work/notary.p8" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER")
result=$(xcrun notarytool submit "$dmg" "${notary[@]}" --wait --timeout 1h --output-format json) || true
if [ "$(jq -r .status <<<"$result")" != Accepted ]; then
  echo "ERROR: Apple did not notarize the installer: $result" >&2
  xcrun notarytool log "$(jq -r .id <<<"$result")" "${notary[@]}" >&2 || true
  exit 1
fi
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
