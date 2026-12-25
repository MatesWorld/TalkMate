#!/usr/bin/env bash
# Publishes the model list of the pinned ServeMate (server/src/catalogue.json
# at the commit main pins) as TalkMate's, with no app release. With it go
# server/src/text/model_manifest.json: the Claude Code and API key models,
# and server/src/text/chat_instructions.json: what a chat model is told to do
# with a dictation. Advance the "updated" date of either when it changes, and
# keep every model. The ServeMate inside TalkMate looks for the list at
# https://gettalkmate.com/models/catalogue.json every few hours
# (src-tauri/build.rs names that address and the key), and uses it when its
# "version" is higher than the list built in. The iPhone and iPad app reads
# the same list for its cloud models, its chat instructions and its keyboard's
# look.
#
# The chat instructions must stay the same file as
# core/src/cleanup/chat_instructions.json (a test in src-tauri checks it).
# Apps and servers use published ones only while their "updated" is newer than
# their own, and their "base" keeps the <cleaned>, <dictation>, <cursor/> and
# <document> tags. Apps from before chat_instructions ignore the field.
#
# The keyboard's look is this repository's
# ios/Packages/TalkMateCore/Sources/TalkMateCore/Resources/keyboard-look.json,
# as main has it. The iPhone and iPad keyboard uses a published look only
# while its "updated" is newer than the one it was built with, so advance the
# day with every change. It takes each value only within the limits in
# KeyboardLook.swift, and keeps its own for the rest. The desktop, ServeMate
# and apps from before keyboard_look ignore the field. Like everything here, a
# new look needs ServeMate's "version" raised to be published.
#
# What a published list does:
#   - TalkMate's ServeMate (serve --app-managed) only takes the models it
#     adds: the users of a model one of them `replaces` are asked "New model
#     is out. Download?". Nothing built in goes or changes, no default moves,
#     and no model retires by its day: only an app update does that.
#   - TalkMate 1.0.50 and older take the whole list as it is. This script
#     adds the `"move"` they need, kept at the published value, so they move
#     no one to a new default either. They ignore `retires`.
#   - TalkMate checks the "talkmate" flag on both defaults before accepting
#     the catalogue. The flag also controls which models appear in the app.
#
#   1. In ServeMate's repository, change src/catalogue.json and raise its
#      "version" by one. For a new model, list the models it is newer than
#      in its "replaces". To retire a model, give it a "retires" day at least
#      30 days ahead. Only a TalkMate release can move its users.
#   2. Move the pin here to that commit in a PR, and merge it to main.
#   3. Run this script on main, on the release Mac.
#
# A new speech model needs a family the app knows (SPEECH_FAMILIES in
# ServeMate). Cleanup prompts live in the app and are selected by model ID.
# Ship new cleanup models in app releases. Keep the published cleanup list
# and its default for older apps.
#
# TalkMate controls its dropdowns in src-tauri/src/server_status.rs. They show
# TALKMATE_MODELS, newer replacements and the model in use. Add a newly
# published speech model to TALKMATE_MODELS in the next app release.
#
# A retiring model can name a successor to offer. Standalone ServeMate keeps
# the selection and download. TalkMate moves users to the default when an app
# release pins a catalogue without their model. In that release, remove the
# model from TALKMATE_MODELS and, on iOS, remove its case and its entries in
# ios/Resources/model-manifest.json.
#
# Set TALKMATE_SIGNING_KEY_PATH to the updater key outside this checkout.
# Use an authorised Wrangler session for the release bucket and fetch
# the pinned ServeMate commit (git submodule update --init server).
set -euo pipefail

cd "$(dirname "$0")/.."

BUCKET=talkmate-releases
: "${TALKMATE_SIGNING_KEY_PATH:?Set the path to the updater key}"

if [ "$(git rev-parse --abbrev-ref HEAD)" != "main" ]; then
  echo "ERROR: publish the model list from main, so what ships is what was merged." >&2
  exit 1
fi

# The list of the commit main pins, whatever server/ has checked out.
read -r MODE _TYPE PIN _PATH < <(git ls-tree HEAD server)
if [ "$MODE" != "160000" ]; then
  echo "ERROR: server/ is not a git submodule." >&2
  exit 1
