#!/bin/bash
# Builds the app's React Native screens (AppScreens/) into the TalkMateScreens Swift package
# the app links: one framework with the screens' JavaScript inside, plus React Native and
# Hermes. Run it on a fresh checkout and after a change in AppScreens/; check.sh and
# testflight.sh run it for you. Nothing is rebuilt when nothing changed.
#
# CocoaPods runs only inside AppScreens/ios, a generated project that is not in git.
# TalkMate.xcodeproj never sees it. Needs Node 22 or later, bun, CocoaPods and Xcode, and
# installs none of them.
#
# What takes long to make is kept in .build-support/screens between runs: the pods, the
# compiled output and the finished package. A checkout of another branch can delete
# AppScreens/ios and Packages/TalkMateScreens, and both come back from there quickly.
#
# SCREENS_FORCE=1 generates the native project again and rebuilds, whatever changed.
#
# SCREENS_REUSE_NATIVE=1 is for checks only, never for a build that ships. It accepts a kept
# package built from the same native side, whatever JavaScript it holds, and proves that this
# checkout's JavaScript still bundles. A check only needs the app to build against the screens.
set -euo pipefail
cd "$(dirname "$0")/.."
ios="$PWD"
screens="$ios/AppScreens"
out="$ios/Packages/TalkMateScreens"
work="$ios/.build-support/screens"
flavour=--release
if [ "${1:-}" = --debug ]; then
    # Live previews use Metro. Standalone and TestFlight builds always
    # carry their JavaScript with them.
    flavour=--debug
    work="$ios/.build-support/screens-debug"
    unset TALKMATE_SCREENS_UPDATES TALKMATE_SCREENS_UPDATES_URL TALKMATE_SCREENS_CERTIFICATE
fi

missing=()
for tool in node bun pod xcodebuild; do
    command -v "$tool" >/dev/null || missing+=("$tool")
