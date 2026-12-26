#!/bin/bash
# Milestone 0's proof that React Native screens work inside TalkMate, run on a Mac (the CI
# runner or by hand). It builds the screens and the app, opens the proof page in a fresh
# iPhone simulator, and writes screenshots and a plain summary to a new folder:
#
#   Scripts/prove-screens.sh [folder]     a new dated folder is made inside it;
#                                         default: .build-support/screens-proof
#                                         With PROVE_SCREENS_ONLY="vocabulary/editor …" it
#                                         builds, pictures only those screens, and stops
#   Scripts/prove-screens.sh --cleanup    removes what a run that was stopped left behind
#
# On CI, PROVE_SCREENS_APP_ZIP=<file> keeps the app there, zipped, for other Macs to picture with
# shoot-screens.sh, and this run takes no pictures of the screens itself. It also leaves out what
# needs a quiet Mac that is used again: the second build, the comparison with a build without the
# screens, and putting the ordinary framework back. PROVE_SCREENS_MINUTES=<minutes> stops a run that
# takes longer, so that a build or a simulator that hangs still leaves its summary and logs. The
# summary ends with how long each part took. PROVE_SCREENS_SETTLE=<minutes> waits up to that long
# after a simulator has started, until the Mac has come to rest (screens-proof/settle.sh).
#
# One hosted Mac is too small for the whole run, so CI also splits it with PROVE_SCREENS_PART:
#   app      builds the app, keeps its zip, and stops
#   page     everything up to the updates: the build, the proof page and the update prompt
#   updates  only the updates, on a Mac of its own. It builds just the test framework, so
#            starting offline is not held against a start with updates off
#
# What it shows:
#   1. The proof page draws and reaches the app over the bridge (app.hello, app.ready),
#      in light and dark.
#   2. Numbers: build times, app size, time to draw, memory, launch to dictation prepared,
#      the last two also for the same commit built without the screens package.
#   3. The runtime version inside the built framework equals the one computed from the sources.
#   4. Every screen on an iPhone and an iPad, in light, dark and the largest text size, the Swift
#      and the React Native one side by side (Scripts/shoot-screens.sh; screens/index.html).
#   5. Offline: the page draws with the update server unreachable, on a fresh install and after
#      an update, with no added delay.
#   6. Updates against a small local server with a throwaway signing key: a new bundle shows on
#      the second launch, a changed picture arrives, an update is applied in the background,
#      a rollback returns to the built-in screens, and a bundle that fails at start is dropped.
#
# The test framework of 5 and 6 follows localhost with the throwaway key; the ordinary one is
# put back at the end. The simulator, the server and the key are removed on the way out,
# whatever happens. No tracked file is changed. It installs nothing on the Mac.
set -uo pipefail
start_dir="$PWD"
cd "$(dirname "$0")/.." || exit 1
ios="$PWD"
build_root="$ios/.build-support"
server="$ios/Scripts/screens-proof/server.mjs"
simulator_name="TalkMate screens proof"
baseline_project="$ios/TalkMateBaseline.xcodeproj"
app_zip="${PROVE_SCREENS_APP_ZIP:-}"
ready_seconds="${PROVE_SCREENS_SECONDS:-20}" # How long the proof page may take. Longer on CI.
limit_minutes="${PROVE_SCREENS_MINUTES:-}"   # How long the whole run may take. Only CI sets it.
settle_minutes="${PROVE_SCREENS_SETTLE:-}"   # How long to wait for a new simulator to come to rest. Only CI sets it.
part="${PROVE_SCREENS_PART:-}"               # Which part to run. Empty for the whole run.
case "$part" in "" | app | page | updates) ;; *) echo "PROVE_SCREENS_PART is app, page or updates, not $part" >&2; exit 1 ;; esac
case "$limit_minutes" in *[!0-9]*) echo "PROVE_SCREENS_MINUTES is a whole number of minutes, not $limit_minutes" >&2; exit 1 ;; esac
export EXPO_NO_TELEMETRY=1 CI=1

# What a run leaves if it is stopped before its own clean-up: simulators, the project copy for
# the baseline, and a test framework that must never be taken for the ordinary one.
remove_leftovers() {
    if command -v xcrun >/dev/null; then
        xcrun simctl list devices 2>/dev/null | sed -n "s/^ *$simulator_name (\\([0-9A-F-]*\\)).*/\\1/p" | while read -r stale; do
            xcrun simctl shutdown "$stale" >/dev/null 2>&1
            xcrun simctl delete "$stale" >/dev/null 2>&1
        done
    fi
    rm -rf "$baseline_project"
    if [ "$(cat "$build_root/screens/package/.settings" 2>/dev/null)" = test ]; then
        rm -rf "$build_root/screens/package" "$build_root/screens/stamp" "$ios/Packages/TalkMateScreens"
    fi
}
if [ "${1:-}" = "--cleanup" ]; then
    remove_leftovers
    exit 0
