#!/bin/bash
# Fails unless the keyboard is free of the React Native screens: nothing of them linked into
# it and no frameworks inside it. The keyboard has a small memory limit, and only the app
# shows these screens. Usage: check-keyboard-clean.sh <path to TalkMate.app>
set -euo pipefail
app="${1:?Usage: check-keyboard-clean.sh <path to TalkMate.app>}"
keyboard="$app/PlugIns/TalkMateKeyboard.appex"
[ -d "$keyboard" ] || { echo "No keyboard at $keyboard" >&2; exit 1; }

if [ -d "$keyboard/Frameworks" ]; then
    echo "The keyboard has a Frameworks folder: $(ls "$keyboard/Frameworks" | xargs)" >&2
    exit 1
fi
# Every program and library in the keyboard, including the extra one a Debug build makes.
found=0
while IFS= read -r file; do
    case "$(file "$file")" in *Mach-O*) ;; *) continue ;; esac
    found=1
    # The first line names the file itself, whatever folder it is in.
    if linked="$(otool -L "$file" | tail -n +2 | grep -Ei 'react|hermes|expo|TalkMateScreens')"; then
        echo "The keyboard links the screens' frameworks in $file:" >&2
        echo "$linked" >&2
        exit 1
    fi
done < <(find "$keyboard" -type f)
[ "$found" = 1 ] || { echo "Found no program in $keyboard to check" >&2; exit 1; }

# The same search must find them in the app, or it proves nothing about the keyboard.
if [ ! -d "$app/Frameworks/TalkMateScreens.framework" ]; then
    echo "The app has no TalkMateScreens.framework, so this check could not tell." >&2
    exit 1
fi
echo "The keyboard links and holds none of the screens' frameworks."