fi
STAGED=$(mktemp -d)
trap 'rm -rf "$STAGED"' EXIT
if ! git -C server show "${PIN}:src/catalogue.json" >"$STAGED/pinned.json" 2>/dev/null; then
  echo "ERROR: ServeMate ${PIN} is not fetched; run git submodule update --init server." >&2
  exit 1
fi

git -C server show "${PIN}:src/text/model_manifest.json" >"$STAGED/manifest.json"
if ! git -C server show "${PIN}:src/text/chat_instructions.json" >"$STAGED/chat_instructions.json" 2>/dev/null; then
  echo "ERROR: ServeMate ${PIN} has no src/text/chat_instructions.json; move the pin first." >&2
  exit 1
fi

LOOK=ios/Packages/TalkMateCore/Sources/TalkMateCore/Resources/keyboard-look.json
if ! git show "HEAD:${LOOK}" >"$STAGED/keyboard_look.json" 2>/dev/null; then
  echo "ERROR: main has no ${LOOK}: the keyboard's look to publish." >&2
  exit 1
fi

wrangler() { bunx wrangler@4.127.0 "$@"; }
if ! wrangler r2 object get --remote "${BUCKET}/models/catalogue.json" --file "$STAGED/live.json" >/dev/null; then
  echo "ERROR: cannot read the published list to preserve cleanup for older apps." >&2
  exit 1
fi

