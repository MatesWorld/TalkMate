#!/bin/bash
# Takes pictures of TalkMate's screens in the simulator, the Swift ones and the React Native
# ones side by side: on an iPhone and an iPad, in light, in dark and at the largest text size.
# Open index.html in the folder to compare them.
#
#   Scripts/shoot-screens.sh <TalkMate.app built for the simulator> <folder>
#   Scripts/shoot-screens.sh --page <folder>     only writes index.html, for the pictures in the
#                                                folder: CI takes them on several Macs
#
# prove-screens.sh runs it with the app it has just built. Nothing is built here: each device
# is started once, and each screen is launched and pictured three times. Both devices run at
# once, or only the one that SHOOT_SCREENS_DEVICES names (iphone or ipad): CI gives each its own Mac.
#
# The screens are the routes in screens-proof/routes.txt, or those in SHOOT_SCREENS_ROUTES. Each is pictured as:
#   swift           the Swift screen (tabs only: Swift has no routes below a tab)
#   react           the React Native screen, with the same real data as the Swift one
#   react-fixtures  the React Native screen, answered from contract/examples.json
# The run fails when a screen has not opened within a minute, with what the app noted until then,
# when it reports an error, and when an editor's field cannot be seen. A minute, because two new
# simulators make each other slow, and a screen that opens late is still pictured:
# prove-screens.sh measures speed on its own. SHOOT_SCREENS_SECONDS changes the minute.
# SHOOT_SCREENS_MINUTES=<minutes> stops a run that takes longer, and it fails with the pictures
# taken by then: CI sets it, so that a simulator that hangs does not cost the job all of them.
# SHOOT_SCREENS_SETTLE=<minutes> waits up to that long after a simulator has started and after
# each change to dark or to the largest text, until the Mac has come to rest
# (screens-proof/settle.sh). The simulators are removed on the way out. It
# installs nothing on the Mac.
set -uo pipefail
app="${1:?Usage: shoot-screens.sh <TalkMate.app> <folder>}"
out="${2:?Usage: shoot-screens.sh <TalkMate.app> <folder>}"
routes_file="$(cd "$(dirname "$0")" && pwd)/screens-proof/routes.txt"

# One page that puts the three kinds of each screen beside each other.
write_page() {
    local name route look kind picture
    echo '<!doctype html><meta charset="utf-8"><title>TalkMate screens</title>'
    echo '<style>body{font:14px -apple-system,sans-serif;margin:24px;background:#f5f5f5;color:#1c1c1c}'
    echo 'table{border-collapse:collapse;margin-bottom:32px}td,th{padding:8px;vertical-align:top;text-align:left}'
    echo 'img{width:300px;border:1px solid #ccc;display:block}.ipad img{width:420px}</style>'
    for name in $devices; do
        echo "<h1>$name</h1><table class=\"$name\"><tr><th></th><th>Swift</th><th>React Native</th><th>React Native, example data</th></tr>"
        for route in $routes; do
            for look in light dark largest; do
                echo "<tr><th>$route<br>$look</th>"
                for kind in swift react react-fixtures; do
                    picture="$name/$(echo "$route" | tr '/' '-')-$kind-$look.png"
                    if [ -f "$out/$picture" ]; then echo "<td><img src=\"$picture\" alt=\"$route, $kind, $look\"></td>"; else echo '<td></td>'; fi
                done
                echo '</tr>'
            done
        done
        echo '</table>'
    done
}
if [ "$app" = --page ]; then
    devices="iphone ipad"
    routes="${SHOOT_SCREENS_ROUTES:-$(grep -v '^ *#' "$routes_file" | grep .)}"
    write_page >"$out/index.html"
    exit
fi
# The name prove-screens.sh removes leftovers by.
simulator_name="TalkMate screens proof"

[ -f "$app/Info.plist" ] || { echo "No app at $app" >&2; exit 1; }
for tool in xcrun node; do
    command -v "$tool" >/dev/null || { echo "shoot-screens.sh needs $tool on this Mac, and does not install it." >&2; exit 1; }
done
mkdir -p "$out" || exit 1
out="$(cd "$out" && pwd -P)"
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
routes="${SHOOT_SCREENS_ROUTES:-$(grep -v '^ *#' "$routes_file" | grep .)}"
[ -n "$routes" ] || { echo "No routes in $routes_file" >&2; exit 1; }
devices="${SHOOT_SCREENS_DEVICES:-iphone ipad}"
case "$devices" in iphone | ipad | "iphone ipad") ;; *) echo "SHOOT_SCREENS_DEVICES is iphone or ipad, not $devices" >&2; exit 1 ;; esac
limit_minutes="${SHOOT_SCREENS_MINUTES:-}"
settle_minutes="${SHOOT_SCREENS_SETTLE:-}"
case "$limit_minutes" in *[!0-9]*) echo "SHOOT_SCREENS_MINUTES is a whole number of minutes, not $limit_minutes" >&2; exit 1 ;; esac

