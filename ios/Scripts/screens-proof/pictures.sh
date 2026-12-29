# Capture to a new file so a previous run cannot hide a missing screenshot.
capture_picture() {
    local fresh="$2.$$.png"
    xcrun simctl io "$1" screenshot "$fresh" >/dev/null 2>&1 &&
        [ -s "$fresh" ] && mv -f "$fresh" "$2"
}

wait_workers() {
    local each
    for each in $shooting; do
        wait "$each" || echo "Screenshot worker $each failed" >>"$out/worker-failures.txt"
    done
}

# One page that puts the three kinds of each screen beside each other.
write_page() {
    local name route look kind picture
    pictures=0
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
                    picture="$name/${route//\//-}-$kind-$look.png"
                    if [ -s "$out/$picture" ]; then
                        pictures=$((pictures + 1))
                        echo "<td><img src=\"$picture\" alt=\"$route, $kind, $look\"></td>"
                    else
                        echo '<td></td>'
                        if [ "$app" != --page ] && ! { [ "$kind" = swift ] && [[ "$route" = */* ]]; }; then
                            echo "Missing $picture" >>"$out/$name-failures.txt"
                        fi
                    fi
                done
                echo '</tr>'
            done
        done
        echo '</table>'
    done
}
