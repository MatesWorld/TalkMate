# Checks run by prove-screens.sh. The app and server operations live in the caller.
shot() {
    sleep 1
    if ! capture_picture "$device" "$out/$1.png"; then
        fail "Could not capture $1.png"
        return 1
    fi
}

median() { echo "$1" | tr ' ' '\n' | grep . | sort -n | awk '{ all[NR] = $1 } END { if (NR) print all[int((NR + 1) / 2)] }'; }

time_offline() {
    local times="" _
    for _ in 1 2 3; do
        if ! open_page || [ "$label" != "$2" ] || ! [[ "$ready_ms" =~ ^[0-9]+$ ]]; then
            fail "$1: expected a timed launch of $2 (label=${label:-none})"
            return 1
        fi
        times="$times $ready_ms"
    done
    note "$1: three cold starts, ms:$times"
    no_delay "$1" "$(median "$times")"
}

check_linking() {
    local file expected bundled=""
    expected="$(grep '"SCREENS_LDFLAGS" =' TalkMate.xcodeproj/project.pbxproj |
        grep -oE 'delay_framework,[[:alnum:]_]+' | cut -d, -f2 | sort -u)" || return 1
    [ -n "$expected" ] && [ -f "$app/TalkMate" ] || return 1
    for file in Packages/TalkMateScreens/xcframeworks/*.xcframework; do
        [ -d "$file" ] || continue
        file="${file##*/}"
        bundled="$bundled ${file%.xcframework}"
    done
    : >"$out/linking.log" || return 1
    for file in "$app/TalkMate" "$app"/*.dylib; do
        [ -f "$file" ] || continue
        otool -l "$file" >>"$out/linking.log" 2>&1 || return 1
    done
    # Match the flag within the same load command. A delayed neighbour is no proof.
    awk -v expected="$expected" -v bundled="$bundled" '
        function finish() {
            if (name in required || name in screens) {
                seen[name] = 1
                if (!delayed) { print "Not delayed:", name; failed = 1 }
            }
        }
        BEGIN {
            split(expected, names, "\n")
            for (i in names) required[names[i]] = 1
            split(bundled, extra)
            for (i in extra) if (extra[i] != "llama") screens[extra[i]] = 1
        }
        /^Load command / { finish(); name = ""; delayed = 0; load = 0 }
        $1 == "cmd" && $2 ~ /^LC_LOAD.*DYLIB$/ { load = 1 }
        load && $1 == "name" && $2 ~ /\.framework\// {
            split($2, parts, ".framework/")
            sub(/^.*\//, "", parts[1])
            name = parts[1]
        }
        load && /delay-init/ { delayed = 1 }
        END {
            finish()
            for (i in required) if (!(i in seen)) { print "Missing:", i; failed = 1 }
            exit failed
        }
    ' "$out/linking.log"
}

check_rollback() {
    if ! node "$server" rollback --store "$secrets/store" --runtime "$runtime" --key "$secrets/keys/private-key.pem" >/dev/null; then
        fail "Publishing the rollback failed"
        return 1
    fi
    if ! open_page || [ "$label" != update-b ] || [ "$embedded" != false ] || ! wait_request 20 "200 directive"; then
        fail "Rollback: did not see update-b receive the rollback directive"
        return 1
    fi
    sleep 3
    if open_page && [ "$label" = embedded ] && [ "$embedded" = true ]; then
        shot rollback && pass "Rollback: the built-in screens are back on the second launch"
    else
        fail "Rollback: the built-in screens did not return"
    fi
}

check_recovery() {
    local launches=0
    open_page
    if [ -z "$published_bundle" ] || [ -z "$published_id" ] || ! wait_request 30 "asset $published_bundle 200"; then
        fail "The app did not fetch the failing bundle within 30 s"
        return 1
    fi
    sleep 3
    while [ "$launches" -lt 3 ]; do
        launches=$((launches + 1))
        if open_page && [ "$label" = embedded ] && [ "$embedded" = true ]; then
            # Match a whole ID in the app's list, never part of another ID or the server's offer.
            if wait_request 20 "failed=(.*[^[:alnum:]_-])?$published_id([^[:alnum:]_-].*)? -> 204 failed there"; then
                pass "The app reported the failing update and returned to the built-in screens on launch $launches"
                return 0
            fi
        else
            shot "failing-bundle-launch-$launches"
        fi
    done
    fail "Did not see the app report update $published_id as failed and recover within three launches"
}
