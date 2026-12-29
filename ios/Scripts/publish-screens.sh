#!/bin/bash
# Sends new screens to iPhones and iPads without an App Store release. Anshy runs this on
# their own Mac; nobody and nothing else does. See AppScreens/keys/README.md for the key.
#
#   publish-screens.sh make-key            make the signing key and the certificate the app is built with (once)
#   publish-screens.sh check-key           say whether the saved key and its passphrase work
#   publish-screens.sh publish             check, export, sign and offer this checkout's screens on preview
#   publish-screens.sh promote [runtime]   offer on production exactly what preview offers
#   publish-screens.sh rollback [runtime]  send production and preview back to the screens the app shipped with
#   publish-screens.sh status              what each released app's channels offer
#   publish-screens.sh sync                refresh the GitHub status without sending screens
#
# An update only reaches apps built from the same native code (the runtime version). `publish`
# refuses when no released app matches this checkout: fix a released app from a release branch
# cut at its commit. Without a runtime, promote and rollback act on this checkout's.
#
# A published update is on preview, which is for testers: the website gives it only to a phone
# that sends a screen tester's code (seven taps on the version in About ask for it). Try it
# there, then promote. Signing asks for the key's passphrase; promote and rollback ask for a typed word.
#
# For tests only, TALKMATE_SCREENS_TEST_STORE names a folder to use in place of the bucket,
# with TALKMATE_SCREENS_TEST_KEY and TALKMATE_SCREENS_CERTIFICATE as a throwaway pair.
set -euo pipefail
usage="$(sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//')"
cd "$(dirname "$0")/../AppScreens"
export EXPO_NO_TELEMETRY=1

command="${1:-}"
sealed="$HOME/.config/talkmate/screens-signing-key.sealed"
test_store="${TALKMATE_SCREENS_TEST_STORE:-}"
if [ -n "$test_store" ]; then
    store=(--store "$test_store")
    key=(--key "${TALKMATE_SCREENS_TEST_KEY:-}")
    certificate="${TALKMATE_SCREENS_CERTIFICATE:-}"
    echo "Test run: using the folder $test_store. Phones get nothing."
else
    # Never with the test settings of prove-screens.sh: they change what is exported.
    unset TALKMATE_SCREENS_UPDATES_URL TALKMATE_SCREENS_CERTIFICATE TALKMATE_SCREENS_TEST_KEY \
        EXPO_PUBLIC_PROOF_LABEL EXPO_PUBLIC_PROOF_CRASH
    # The settings of a release, so this checkout's runtime version is a released app's.
    export TALKMATE_SCREENS_UPDATES=official
    export WRANGLER_CACHE_DIR="$PWD/../.build-support/.wrangler/cache"
    store=(--bucket talkmate-releases)
    key=(--sealed-key "$sealed")
    certificate="keys/certificate.pem"
fi
ota() { node scripts/ota.mjs "$@" "${store[@]}"; }
checkout_runtime() {
    npx expo-updates runtimeversion:resolve --platform ios \
        | node -p 'JSON.parse(require("fs").readFileSync(0, "utf8")).runtimeVersion'
}
need_certificate() {
    [ -f "$certificate" ] && return
    echo "There is no signing certificate at AppScreens/$certificate. See AppScreens/keys/README.md." >&2
    exit 1
}

case "$command" in
make-key)
    for each in "$sealed" "$certificate"; do
        [ ! -e "$each" ] || { echo "$each already exists. Released apps trust that key, so it is not replaced." >&2; exit 1; }
    done
    [ -t 0 ] || { echo "The passphrase is typed in a terminal. This is not one." >&2; exit 1; }
    [ -n "$test_store" ] || bun install --frozen-lockfile
    # The key is on disk unlocked only in here, for a moment. A run that does not finish leaves nothing.
    work="$(mktemp -d)"
    finished=""
    # Nothing typed shows, also between two questions.
    shown="$(stty -g)"
    trap 'stty "$shown"; rm -rf "$work"; [ -n "$finished" ] || rm -f "$sealed"' EXIT
    stty -echo
    npx expo-updates codesigning:generate --key-output-directory "$work/key" \
        --certificate-output-directory "$work/certificate" --certificate-validity-duration-years 20 \
        --certificate-common-name "TalkMate Screens" >"$work/generate.log" 2>&1 || { cat "$work/generate.log" >&2; exit 1; }
    node scripts/ota.mjs seal-key --key "$work/key/private-key.pem" --out "$sealed" >/dev/null
    echo "Once more, to prove that the saved key opens."
    node scripts/ota.mjs check-key --sealed-key "$sealed" --certificate "$work/certificate/certificate.pem"
    cp "$work/certificate/certificate.pem" "$certificate"
    finished=yes
    echo "Now save the passphrase and a copy of $sealed in your password manager,"
    echo "and commit AppScreens/keys/certificate.pem, which is public."
    ;;
check-key)
    need_certificate
    node scripts/ota.mjs check-key --sealed-key "$sealed" --certificate "$certificate"
    ;;
publish)
    need_certificate
    if [ -z "$test_store" ]; then
        if [ -n "$(git status --porcelain)" ]; then
            echo "Publish from a clean checkout: what phones get must be a commit." >&2
            exit 1
        fi
        bun install --frozen-lockfile
    fi
    runtime="$(checkout_runtime)"
    app="$(ota released --runtime "$runtime")"
    echo "This checkout is for $app."
    if [ -z "$test_store" ]; then
        bun run typecheck
        bun test
    fi
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    npx expo export --platform ios --output-dir "$work/export" >"$work/export.log" 2>&1 \
        || { cat "$work/export.log" >&2; exit 1; }
    ota publish --export "$work/export" --runtime "$runtime" --commit "$(git rev-parse HEAD)" \
        --certificate "$certificate" "${key[@]}"
    echo "Try it on a tester's phone that follows preview, then: Scripts/publish-screens.sh promote"
    ;;
promote)
    need_certificate
    ota promote --runtime "${2:-$(checkout_runtime)}" --certificate "$certificate"
    ;;
rollback)
    need_certificate
    ota rollback --runtime "${2:-$(checkout_runtime)}" --certificate "$certificate" "${key[@]}"
    ;;
status)
    ota status
    ;;
sync)
    [ -z "$test_store" ] || { echo "Test stores cannot update GitHub." >&2; exit 1; }
    node scripts/screen-status.mjs sync
    ;;
*)
    echo "$usage" >&2
    exit 1
    ;;
esac

# A failed status refresh must never invite a second publish or rollback.
case "$command" in
publish|promote|rollback)
    if [ -z "$test_store" ]; then
        node scripts/screen-status.mjs sync ||
            echo "Screens already processed. Retry only the GitHub status with ios/Scripts/publish-screens.sh sync." >&2
    fi
    ;;
esac