choice="$(xcrun simctl list -j | node "$(dirname "$0")/pick-simulator.mjs" "$(xcrun --sdk iphonesimulator --show-sdk-version)")" || exit 1
read -r sim_runtime phone_type pad_type _ <<<"$choice"

# The pictures and logs are uploaded, so this Mac's user name and home folder are taken out.
scrub() {
    local file user
    user="$(id -un)"
    find "$out" -type f \( -name '*.log' -o -name '*.txt' -o -name '*.html' \) | while read -r file; do
        sed -i '' -e "s|$HOME|~|g" -e "s|/Users/$user|~|g" -e "s|$user|user|g" "$file" 2>/dev/null
    done
}
# brief <seconds> <command>: ends the command if it takes longer. On a Mac that is too busy,
# simctl can wait for its simulator without end, and the time limit is no longer running.
brief() {
    local seconds="$1" command timer
    shift
    "$@" &
    command=$!
    (sleep "$seconds"; kill -KILL "$command") </dev/null >/dev/null 2>&1 &
    timer=$!
    wait "$command" 2>/dev/null
    kill "$timer" 2>/dev/null
}
watchdog=""
cleanup() {
    local device
    [ -n "$watchdog" ] && kill "$watchdog" 2>/dev/null
    for device in $(cat "$out/.devices" 2>/dev/null); do
        brief 60 xcrun simctl shutdown "$device" >/dev/null 2>&1
        brief 60 xcrun simctl delete "$device" >/dev/null 2>&1
    done
    rm -f "$out/.devices"
    scrub
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# "No newer version is live", so the Update available prompt never covers a picture.
no_update="$(printf '{"version":"0.0","minimumOsVersion":"26.0","urgent":false}' | xxd -p | tr -d '\n')"

open_seconds="${SHOOT_SCREENS_SECONDS:-60}" # Longer on CI, whose Macs are slower.

# shoot_device <iphone|ipad> <device type>: every route in every kind, on one simulator.
# Failures go to <folder>/<name>-failures.txt, one a line.
shoot_device() {
    local name="$1" type="$2" device folder pid line route tab kind look file deadline container
    folder="$out/$name"
    mkdir -p "$folder"
    device="$(xcrun simctl create "$simulator_name" "$type" "$sim_runtime")" || { echo "Could not create the $name simulator" >>"$out/$name-failures.txt"; return; }
    echo "$device" >>"$out/.devices"
    {
        xcrun simctl boot "$device"
        xcrun simctl bootstatus "$device" -b
        xcrun simctl install "$device" "$app"
        # The same clock, signal and battery in every picture.
        xcrun simctl status_bar "$device" override --time "9:41" --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3
    } >>"$folder/simctl.log" 2>&1
    xcrun simctl ui "$device" appearance light >/dev/null 2>&1
    xcrun simctl ui "$device" content_size large >/dev/null 2>&1
    [ -n "$settle_minutes" ] && "$(dirname "$0")/screens-proof/settle.sh" "$settle_minutes" >>"$folder/simctl.log" 2>&1
    # What the app notes about itself (ScreenProof.note). Its folder is made late, so it is asked
    # for until there is one, and then no more: each question is a process on a Mac with few to spare.
    container=""
    notes() { cat "$container/tmp/screens-proof.log" 2>/dev/null; }

    # wait_line <seconds> <text>: waits for a line of the running app holding the text. Sets `line`.
    wait_line() {
        deadline=$((SECONDS + $1))
        while [ $SECONDS -le "$deadline" ]; do
            [ -n "$container" ] || container="$(xcrun simctl get_app_container "$device" "$bundle_id" data 2>/dev/null)"
            line="$(notes | grep "^pid=$pid " | grep -- "$2" | tail -n 1)"
            [ -n "$line" ] && return 0
            sleep 0.5
        done
        return 1
    }
    # never_opened: tells a screen that hung from an app that never started.
    never_opened() {
        echo "$name $route $kind, $look: did not open within $open_seconds s (process ${pid:-not started}; last note: $(notes | grep "^pid=${pid:-none} " | tail -n 1 | cut -c 1-300))" >>"$out/$name-failures.txt"
    }
    picture() { sleep 1; xcrun simctl io "$device" screenshot "$folder/$file-$1.png" >/dev/null 2>&1; }

    # All the screens in light, then all in dark, then all at the largest text size. Each change
    # makes the simulator draw its own wallpapers and widgets again, which takes most of a hosted
    # Mac's memory for minutes: changing for every screen has ended such a Mac.
    for look in light dark largest; do
        case "$look" in
            dark) xcrun simctl ui "$device" appearance dark ;;
            largest)
                xcrun simctl ui "$device" appearance light
                xcrun simctl ui "$device" content_size accessibility-extra-extra-extra-large ;;
        esac >/dev/null 2>&1
        if [ "$look" != light ] && [ -n "$settle_minutes" ]; then
            "$(dirname "$0")/screens-proof/settle.sh" "$settle_minutes" >>"$folder/simctl.log" 2>&1
        fi
        for route in $routes; do
            tab="${route%%/*}"
            for kind in swift react react-fixtures; do
                # Swift has one screen per tab to compare with.
                [ "$kind" = swift ] && [ "$route" != "$tab" ] && continue
                file="$(echo "$route" | tr '/' '-')-$kind"
                set -- -onboardingComplete YES -updatePrompt.live "<$no_update>" -openScreen "$route"
                case "$kind" in
                    swift) set -- "$@" -swiftScreens ;;
                    react) ;;
                    react-fixtures) set -- "$@" -screenFixtures ;;
                esac
                xcrun simctl terminate "$device" "$bundle_id" >/dev/null 2>&1
                pid="$(xcrun simctl launch "$device" "$bundle_id" "$@" 2>>"$folder/simctl.log" | sed 's/.*: //')"
                if [ "$kind" = swift ]; then
                    wait_line "$open_seconds" " shown" || never_opened
                    sleep 2
                elif wait_line "$open_seconds" "ready surface=$tab "; then
                    [ "$look" = light ] && echo "$name $route $kind: app.ready after $(echo "$line" | tr ' ' '\n' | sed -n 's/^ms=//p') ms" >>"$out/$name-times.txt"
                else
                    never_opened
                fi
                # An editor opens with the caret in its field, which must show over the keyboard.
                case "$route $kind $look" in
                */editor\ react*\ light)
                    if ! wait_line 30 " field "; then
                        echo "$name $route $kind: no field took the caret with its keyboard up" >>"$out/$name-failures.txt"
                    elif [ "${line#* field shown=yes }" = "$line" ]; then
                        echo "$name $route $kind: the field with the caret cannot be seen (${line#* field })" >>"$out/$name-failures.txt"
                    else
                        echo "$name $route $kind: the field with the caret shows (${line#* field })" >>"$out/$name-times.txt"
                    fi ;;
                esac
                picture "$look"
                if [ "$kind" != swift ] && line="$(notes | grep "^pid=$pid " | grep "jsError" | tail -n 1)" && [ -n "$line" ]; then
                    # What it said stays in the log, which is cleaned of this Mac's names before it is kept.
                    echo "$name $route $kind, $look: the screen reported an error ($name-screens.log)" >>"$out/$name-failures.txt"
                fi
            done
        done
    done
    xcrun simctl terminate "$device" "$bundle_id" >/dev/null 2>&1
    notes >"$out/$name-screens.log"
}

