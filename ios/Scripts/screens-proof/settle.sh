#!/bin/bash
# Waits for a Mac to come to rest after it has started a new simulator, or changed how one looks.
# A simulator's first start keeps every processor of a hosted Mac busy for a quarter of an hour,
# and so does drawing its wallpapers and widgets again in dark or at another text size. An app
# opened in that time can take minutes to draw. Only CI asks for it.
#
#   screens-proof/settle.sh <minutes>
#
# Returns once the load is falling, which is when the last minute's is under the last five
# minutes', and after that many minutes at the latest. There is no load to wait for instead: a
# hosted Mac's stays in the hundreds. It looks after a minute, which is how long the load takes
# to show what has just begun.
set -u
deadline=$((SECONDS + $1 * 60))
sleep 60
while [ $SECONDS -lt "$deadline" ]; do
    read -r _ one five _ <<<"$(sysctl -n vm.loadavg)"
    awk -v one="$one" -v five="$five" 'BEGIN { exit !(one < five) }' && break
    sleep 15
done
echo "Waited $SECONDS s for this Mac to come to rest (load $(sysctl -n vm.loadavg))"
