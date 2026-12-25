#!/bin/bash
# Builds the shared text rules (core/) for Swift: the library for iPhone, the
# simulator and this Mac, and the Swift code that calls it. Run it after a
# change in core/ or ios/Bridge/; check.sh and testflight.sh run it for you.
set -euo pipefail
cd "$(dirname "$0")/.."
bridge="$PWD/Bridge"
out="$PWD/Packages/TalkMateCore/Generated"
framework="$out/talkmate_bridgeFFI.xcframework"
work="$PWD/.build-support/bridge"

host="$(rustc -vV | sed -n 's/^host: //p')"
targets=(aarch64-apple-ios aarch64-apple-ios-sim "$host")
# Only what is missing is added, so a Mac that has them all is left as it is.
installed="$(rustup target list --installed)"
for target in "${targets[@]}"; do
    grep -qxF "$target" <<<"$installed" || rustup target add "$target"
done
libraries=()
for target in "${targets[@]}"; do
    cargo build --quiet --release --manifest-path "$bridge/Cargo.toml" --target "$target"
    libraries+=("$bridge/target/$target/release/libtalkmate_bridge.a")
done

# The Swift code and C header are read back out of the built library.
rm -rf "$work"
(cd "$bridge" && cargo run --quiet --release --features bindgen --bin uniffi-bindgen -- \
    generate "${libraries[2]}" --language swift --no-format --out-dir "$work")
mkdir -p "$out/TalkMateBridge" "$work/Headers/talkmate_bridgeFFI"
mv "$work/talkmate_bridgeFFI.h" "$work/Headers/talkmate_bridgeFFI/"
mv "$work/talkmate_bridgeFFI.modulemap" "$work/Headers/talkmate_bridgeFFI/module.modulemap"

# Unchanged output is left alone, so Xcode does not rebuild what uses it.
swift="$out/TalkMateBridge/talkmate_bridge.swift"
cmp -s "$work/talkmate_bridge.swift" "$swift" || cp "$work/talkmate_bridge.swift" "$swift"
stale=0
[ -d "$framework" ] || stale=1
for library in "${libraries[@]}"; do
    [ "$library" -nt "$framework/Info.plist" ] && stale=1
done
if [ "$stale" = 1 ]; then
    rm -rf "$framework"
    arguments=()
    for library in "${libraries[@]}"; do
        arguments+=(-library "$library" -headers "$work/Headers")
    done
    xcodebuild -create-xcframework "${arguments[@]}" -output "$framework" >/dev/null
fi