rm -f "$out"/*-failures.txt "$out"/*-times.txt "$out/.devices"
if [ -n "$limit_minutes" ]; then
    # The time limit ends the devices below, and the run goes on to the page and the failures.
    trap 'echo "Stopped after $limit_minutes minutes. The screens that were not pictured by then are missing." >>"$out/time-failures.txt"' USR1
    # It holds none of this run's output, so nothing waits for it.
    "$(dirname "$0")/screens-proof/time-limit.sh" $$ $((limit_minutes * 60)) </dev/null >/dev/null 2>&1 &
    watchdog=$!
fi
shooting=""
for name in $devices; do
    case "$name" in
        iphone) shoot_device iphone "$phone_type" & ;;
        ipad) shoot_device ipad "$pad_type" & ;;
    esac
    shooting="$shooting $!"
done
# Only the devices: the time limit runs beside them until the run ends.
for each in $shooting; do wait "$each"; done
[ -n "$watchdog" ] && kill "$watchdog" 2>/dev/null

write_page >"$out/index.html"

cat "$out"/*-times.txt 2>/dev/null
pictures="$(find "$out" -name '*.png' | wc -l | xargs)"
if cat "$out"/*-failures.txt 2>/dev/null | grep . >&2; then
    echo "$pictures pictures in $out. Some screens failed." >&2
    exit 1
fi
[ "$pictures" -gt 0 ] || { echo "No pictures were taken." >&2; exit 1; }
echo "$pictures pictures in $out. Open index.html to compare."