done
if [ ${#missing[@]} -gt 0 ]; then
    echo "build-screens.sh needs these on this Mac, and does not install them: ${missing[*]}" >&2
    echo "(node: Node.js 22 or later; pod: CocoaPods; bun: bun.sh)" >&2
    exit 1
fi
if [ "$(node -p 'Number(process.versions.node.split(".")[0]) >= 22')" != "true" ]; then
    echo "build-screens.sh needs Node.js 22 or later; this is $(node -v)." >&2
    exit 1
fi

# Expo's tools otherwise report usage to Expo and ask questions.
export EXPO_NO_TELEMETRY=1 CI=1
# CocoaPods stops without a UTF-8 locale, which a background job on a Mac does not have.
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
# CocoaPods keeps its downloads here, not in the home folder.
export CP_HOME_DIR="$ios/.build-support/cocoapods/home" CP_CACHE_DIR="$ios/.build-support/cocoapods/cache"
started=$SECONDS
mkdir -p "$work" "$CP_HOME_DIR" "$CP_CACHE_DIR"
cd "$screens"
bun install --frozen-lockfile

# The runtime version: a hash of everything native the JavaScript can reach.
runtime="$(npx expo-updates runtimeversion:resolve --platform ios | node -p 'JSON.parse(require("fs").readFileSync(0, "utf8")).runtimeVersion')"
# The signing certificate is built into the framework, and the runtime version knows only its path.
certificate="${TALKMATE_SCREENS_CERTIFICATE:-keys/certificate.pem}"
[ -f "$certificate" ] && certificate="$(shasum "$certificate" | cut -d ' ' -f 1)" || certificate=none
native="$runtime $certificate"
# Everything else that goes into the framework: the JavaScript, the pictures, and what a test
# sets. The screens' own tests run separately and are never bundled.
sources="$(find . -type f -not -path './node_modules/*' -not -path './ios/*' -not -path './.expo/*' -not -path './dist/*' \
    -not -name '*.test.ts' -not -name '*.test.mjs' -print0 | sort -z | xargs -0 shasum | shasum | cut -d ' ' -f 1)"
settings="$({ env | grep -E '^(EXPO_PUBLIC_|TALKMATE_SCREENS_)' || true; } | sort | shasum | cut -d ' ' -f 1)"
xcode="$(xcodebuild -version | xargs)"
stamp="$native $sources $settings $xcode"
# What the compiled frameworks are made from, leaving out the JavaScript inside them.
native_stamp="$native $settings $xcode"
if [ "$flavour" = --debug ]; then
    stamp="metro $native_stamp"
fi

# Copies the finished package to where the app looks for it, unless that copy is already it.
place() {
    [ "$(cat "$out/.stamp" 2>/dev/null)" = "$stamp" ] && return 0
    rm -rf "$out"
    mkdir -p "$(dirname "$out")"
    # -c shares the files' storage with the kept copy where the disk can, so this is quick.
    cp -cR "$work/package" "$out" 2>/dev/null || cp -R "$work/package" "$out"
    echo "$stamp" > "$out/.stamp"
}

if [ -z "${SCREENS_FORCE:-}" ] && [ -f "$work/package/Package.swift" ] && [ "$(cat "$work/stamp" 2>/dev/null)" = "$stamp" ]; then
    place
    echo "TalkMateScreens is up to date (runtime $runtime)."
    exit 0
fi
if [ -n "${SCREENS_REUSE_NATIVE:-}" ] && [ -z "${SCREENS_FORCE:-}" ] && [ -f "$work/package/Package.swift" ] \
    && [ "$(cat "$work/native-stamp" 2>/dev/null)" = "$native_stamp" ]; then
    # The kept framework carries older JavaScript, which it bundled when it was built.
    rm -rf "$work/bundle-check"
    npx expo export --platform ios --output-dir "$work/bundle-check"
    rm -rf "$work/bundle-check"
    stamp="reused $native_stamp"
    place
    echo "TalkMateScreens is reused for runtime $runtime. Its JavaScript is older than this checkout's, which bundles."
    exit 0
fi
# A full disk would also break whatever else this Mac is building.
# Building over the kept output writes over most of it, so that needs less.
needed=15
[ -d "$work/build" ] && [ -d "$work/Pods" ] && needed=6
free="$(df -Pk "$ios" | awk 'NR == 2 { print int($4 / 1048576) }')"
if [ "$free" -lt "$needed" ]; then
    echo "build-screens.sh needs $needed GB of free disk space here; there are $free GB." >&2
    exit 1
fi
rm -f "$work/stamp" "$work/native-stamp"

# The pods and the compiled output live in the generated project while it is used, and in
# the kept folder otherwise, where nothing deletes them.
kept=(Pods Podfile.lock build)
stash() {
    local item
    for item in "${kept[@]}"; do
        [ -e "ios/$item" ] || continue
        rm -rf "${work:?}/$item"
        mv "ios/$item" "$work/$item"
    done
}
restore() {
    local item
    for item in "${kept[@]}"; do
        if [ -e "$work/$item" ] && [ ! -e "ios/$item" ]; then mv "$work/$item" "ios/$item"; fi
    done
}
trap stash EXIT

# The native project is generated again when the native side or the certificate changed, when
# it is asked for, or when the project is gone.
kind=warm
if [ -n "${SCREENS_FORCE:-}" ] || [ "$(cat "$work/native" 2>/dev/null)" != "$native" ] \
    || [ ! -d ios/TalkMateScreensShell.xcworkspace ] || [ ! -f ios/Podfile ]; then
    kind=cold
    rm -f "$work/native"
    [ -d ios ] && stash
    rm -rf ios
    npx expo prebuild --platform ios --no-install
    restore
    (cd ios && pod install)
    echo "$native" > "$work/native"
else
    restore
fi

# The framework is left unsigned here: Xcode signs it when it puts it in the app.
printf 'CODE_SIGNING_ALLOWED = NO\n' > "$work/build.xcconfig"
# The CI package is linked into unsigned Debug builds on Apple silicon only.
if [ "${GITHUB_ACTIONS:-}" = true ] && [ "$(uname -m)" = arm64 ]; then
    cat >> "$work/build.xcconfig" <<'EOF'
ARCHS[sdk=iphonesimulator*] = arm64
COMPILER_INDEX_STORE_ENABLE = NO
DEBUG_INFORMATION_FORMAT = dwarf
EOF
fi
rm -rf "$work/artifacts"
XCODE_XCCONFIG_FILE="$work/build.xcconfig" npx expo-brownfield build:ios "$flavour" --verbose \
    --scheme TalkMateScreens --xcworkspace ios/TalkMateScreensShell.xcworkspace \
    --package TalkMateScreens --artifacts "$work/artifacts"

# Expo names the package after the build flavour, and lists its frameworks in ways that differ
# between versions. The app wants one fixed name that links everything, so it is written here.
built="$(find "$work/artifacts" -maxdepth 2 -type d -name xcframeworks | head -n 1)"
if [ -z "$built" ] || [ ! -d "$built/TalkMateScreens.xcframework" ]; then
    echo "The build did not produce TalkMateScreens.xcframework under $work/artifacts." >&2
    exit 1
fi
rm -rf "$work/package"
mkdir -p "$work/package"
mv "$built" "$work/package/xcframeworks"
rm -rf "$work/artifacts"
names=()
for framework in "$work"/package/xcframeworks/*.xcframework; do
    names+=("$(basename "$framework" .xcframework)")
done
{
    echo '// swift-tools-version:5.9'
    echo '// Written by Scripts/build-screens.sh. Do not edit.'
    echo 'import PackageDescription'
    echo
    echo 'let package = Package('
    echo '    name: "TalkMateScreens",'
    echo '    platforms: [.iOS("26.0")],'
    printf '    products: [.library(name: "TalkMateScreens", targets: ['
    printf '"%s", ' "${names[@]}" | sed 's/, $//'
    echo '])],'
    echo '    targets: ['
    for name in "${names[@]}"; do
        echo "        .binaryTarget(name: \"$name\", path: \"xcframeworks/$name.xcframework\"),"
    done
    echo '    ]'
    echo ')'
} > "$work/package/Package.swift"

# The runtime version the framework itself carries is the one phones will send. It has to be
# the one worked out above, or updates would be published for a runtime no phone asks for.
inside="$(find "$work/package/xcframeworks" -path '*ios-arm64/*' -name fingerprint -type f | head -n 1)"
if [ -n "$inside" ] && [ "$(cat "$inside")" != "$runtime" ]; then
    echo "The framework carries runtime $(cat "$inside"), but the sources give $runtime." >&2
    exit 1
fi
[ -n "$inside" ] || echo "Note: the framework carries no runtime version file."
# Whether this is the ordinary framework or prove-screens.sh's test one.
[ -n "${TALKMATE_SCREENS_UPDATES_URL:-}${TALKMATE_SCREENS_CERTIFICATE:-}" ] && echo test > "$work/package/.settings" || echo ordinary > "$work/package/.settings"

echo "$stamp" > "$work/stamp"
echo "$native_stamp" > "$work/native-stamp"
place
echo "$kind build, $((SECONDS - started)) s, runtime $runtime" | tee "$work/last-build.txt"
