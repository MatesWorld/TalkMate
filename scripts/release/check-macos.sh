#!/usr/bin/env bash
# Opens the signed installer and update bundle as a Mac would, and starts the
# app from both. macOS refuses to start it when a library is missing or fails
# its signature check. Runs apart from signing, on a machine without its keys:
#
#   scripts/release/check-macos.sh <folder of signed files> <version>
set -euo pipefail

files=$1
version=$2
work=$(mktemp -d)
# macOS usually puts temporary files under /var, a symlink to /private/var.
# Tauri rejects symlinks in the executable path when locating app resources.
work=$(cd "$work" && pwd -P)
mount="$work/installer"
cleanup() {
  hdiutil detach "$mount" -force >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

start() {
  codesign --verify --deep --strict "$1"
  spctl --assess --type execute --verbose=2 "$1"
  found=$(plutil -extract CFBundleShortVersionString raw "$1/Contents/Info.plist")
  if [ "$found" != "$version" ]; then
    echo "ERROR: the app says it is $found, not $version." >&2
    exit 1
  fi
  "$1/Contents/MacOS/talkmate" --asr-status
  "$1/Contents/MacOS/talkmate-server" --version
}

dmg="$files/TalkMate_${version}_aarch64.dmg"
xcrun stapler validate "$dmg"
mkdir "$mount"
hdiutil attach "$dmg" -readonly -nobrowse -mountpoint "$mount"
# The installer window: its layout, and somewhere to drag the app.
test -f "$mount/.DS_Store"
test "$(readlink "$mount/Applications")" = /Applications
start "$mount/TalkMate.app"

mkdir "$work/update"
/usr/bin/tar -xzf "$files/TalkMate.app.tar.gz" -C "$work/update"
start "$work/update/TalkMate.app"
