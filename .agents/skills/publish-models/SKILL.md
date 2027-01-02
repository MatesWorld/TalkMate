---
name: publish-models
description: Publish the signed model catalogue, chat instructions, or iOS keyboard look without an app release. Use only when Anshy explicitly asks to publish models or update the signed list.
disable-model-invocation: true
---

# Publishing the Model Catalogue

Only publish when Anshy explicitly asks, from clean `main` on the release Mac.

1. Follow ServeMate's catalogue rules (`../ServeMate/.agents/skills/model-catalogue/SKILL.md`) when changing `../ServeMate/src/catalogue.json`, `../ServeMate/src/text/model_manifest.json`, or `../ServeMate/src/text/chat_instructions.json`.
2. Advance `"version"` in `../ServeMate/src/catalogue.json` (and `"updated"` on `../ServeMate/src/text/model_manifest.json`, `../ServeMate/src/text/chat_instructions.json`, or `ios/Packages/TalkMateCore/Sources/TalkMateCore/Resources/keyboard-look.json` when changed).
3. Update TalkMate's `server/` submodule pin in a PR and merge to `main`.
4. Read the full header comments in `scripts/publish-models.sh`, then run it on `main` on the release Mac with `TALKMATE_SIGNING_KEY_PATH` set and an authorized Wrangler session.
