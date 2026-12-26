#!/bin/bash
# The time limit a proof script gives itself on CI. Without one, a build or a simulator that
# hangs uses up the whole job, and a job that runs out of time keeps no summary, log or picture.
#
#   screens-proof/time-limit.sh <the script's process id> <seconds> &
#
# When the time is up, the script is sent USR1 and everything it has started is ended. Bash runs
# the script's trap for USR1 once the command it was waiting for is gone, so the script can note
# where it was and finish in order. A script that finishes in time ends this with `kill`.
set -u
script="$1"
timer=""
trap '[ -n "$timer" ] && kill "$timer" 2>/dev/null; exit 0' TERM INT
sleep "$2" &
timer=$!
wait "$timer"

# Everything the script has started, children before parents. It is listed before the signal, so
# that nothing the script starts on its way out is ended.
started=""
gather() {
    local each
    for each in $(pgrep -P "$1"); do
        [ "$each" = "$$" ] || gather "$each"
    done
    [ "$1" = "$script" ] || started="$started $1"
}
gather "$script"
kill -USR1 "$script" 2>/dev/null || exit 0
[ -n "$started" ] || exit 0
kill -TERM $started 2>/dev/null
sleep 10
kill -KILL $started 2>/dev/null
exit 0
