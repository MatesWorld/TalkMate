#!/bin/bash
# Checks the local update server without a phone: exports the screens, signs and publishes them
# with a throwaway key, then asks as a phone does and verifies the signature and every file's
# hash. Runs on Linux and on a Mac. Leaves nothing behind.
set -euo pipefail
server="$(cd "$(dirname "$0")" && pwd)/server.mjs"
cd "$(dirname "$0")/../../AppScreens"
export EXPO_NO_TELEMETRY=1 CI=1

work="$(mktemp -d)"
pid=""
cleanup() {
    [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT

npx expo-updates codesigning:generate --key-output-directory "$work/keys" --certificate-output-directory "$work/keys" \
    --certificate-validity-duration-years 1 --certificate-common-name "TalkMate screens test" >/dev/null
export TALKMATE_SCREENS_CERTIFICATE="$work/keys/certificate.pem"
port="$(node -e 'const s=require("net").createServer().listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')"
url="http://localhost:$port"
export TALKMATE_SCREENS_UPDATES_URL="$url/manifest"
runtime="$(npx expo-updates runtimeversion:resolve --platform ios | node -p 'JSON.parse(require("fs").readFileSync(0,"utf8")).runtimeVersion')"

node "$server" serve --store "$work/store" --port "$port" &
pid=$!
for _ in $(seq 50); do [ -f "$work/store/requests.log" ] && break; sleep 0.1; done
ask() { node "$server" check --url "$url" --runtime "$runtime" --certificate "$work/keys/certificate.pem" "$@"; }
expect() { # expect <what> <answer> <text it must contain>
    case "$2" in *"$3"*) echo "ok: $1" ;; *) echo "FAILED: $1: $2" >&2; exit 1 ;; esac
}

expect "nothing published" "$(ask)" '"status":204'
EXPO_PUBLIC_PROOF_LABEL=update-a npx expo export --platform ios --output-dir "$work/export" >/dev/null 2>&1
published="$(node "$server" publish --store "$work/store" --export "$work/export" --runtime "$runtime" --key "$work/keys/private-key.pem" --url "$url")"
id="$(node -p 'JSON.parse(process.argv[1]).id' "$published")"
answer="$(ask)"
# A phone reuses a file whose key it knows, so different JavaScript needs a different key.
bundle_key() { node -p 'const f=require("fs");JSON.parse(JSON.parse(f.readFileSync(process.argv[1],"utf8")).manifest).launchAsset.key' "$work/store/updates/$1.json"; }
expect "a new update is offered, signed, with matching files" "$answer" "\"id\":\"$id\""
expect "the bundle is Hermes bytecode" "$answer" '"hermes":true'
expect "the phone that runs it gets nothing" "$(ask --current "$id")" '"status":204'
expect "the phone where it failed gets nothing" "$(ask --failed "$id")" '"status":204'
expect "another runtime gets nothing" "$(node "$server" check --url "$url" --runtime other --certificate "$work/keys/certificate.pem")" '"status":204'
node "$server" rollback --store "$work/store" --runtime "$runtime" --key "$work/keys/private-key.pem" >/dev/null
expect "a rollback is offered, signed" "$(ask --current "$id" --embedded embedded-id)" '"directive":"rollBackToEmbedded"'
expect "a phone on its embedded screens gets nothing" "$(ask --current embedded-id --embedded embedded-id)" '"status":204'

rm -rf "$work/export"
EXPO_PUBLIC_PROOF_LABEL=update-b npx expo export --platform ios --output-dir "$work/export" >/dev/null 2>&1
published="$(node "$server" publish --store "$work/store" --export "$work/export" --runtime "$runtime" --key "$work/keys/private-key.pem" --url "$url")"
second="$(node -p 'JSON.parse(process.argv[1]).id' "$published")"
if [ "$(bundle_key "$id")" = "$(bundle_key "$second")" ]; then echo "FAILED: two updates share a bundle key" >&2; exit 1; fi
echo "ok: each update's bundle has its own key"

# A tampered file or a wrong key must be refused by the checks a phone makes.
npx expo-updates codesigning:generate --key-output-directory "$work/other" --certificate-output-directory "$work/other" \
    --certificate-validity-duration-years 1 --certificate-common-name "Someone else" >/dev/null
node "$server" publish --store "$work/store" --export "$work/export" --runtime "$runtime" --key "$work/other/private-key.pem" --url "$url" >/dev/null
if ask >/dev/null 2>&1; then echo "FAILED: an update signed with another key was accepted" >&2; exit 1; fi
echo "ok: an update signed with another key is refused"
published="$(node "$server" publish --store "$work/store" --export "$work/export" --runtime "$runtime" --key "$work/keys/private-key.pem" --url "$url")"
echo tampered >> "$work/store/assets/$(node -p 'JSON.parse(process.argv[1]).bundle' "$published")"
if ask >/dev/null 2>&1; then echo "FAILED: a changed file was accepted" >&2; exit 1; fi
echo "ok: a changed file is refused"
echo "Update server self-test passed (runtime $runtime)."