fi

# --- Tools -------------------------------------------------------------------------------
missing=()
for tool in xcodebuild xcrun node bun pod git shasum ditto; do
    command -v "$tool" >/dev/null || missing+=("$tool")
done
if [ ${#missing[@]} -gt 0 ]; then
    echo "prove-screens.sh needs these on this Mac, and does not install them: ${missing[*]}" >&2
    exit 1
fi
if ! xcrun simctl help >/dev/null 2>&1; then
    echo "prove-screens.sh needs the iOS simulator (xcrun simctl), which comes with Xcode." >&2
    exit 1
fi
choice="$(xcrun simctl list -j | node Scripts/pick-simulator.mjs "$(xcrun --sdk iphonesimulator --show-sdk-version)")" || exit 1
read -r sim_runtime sim_type _ sim_version <<<"$choice"

# --- Output and clean-up -----------------------------------------------------------------
# Always a new folder of its own, so nothing that was there before is touched.
base="${1:-$build_root/screens-proof}"
case "$base" in /*) ;; *) base="$start_dir/$base" ;; esac
out="$base/$(date +%Y%m%d-%H%M%S)-$$"
mkdir -p "$out" || exit 1
summary="$out/summary.txt"
# The throwaway signing key, the server's files, a copy of the screens to export from.
secrets="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/screens-proof.XXXXXX")" || exit 1
secrets="$(cd "$secrets" && pwd -P)"
device=""
server_pid=""
failures=0

grep_quiet() { grep "$@" >/dev/null; }   # `grep -q` can end a pipe early, which pipefail reports as a failure
say() { echo "$*" | tee -a "$summary"; }
pass() { say "PASS  $*"; }
fail() { say "FAIL  $*"; failures=$((failures + 1)); }
warn() { say "WARN  $*"; }
note() { say "      $*"; }

stop_server() {
    if [ -n "$server_pid" ]; then
        kill "$server_pid" 2>/dev/null
        wait "$server_pid" 2>/dev/null
        server_pid=""
    fi
}
# The logs are uploaded, so this Mac's user name and home folder are taken out of them.
scrub() {
    local file user
    user="$(id -un)"
    find "$out" -type f \( -name '*.log' -o -name '*.txt' \) | while read -r file; do
        sed -i '' -e "s|$HOME|~|g" -e "s|/Users/$user|~|g" -e "s|$user|user|g" "$file" 2>/dev/null
    done
}
# stage <what>: what the run does from here on. The summary ends with how long each part took,
# and a run that is stopped says in which part it was.
stage_name=""
stage_since=0
stage_times=""
stage() {
    [ -n "$stage_name" ] && stage_times="$stage_times$(printf '%7d s  %s' $((SECONDS - stage_since)) "$stage_name")"$'\n'
    stage_name="$1"
    stage_since=$SECONDS
    [ -n "$1" ] && echo "[$(date +%H:%M:%S)] $1"
    return 0
}
# What the time limit runs (screens-proof/time-limit.sh), once the command at hand has been ended.
over_time() {
    fail "Stopped after $limit_minutes minutes, while $stage_name. The logs beside this summary show how far that came."
    exit 124
}
watchdog=""
cleanup() {
    [ -n "$watchdog" ] && kill "$watchdog" 2>/dev/null
    stage ""
    if [ -n "$stage_times" ]; then
        say ""
        say "Time taken"
        printf '%s' "$stage_times" | tee -a "$summary"
    fi
    stop_server
    if [ -n "$device" ]; then
        xcrun simctl shutdown "$device" >/dev/null 2>&1
        xcrun simctl delete "$device" >/dev/null 2>&1
    fi
    rm -rf "$secrets"
    remove_leftovers
    scrub
}
trap cleanup EXIT
trap 'exit 130' INT TERM
if [ -n "$limit_minutes" ]; then
    trap over_time USR1
    # It holds none of this run's output, so nothing waits for it.
    Scripts/screens-proof/time-limit.sh $$ $((limit_minutes * 60)) </dev/null >/dev/null 2>&1 &
    watchdog=$!
fi

say "TalkMate screens proof"
say "commit $(git rev-parse --short HEAD 2>/dev/null) on $(sw_vers -productName) $(sw_vers -productVersion), $(xcodebuild -version | xargs), iOS $sim_version simulator"
say "$(sysctl -n hw.ncpu) processors, $(($(sysctl -n hw.memsize) / 1073741824)) GB of memory, $(df -Pk "$ios" | awk 'NR == 2 { print int($4 / 1048576) }') GB of disk free"
say ""

# --- Helpers -----------------------------------------------------------------------------
bundle_id=""
ordinary_ms=""
first_ms=""
app="$build_root/ScreensProofBuild/Debug-iphonesimulator/TalkMate.app"
baseline_app="$build_root/ScreensBaselineBuild/Debug-iphonesimulator/TalkMate.app"

build_app() { # builds the simulator app with whatever framework is in Packages/TalkMateScreens
    xcodebuild -project TalkMate.xcodeproj -target TalkMate -configuration Debug -sdk iphonesimulator ARCHS=arm64 \
        SYMROOT="$build_root/ScreensProofBuild" OBJROOT="$build_root/ScreensProofIntermediates" \
        CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO build >"$out/xcodebuild-$1.log" 2>&1
}
# The same commit without the screens: a copy of the project that does not link the package.
# SCREENS_BASELINE leaves out the few lines of ScreenHost.swift that need it. Only for
# comparing size and launch.
build_baseline() {
    rm -rf "$baseline_project"
    cp -R TalkMate.xcodeproj "$baseline_project" || return 1
    sed -i '' -e 's/, "5C2EE500000000000000PK0[123]"//g' \
        -e 's/"SWIFT_ACTIVE_COMPILATION_CONDITIONS" = "DEBUG";/"SWIFT_ACTIVE_COMPILATION_CONDITIONS" = "DEBUG SCREENS_BASELINE";/' \
        "$baseline_project/project.pbxproj" || return 1
    # Each of the three is still defined once, and no longer used anywhere.
    [ "$(grep -c '5C2EE500000000000000PK0[123]' "$baseline_project/project.pbxproj")" = 3 ] || return 1
    xcodebuild -project "$baseline_project" -target TalkMate -configuration Debug -sdk iphonesimulator ARCHS=arm64 \
        SYMROOT="$build_root/ScreensBaselineBuild" OBJROOT="$build_root/ScreensBaselineIntermediates" \
        SCREENS_LDFLAGS= \
        CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO build >"$out/xcodebuild-baseline.log" 2>&1
    local result=$?
    rm -rf "$baseline_project"
    return $result
}
# Where the app keeps what it notes. simctl is asked once after each launch, and not at every
# look: each question is a process, on a Mac whose simulator leaves it few to spare.
container=""
find_container() { [ -n "$container" ] || container="$(xcrun simctl get_app_container "$device" "$bundle_id" data 2>/dev/null)"; }
proof_log() { echo "$container/tmp/screens-proof.log"; }
lines() { [ -n "$container" ] && cat "$(proof_log)" 2>/dev/null; }
terminate() { xcrun simctl terminate "$device" "$bundle_id" >/dev/null 2>&1; sleep 1; }
boot() {
    xcrun simctl boot "$device" >>"$out/simctl.log" 2>&1
    xcrun simctl bootstatus "$device" -b >>"$out/simctl.log" 2>&1
    [ -n "$settle_minutes" ] && Scripts/screens-proof/settle.sh "$settle_minutes" >>"$out/simctl.log" 2>&1
}
# launch <arguments>: a cold start. Sets `pid`.
launch() {
    terminate
    container=""   # another one after the app is installed again
    pid="$(xcrun simctl launch "$device" "$bundle_id" "$@" 2>>"$out/simctl.log" | sed 's/.*: //')"
}
# wait_line <seconds> <pid> <text>: waits for a line of that process holding the text. Sets `line`.
wait_line() {
    local deadline=$((SECONDS + $1))
    while [ $SECONDS -le "$deadline" ]; do
        find_container
        line="$(lines | grep "^pid=$2 " | grep -- "$3" | tail -n 1)"
        [ -n "$line" ] && return 0
        sleep 0.5
    done
    return 1
}
field() { echo "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -n 1; }
median() { echo "$1" | tr ' ' '\n' | grep . | sort -n | awk '{ all[NR] = $1 } END { if (NR) print all[int((NR + 1) / 2)] }'; }
# open_page: cold start of the proof page; waits for app.ready.
# Sets `ready_ms`, `memory`, `label`, `embedded`, `update_id`, `path`.
open_page() {
    launch -screenProof
    if ! wait_line "$ready_seconds" "$pid" "ready surface=proof"; then
        ready_ms=""; label=""; embedded=""; path=""
        return 1
    fi
    ready_ms="$(field "$line" ms)"
    memory="$(field "$line" memoryMB)"
    wait_line 5 "$pid" "report label=" || true
    label="$(field "$line" label)"
    embedded="$(field "$line" embedded)"
    update_id="$(field "$line" updateId)"
    # Whether the framework gave its real view at once, or a placeholder that it replaced.
    if wait_line 1 "$pid" "replacedBy="; then
        path="placeholder first, then $(field "$line" replacedBy)"
    elif wait_line 1 "$pid" "firstView="; then
        path="real view at once ($(field "$line" firstView))"
    else
        path="unknown"
    fi
    return 0
}
# time_launches <app>: installs it, and times two ordinary launches to dictation prepared. The
# launch before them is the slow first one after installing, and does not count.
# Adds to `times` and `shown` (when the first screen appeared) and sets `prepared_memory`.
time_launches() {
    xcrun simctl uninstall "$device" "$bundle_id" >>"$out/simctl.log" 2>&1
    xcrun simctl install "$device" "$1" >>"$out/simctl.log" 2>&1 || return 1
    local each
    for each in first 1 2; do
        launch -launchTiming -onboardingComplete YES
        wait_line 60 "$pid" "prepared" || return 1
        [ "$each" = first ] || times="$times $(field "$line" ms)"
        [ "$each" = first ] || shown="$shown $(field "$(lines | grep "pid=$pid .* shown" | tail -n 1)" ms)"
        prepared_memory="$(field "$line" memoryMB)"
    done
    terminate
}
shot() { sleep 1; xcrun simctl io "$device" screenshot "$out/$1.png" >/dev/null 2>&1; }
requests() { cat "$secrets/store/requests.log" 2>/dev/null; }
# wait_request <seconds> <text> [count]: waits until the server has logged the text that many times.
wait_request() {
    local deadline=$((SECONDS + $1))
    while [ $SECONDS -le "$deadline" ]; do
        [ "$(requests | grep -c -- "$2")" -ge "${3:-1}" ] && return 0
        sleep 0.2
    done
    return 1
}
start_server() {
    node "$server" serve --store "$secrets/store" --port "$port" &
    server_pid=$!
    wait_request 10 "listening" "$((listens + 1))" || fail "The local update server did not start"
    listens=$((listens + 1))
}
# export_update <label> [crash]: exports the screens with that label, for `publish` later. All of
# them are exported before the simulator starts: beside a started one on a hosted Mac, bundling
# that takes half a minute has taken nineteen.
export_update() {
    (cd "$secrets/AppScreens" && EXPO_PUBLIC_PROOF_LABEL="$1" EXPO_PUBLIC_PROOF_CRASH="${2:-0}" \
        npx expo export --platform ios --output-dir "$secrets/export-$1" >>"$out/export.log" 2>&1) && return 0
    rm -rf "$secrets/export-$1"
    fail "expo export failed for $1 (export.log)"
}
# publish <label>: makes the screens exported with that label the current update.
# Sets `published`, `published_id`, `published_bundle`.
publish() {
    [ -d "$secrets/export-$1" ] || return 1
    published="$(node "$server" publish --store "$secrets/store" --export "$secrets/export-$1" --runtime "$runtime" \
        --key "$secrets/keys/private-key.pem" --url "http://localhost:$port")" || { fail "Publishing $1 failed"; return 1; }
    published_id="$(node -p 'JSON.parse(process.argv[1]).id' "$published")"
    published_bundle="$(node -p 'JSON.parse(process.argv[1]).bundle' "$published")"
}
# The phone downloads a new update during a launch and uses it from the next one.
download_then_relaunch() { # <what>
    open_page || note "The page did not draw on the launch that downloads $1"
    wait_request 30 "asset $published_bundle 200" || note "The app did not fetch the bundle of $1 within 30 s"
    sleep 3
    open_page
}
# The runtime version the built framework carries: the one the app will send.
framework_runtime() {
    local inside
    inside="$(find Packages/TalkMateScreens/xcframeworks -path '*ios-arm64/*' -name fingerprint -type f 2>/dev/null | head -n 1)"
    [ -n "$inside" ] && cat "$inside"
}
sources_runtime() {
    (cd AppScreens && npx expo-updates runtimeversion:resolve --platform ios | node -p 'JSON.parse(require("fs").readFileSync(0, "utf8")).runtimeVersion')
}

# Says how the run went, and is its result.
verdict() {
    say ""
    if [ "$failures" -eq 0 ]; then say "All checks passed."; else say "$failures check(s) failed."; fi
    [ "$failures" -eq 0 ]
}

remove_leftovers

# --- 1. The ordinary framework ------------------------------------------------------------
unset TALKMATE_SCREENS_UPDATES TALKMATE_SCREENS_UPDATES_URL TALKMATE_SCREENS_CERTIFICATE EXPO_PUBLIC_PROOF_LABEL EXPO_PUBLIC_PROOF_CRASH
if [ "$part" != updates ]; then
    say "1. Build"
    stage "building the screens"
    if Scripts/build-screens.sh >"$out/build-screens.log" 2>&1; then
        pass "build-screens.sh: $(tail -n 1 "$out/build-screens.log")"
    else
        fail "build-screens.sh failed (build-screens.log)"
        exit 1
    fi
    if [ -z "$app_zip" ]; then
        rm -f "$build_root/screens/stamp"   # as after a change in the JavaScript only
        if Scripts/build-screens.sh >"$out/build-screens-again.log" 2>&1; then
            note "again, as after a JavaScript change: $(tail -n 1 "$out/build-screens-again.log")"
        else
            fail "A second build-screens.sh failed (build-screens-again.log)"
        fi
    fi
    note "updates: off in the ordinary community build"

    computed="$(sources_runtime)"
    carried="$(framework_runtime)"
    if [ -n "$carried" ] && [ "$carried" = "$computed" ]; then
        pass "Runtime version in the framework equals the one from the sources: $carried"
        note "Compare with Linux for the same commit: cd ios/AppScreens && bun install --frozen-lockfile && npx expo-updates runtimeversion:resolve --platform ios"
    elif [ -n "$carried" ]; then
        fail "Runtime version differs: framework $carried, sources $computed"
    else
        warn "The ordinary framework carries no runtime version file (sources say $computed). The test framework below is checked too."
    fi
    note "Frameworks in the package: $(find Packages/TalkMateScreens/xcframeworks -maxdepth 1 -name '*.xcframework' -exec basename {} .xcframework \; | sort | xargs)"

    stage "building the app"
    if build_app ordinary; then
        pass "The app builds for the simulator with the screens package"
    else
        fail "The app did not build (xcodebuild-ordinary.log)"
        exit 1
    fi
    bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
    if [ -n "$app_zip" ]; then
        ditto -c -k --keepParent "$app" "$app_zip" || { fail "Could not keep the app for the pictures"; exit 1; }
        [ -n "${PROVE_SCREENS_ONLY:-}" ] && exit 0
    fi
    [ "$part" = app ] && exit "$failures"
    if [ -n "${PROVE_SCREENS_ONLY:-}" ]; then
        stage "picturing $PROVE_SCREENS_ONLY"
        if SHOOT_SCREENS_ROUTES="$PROVE_SCREENS_ONLY" Scripts/shoot-screens.sh "$app" "$out/screens" 2>&1 | tee "$out/screens.log"; then
            pass "$PROVE_SCREENS_ONLY"
        else
            fail "$PROVE_SCREENS_ONLY"
        fi
        exit "$failures"
    fi
    stage "checking what the app links"
    if Scripts/check-keyboard-clean.sh "$app" >>"$out/keyboard.log" 2>&1; then
        pass "$(tail -n 1 "$out/keyboard.log")"
    else
        fail "Keyboard check: $(tail -n 2 "$out/keyboard.log" | xargs)"
    fi
    # The frameworks are linked delayed, so that what they do when loaded waits for the first screen.
    not_delayed=""
    for file in "$app/TalkMate" "$app"/*.dylib; do
        [ -f "$file" ] || continue
        otool -l "$file" | grep -A 8 'cmd LC_LOAD.*DYLIB' >>"$out/linking.log"
        for name in $(otool -L "$file" | sed -n 's|.*/Frameworks/\([A-Za-z]*\)\.framework.*|\1|p; s|.*@rpath/\([A-Za-z]*\)\.framework.*|\1|p' | sort -u); do
            [ "$name" = llama ] && continue
            [ -d "Packages/TalkMateScreens/xcframeworks/$name.xcframework" ] || continue
            otool -l "$file" | grep -A 8 "name .*/$name.framework" | grep_quiet "delay-init" || not_delayed="$not_delayed $name"
        done
    done
    if [ -z "$not_delayed" ]; then pass "The app links the screens' frameworks delayed"; else fail "Linked for launch, not delayed:$not_delayed (linking.log)"; fi
    have_baseline=""
    if [ -n "$app_zip" ]; then
        note "No comparison with a build without the screens package on this Mac"
    elif stage "building the app without the screens" && build_baseline; then
        have_baseline=1
        note "Baseline built: the same commit without the screens package"
    else
        warn "NO BASELINE: the build without the screens package failed (xcodebuild-baseline.log). The numbers below have nothing to compare with."
    fi

    say ""
    say "2. Size (simulator build, arm64, unsigned)"
    stage "weighing the app"
    weigh() { # <what> <app>
        note "$1: TalkMate.app $(du -sm "$2" | cut -f 1) MB, of which Frameworks $(du -sm "$2/Frameworks" 2>/dev/null | cut -f 1) MB"
        ditto -c -k --keepParent "$2" "$secrets/app.zip" && note "$1, zipped (about what a download weighs): $(du -sm "$secrets/app.zip" | cut -f 1) MB"
        rm -f "$secrets/app.zip"
    }
    weigh "with the screens" "$app"
    [ -n "$have_baseline" ] && weigh "without (baseline)" "$baseline_app"
    for framework in "$app"/Frameworks/*.framework; do
        note "  $(basename "$framework"): $(du -sk "$framework" | cut -f 1) KB"
    done
    device_app="$build_root/TargetBuild/Debug-iphoneos/TalkMate.app"
    [ -d "$device_app/Frameworks" ] && note "iPhone build from check.sh: TalkMate.app $(du -sm "$device_app" | cut -f 1) MB, Frameworks $(du -sm "$device_app/Frameworks" | cut -f 1) MB"

    # --- 2. The page in a simulator -----------------------------------------------------------
    say ""
    say "3. The proof page"
    stage "starting the simulator"
    device="$(xcrun simctl create "$simulator_name" "$sim_type" "$sim_runtime")" || { fail "Could not create a simulator"; exit 1; }
    boot
    xcrun simctl install "$device" "$app" >>"$out/simctl.log" 2>&1 || { fail "Could not install the app"; exit 1; }

    stage "opening the proof page"
    xcrun simctl ui "$device" appearance light >/dev/null 2>&1
    if open_page; then
        first_ms="$ready_ms"
        pass "First launch after install: app.ready $ready_ms ms after the process started, $memory MB"
        note "How the view arrived: $path"
        wait_line 1 "$pid" "jsError" && fail "The page reported an error: $line"
        shot proof-light
        xcrun simctl ui "$device" appearance dark >/dev/null 2>&1
        shot proof-dark
        xcrun simctl ui "$device" appearance light >/dev/null 2>&1
        note "Screenshots: proof-light.png, proof-dark.png. The version line on them is the answer to app.hello."
        times=""
        for _ in 1 2 3; do open_page && times="$times $ready_ms"; done
        note "Three more cold starts, ms to app.ready:$times"
        ordinary_ms="$(median "$times")"
        note "Bundle shown: label=$label embedded=$embedded"
    else
        fail "The proof page did not reach app.ready within $ready_seconds s"
        shot proof-failed
        note "Proof log: $(lines | tail -n 5 | xargs)"
    fi

    if [ -z "$app_zip" ]; then
        # Launch to dictation prepared, in the ordinary app, with and without the screens package. The
        # two take turns, so whatever else this Mac is doing slows both alike.
        stage "timing ordinary launches"
        with_times=""
        without_times=""
        with_shown=""
        without_shown=""
        # The builds above and a new simulator keep the Mac busy for a while. Up to five minutes of quiet first.
        busy() { [ "$(sysctl -n vm.loadavg | awk '{ print int($2) }')" -ge $(($(sysctl -n hw.ncpu) / 2)) ]; }
        for _ in $(seq 60); do busy || break; sleep 5; done
        note "Load on this Mac before timing: $(uptime | sed 's/.*averages*: //')"
        for _ in 1 2 3; do
            times="$with_times" shown="$with_shown"
            if time_launches "$app"; then with_times="$times" with_shown="$shown"; with_memory="$prepared_memory"; else with_times=""; break; fi
            [ -n "$have_baseline" ] || continue
            times="$without_times" shown="$without_shown"
            if time_launches "$baseline_app"; then without_times="$times" without_shown="$shown"; without_memory="$prepared_memory"; else without_times=""; break; fi
        done
        note "Load after timing: $(uptime | sed 's/.*averages*: //')"
        if [ -n "$with_times" ]; then
            note "Ordinary launch with the screens package: $(median "$with_times") ms ($with_times ), $with_memory MB. It includes starting the screens."
        else
            note "Ordinary launch: DictationCoordinator.prepare() did not finish within 60 s on this simulator"
        fi
        if [ -n "$with_times" ] && [ -n "$without_times" ]; then
            note "Ordinary launch without it (baseline): $(median "$without_times") ms ($without_times ), $without_memory MB"
            note "Of which until the first screen shows: $(median "$with_shown") ms ($with_shown ) with, $(median "$without_shown") ms ($without_shown ) without"
            note "Difference the package makes to launch: $(($(median "$with_times") - $(median "$without_times"))) ms"
        else
            warn "NO BASELINE for launch time: there is nothing to compare the launch above with."
        fi
    fi

    # The update prompt, from a made-up answer that a newer version is live.
    stage "picturing the update prompt"
    live="$(printf '{"version":"99.0","minimumOsVersion":"26.0","urgent":false}' | xxd -p | tr -d '\n')"
    xcrun simctl uninstall "$device" "$bundle_id" >>"$out/simctl.log" 2>&1
    xcrun simctl install "$device" "$app" >>"$out/simctl.log" 2>&1
    for appearance in light dark; do
        xcrun simctl ui "$device" appearance $appearance >/dev/null 2>&1
        launch -onboardingComplete YES -updatePrompt.live "<$live>"
        sleep 6
        shot "update-prompt-$appearance"
    done
    xcrun simctl ui "$device" appearance light >/dev/null 2>&1
    note "Screenshots: update-prompt-light.png, update-prompt-dark.png"
    terminate

    # Every screen on an iPhone and an iPad, from the same app, on simulators of its own.
    say ""
    say "4. The screens, Swift and React Native side by side"
    if [ -n "$app_zip" ]; then
        note "Taken on other Macs, from this app"
    elif stage "picturing every screen" && Scripts/shoot-screens.sh "$app" "$out/screens" >"$out/shoot-screens.log" 2>&1; then
        pass "$(tail -n 1 "$out/shoot-screens.log" | sed "s|$out/||")"
    else
        fail "Picturing the screens failed (shoot-screens.log): $(cat "$out"/screens/*-failures.txt 2>/dev/null | head -n 5 | xargs)"
    fi
    grep -h "app.ready\|caret" "$out"/screens/*-times.txt 2>/dev/null | while read -r each; do note "$each"; done
    # Both comparisons with the baseline are done, and the rest needs the room.
    rm -rf "$build_root/ScreensBaselineBuild" "$build_root/ScreensBaselineIntermediates"
    [ "$part" = page ] && { verdict; exit; }
fi

# --- 3. Updates and offline ---------------------------------------------------------------
say ""
say "5. Offline and updates (test framework: local server, throwaway key)"
(cd AppScreens && npx expo-updates codesigning:generate --key-output-directory "$secrets/keys" \
    --certificate-output-directory "$secrets/keys" --certificate-validity-duration-years 1 \
    --certificate-common-name "TalkMate screens proof" >/dev/null 2>&1) || { fail "Could not make a throwaway signing key"; exit 1; }
port="$(node -e 'const s=require("net").createServer().listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')"
listens=0
export TALKMATE_SCREENS_UPDATES_URL="http://localhost:$port/manifest"
export TALKMATE_SCREENS_CERTIFICATE="$secrets/keys/certificate.pem"
# A started simulator holds memory and processors that the build and the exports need, and a
# hosted Mac has little of either. It is started again for the checks below.
stage "building the test framework and app"
[ -n "$device" ] && xcrun simctl shutdown "$device" >>"$out/simctl.log" 2>&1
if Scripts/build-screens.sh >"$out/build-screens-test.log" 2>&1 && build_app test; then
    pass "Test framework and app built: $(tail -n 1 "$out/build-screens-test.log")"
else
    fail "The test framework or app did not build (build-screens-test.log, xcodebuild-test.log)"
    exit 1
fi
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
runtime="$(framework_runtime)"
if [ -z "$runtime" ]; then
    fail "The test framework carries no runtime version file, so the app cannot ask for updates"
    exit 1
fi
[ "$runtime" = "$(sources_runtime)" ] && pass "Test framework: runtime version equals the one from the sources ($runtime)" \
    || fail "Test framework: runtime version $runtime differs from the sources"

# Updates are exported from a copy of the screens, so the picture can change without touching the checkout.
stage "copying the screens to export updates from"
mkdir -p "$secrets/AppScreens"
(cd AppScreens && find . -mindepth 1 -maxdepth 1 -not -name node_modules -not -name ios -not -name .expo -not -name dist \
    -exec cp -R {} "$secrets/AppScreens/" \;)
(cd "$secrets/AppScreens" && bun install --frozen-lockfile >>"$out/export.log" 2>&1) || { fail "Could not install packages in the copy of the screens (export.log)"; exit 1; }

stage "exporting the updates"
# The first comes with a changed picture. The app must not have the picture already, or it rightly
# fetches nothing: a line after the end of a JPEG changes the file and not what it shows.
picture="$secrets/AppScreens/assets/proof.jpg"
{ cat "$ios/Resources/Backdrops/backdrop-notes.jpg"; echo "update-a"; } >"$picture"
export_update update-a
picture_hash="$(node -p 'require("crypto").createHash("sha256").update(require("fs").readFileSync(process.argv[1])).digest("base64url")' "$picture")"
cp "$ios/AppScreens/assets/proof.jpg" "$picture"
export_update update-b
export_update update-crash 1

stage "starting the simulator"
if [ -z "$device" ]; then
    device="$(xcrun simctl create "$simulator_name" "$sim_type" "$sim_runtime")" || { fail "Could not create a simulator"; exit 1; }
fi
boot
xcrun simctl uninstall "$device" "$bundle_id" >>"$out/simctl.log" 2>&1
xcrun simctl install "$device" "$app" >>"$out/simctl.log" 2>&1

# Offline must add no delay. Up to this many ms over the ordinary start is taken as none; over
# the first it is pointed out, over the second it fails.
soft=1500
hard=5000
no_delay() { # <what> <ms>
    if [ -z "$ordinary_ms" ]; then warn "$1: app.ready in $2 ms; there is no time with updates off to compare with"
    elif [ "$2" -le $((ordinary_ms + soft)) ]; then pass "$1: app.ready in $2 ms, against $ordinary_ms ms with updates off"
    elif [ "$2" -le $((ordinary_ms + hard)) ]; then warn "$1: app.ready in $2 ms, against $ordinary_ms ms with updates off: $(($2 - ordinary_ms)) ms slower"
    else fail "$1: app.ready took $2 ms, against $ordinary_ms ms with updates off"; fi
}

# Offline on a fresh install: nothing listens on the update address.
stage "opening the page offline, on a fresh install"
if open_page && [ "$label" = embedded ]; then
    note "Fresh install, update server unreachable: first launch $ready_ms ms (first launch after install with updates off: ${first_ms:-?} ms)"
    note "How the view arrived with updates on: $path"
    times=""
    for _ in 1 2 3; do open_page && times="$times $ready_ms"; done
    note "Three more cold starts, ms:$times"
    no_delay "Offline, fresh install" "$(median "$times $ready_ms")"
    shot offline-fresh-install
else
    fail "Offline, fresh install: the page did not draw the built-in screens (label=${label:-none})"
    shot offline-fresh-install-failed
fi

start_server
if open_page && [ "$label" = embedded ] && wait_request 20 "manifest runtime=$runtime .*204 no pointer"; then
    pass "Server up, nothing published: built-in screens, and the app asked for runtime $runtime"
else
    fail "Server up, nothing published: expected the built-in screens and one request (label=${label:-none}; $(requests | tail -n 1))"
fi

# A new bundle, with a changed picture.
stage "rehearsing an update, and offline after it"
if publish update-a; then
    download_then_relaunch update-a
    if [ "$label" = update-a ] && [ "$embedded" = false ]; then
        pass "A new bundle shows on the second launch (update $update_id)"
        note "How the view arrived when running an update: $path"
        shot update-a
        if requests | grep_quiet "asset $picture_hash 200"; then pass "The changed picture was fetched (update-a.png shows it)"; else fail "The changed picture was not fetched"; fi
    else
        fail "A new bundle did not show on the second launch (label=${label:-none} embedded=${embedded:-?})"
    fi

    # Offline after an update.
    stop_server
    times=""
    for _ in 1 2 3; do open_page && times="$times $ready_ms"; done
    if [ "$label" = update-a ] && [ -n "$(median "$times")" ]; then
        note "Update applied, then server stopped: three cold starts, ms:$times"
        no_delay "Offline, after an update" "$(median "$times")"
    else
        fail "Offline, after an update: the page did not draw the update (label=${label:-none})"
    fi
    start_server
fi

stage "rehearsing a second update"
# A second update replaces the first. It is used from the next cold start: `reloadAsync` leaves a
# brownfield page blank (expo-updates 58.0.25), so the app never swaps screens while it runs.
if publish update-b; then
    download_then_relaunch update-b
    if [ "$label" = update-b ]; then pass "A second update replaces the first on the next cold start"; else fail "After a cold start the app shows label=${label:-none}, not update-b"; fi
fi

# Rollback to the built-in screens.
stage "rehearsing a rollback"
if node "$server" rollback --store "$secrets/store" --runtime "$runtime" --key "$secrets/keys/private-key.pem" >/dev/null; then
    open_page
    wait_request 20 "200 directive" || note "The app did not ask for the rollback within 20 s"
    sleep 3
    open_page
    if [ "$label" = embedded ] && [ "$embedded" = true ]; then
        pass "Rollback: the built-in screens are back on the second launch"
        shot rollback
    else
        fail "Rollback: the app shows label=${label:-none} embedded=${embedded:-?}"
    fi
fi

# A bundle that fails at start.
stage "rehearsing a bundle that fails at start"
if publish update-crash; then
    open_page
    wait_request 30 "asset $published_bundle 200" || note "The app did not fetch the failing bundle within 30 s"
    sleep 3
    launches=0
    recovered=""
    while [ $launches -lt 3 ] && [ -z "$recovered" ]; do
        launches=$((launches + 1))
        if open_page; then recovered="$label"; else shot "failing-bundle-launch-$launches"; fi
    done
    if [ "$recovered" = embedded ]; then
        pass "A bundle that fails at start is dropped: the built-in screens drew on launch $launches after it was downloaded"
        note "A launch count above 1 means the page did not draw, or the app closed, before it fell back."
        if requests | grep_quiet "failed=.*$published_id"; then note "The app told the server which update failed"; else note "The app has not yet told the server which update failed"; fi
    else
        fail "After a bundle that fails at start the app shows label=${recovered:-nothing} in $launches launches"
    fi
fi
find_container
cp "$(proof_log)" "$out/screens-proof.log" 2>/dev/null
cp "$secrets/store/requests.log" "$out/update-requests.log" 2>/dev/null
stop_server

# --- 4. Put the ordinary framework back ---------------------------------------------------
say ""
unset TALKMATE_SCREENS_UPDATES_URL TALKMATE_SCREENS_CERTIFICATE
if [ -n "$app_zip$part" ]; then
    note "The ordinary framework is not put back on this Mac"
elif stage "putting the ordinary framework back" && Scripts/build-screens.sh >"$out/build-screens-restore.log" 2>&1; then
    note "The ordinary framework is back: $(tail -n 1 "$out/build-screens-restore.log")"
else
    fail "Could not rebuild the ordinary framework (build-screens-restore.log). Run Scripts/build-screens.sh before building the app."
fi

verdict