# Checks the list against the published one, and writes it as published.
git show HEAD:src-tauri/src/server_status.rs >"$STAGED/server_status.rs"
VERSION=$(python3 - "$STAGED/pinned.json" "$STAGED/live.json" "$STAGED/catalogue.json" "$STAGED/server_status.rs" "$STAGED/manifest.json" "$STAGED/chat_instructions.json" "$STAGED/keyboard_look.json" <<'PY'
import datetime, json, re, sys
new = json.load(open(sys.argv[1]))
new["model_manifest"] = json.load(open(sys.argv[5]))
live = json.load(open(sys.argv[2]))
# Apps from before model_manifest read "claude_models". It stays as published.
if "claude_models" in live:
    new["claude_models"] = live["claude_models"]

# Servers take a model list only when its date is newer than theirs.
listed = new["model_manifest"]
old_listed = live.get("model_manifest")
if old_listed and listed != old_listed and listed["updated"] <= old_listed["updated"]:
    sys.exit("ERROR: advance \"updated\" in ServeMate's src/text/model_manifest.json.")
for key, provider in listed["providers"].items():
    names = {name for m in provider["models"] for name in [m["id"], *m.get("aliases", [])]}
    if provider.get("default") not in names:
        sys.exit(f"ERROR: the default {key} model is missing.")
# A saved choice of a published model must keep working.
for key, provider in (old_listed or {}).get("providers", {}).items():
    kept = {m["id"] for m in listed["providers"].get(key, {}).get("models", [])}
    for model in provider["models"]:
        if model["id"] not in kept:
            sys.exit(f"ERROR: keep {model['id']} in model_manifest.json for the people using it.")

# Apps and servers take the chat instructions only when their date is newer
# than their own, and only with the tags a cleanup is written and read in.
words = new["chat_instructions"] = json.load(open(sys.argv[6]))
old_words = live.get("chat_instructions")
if old_words and words != old_words and words["updated"] <= old_words["updated"]:
    sys.exit("ERROR: advance \"updated\" in ServeMate's src/text/chat_instructions.json.")
if words.get("format") != 1 or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", words["updated"]):
    sys.exit("ERROR: chat_instructions.json needs \"format\": 1 and an \"updated\" day.")
for tag in ("<cleaned>", "<dictation>", "<cursor/>", "<document>"):
    if tag not in words["base"]:
        sys.exit(f"ERROR: the base chat instructions lost {tag}.")
for key, limit in (("base", 16000), ("very_casual", 2000), ("casual", 2000), ("formal", 2000)):
    if not words[key].strip() or len(words[key].encode()) > limit:
        sys.exit(f"ERROR: the {key} chat instructions are empty or too long.")

# The keyboard takes a look only when its date is newer than its own.
look = new["keyboard_look"] = json.load(open(sys.argv[7]))
old_look = live.get("keyboard_look")
if look.get("format") != 1 or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", str(look.get("updated"))):
    sys.exit("ERROR: keyboard-look.json needs \"format\": 1 and an \"updated\" day.")
if old_look and look != old_look and look["updated"] <= old_look["updated"]:
    sys.exit("ERROR: advance \"updated\" in keyboard-look.json.")

# A list is never replaced by an older or equal one: servers would ignore it,
# and the R2 copy would no longer say what they use.
if new["version"] <= live["version"]:
    sys.exit(f"ERROR: version {new['version']} is not above the published {live['version']}; raise \"version\" in ServeMate first.")

# Older apps cannot prompt a new cleanup model, even one in a known family.
# Keep its predecessor as the online default so an update cannot offer it.
new["models"] = [m for m in new["models"] if m["kind"] != "text"] + [
    m for m in live["models"] if m["kind"] == "text"
]

# A model newly given a day to retire works for 30 days more at least, so its
# users see it coming.
dated = {model["id"]: model.get("retires") for model in live["models"]}
soonest = (datetime.date.today() + datetime.timedelta(days=30)).isoformat()
for model in new["models"]:
    day = model.get("retires")
    if day and day != dated.get(model["id"]) and day < soonest:
        sys.exit(f"ERROR: {model['id']} retires on {day}; give it 30 days at least (from {soonest}).")

# TalkMate 1.0.50 needs "move", and one recommended model of each kind
# outside "more models". It keeps the published "move", so no one moves.
moved = live.get("speech_default", {}).get("move", 1)
new["speech_default"]["move"] = moved
recommended = {}
for kind in ("speech", "text"):
    ones = [m for m in new["models"] if m["kind"] == kind and m.get("recommended") and not m.get("more")]
    if len(ones) != 1:
        sys.exit(f"ERROR: TalkMate 1.0.50 needs one recommended {kind} model; the list has {len(ones)}.")
    recommended[kind] = ones[0]["id"]

# Match mark_talkmates_models in src-tauri/src/server_status.rs. Preserve
# published choices and include replacements for every marked model.
source = open(sys.argv[4], encoding="utf-8").read()
shortlist = re.search(r"TALKMATE_MODELS: \[&str; \d+\] = \[(.*?)\];", source, re.S)
if not shortlist:
    sys.exit("ERROR: TALKMATE_MODELS is not in src-tauri/src/server_status.rs.")
marked = set(re.findall(r'"([^"]+)"', shortlist.group(1)))
marked |= {m["id"] for m in live["models"] if m.get("talkmate")}
defaults = {new["speech_default"]["model"], *recommended.values()}
marked |= defaults
for _ in new["models"]:
    marked |= {m["id"] for m in new["models"] if marked & set(m.get("replaces", []))}
for model in new["models"]:
    model["talkmate"] = model["id"] in marked
    if model["id"] in defaults and model.get("retires"):
        sys.exit(f"ERROR: the default {model['id']} retires; TalkMate needs a default that does not.")
if not any(m["id"] == new["speech_default"]["model"] and m["kind"] == "speech" for m in new["models"]):
    sys.exit(f"ERROR: the default speech model {new['speech_default']['model']} is not listed.")

json.dump(new, open(sys.argv[3], "w"), indent=2, ensure_ascii=False)
print(new["version"])
PY
)

# Signed as the app's updates are: a minisign signature, in base64.
# The CLI is pinned: a bare "tauri" is an unrelated npm package.
bunx @tauri-apps/cli@2.12.4 signer sign --private-key-path "$TALKMATE_SIGNING_KEY_PATH" "$STAGED/catalogue.json"
[ -f "$STAGED/catalogue.json.sig" ] || { echo "ERROR: the list was not signed" >&2; exit 1; }

# The signature goes first: until the list follows, servers that fetch in
# between see a list it does not match, and keep the one they have.
wrangler r2 object put --remote "${BUCKET}/models/catalogue.json.sig" --file "$STAGED/catalogue.json.sig" --content-type text/plain
wrangler r2 object put --remote "${BUCKET}/models/catalogue.json" --file "$STAGED/catalogue.json" --content-type application/json
echo "Model list version ${VERSION} (ServeMate ${PIN:0:7}) published. ServeMates pick it up within six hours."
