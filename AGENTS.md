# TalkMate

TalkMate makes speaking the most natural way to use your computer and phone.

## Product principles

- Simplicity is fundamental. Keep TalkMate effortless to use, no matter how powerful it becomes.
- Everything should feel obvious. Prefer familiar, native interactions people already understand.
- Stay provider agnostic: support local models, AI subscriptions, and API keys without tying the product to one provider.
- Make voice interactions feel instant and natural.
- TalkMate is one product across all devices. By default, implement user-visible changes across all applicable platforms in the same task, respecting each platform's native conventions.

## UI and wording

- Fix the cause before adding UI. Prefer a better default, automatic detection, or removing a confusing state over adding steps, settings, warnings, or badges.
- Do not add subtitles, helper text, or obvious privacy disclaimers beneath headings, labels, cards, or settings by default (for example, do not tell a user who chose ChatGPT that their text goes to ChatGPT). Only add supporting copy when Anshy asks or when it prevents a real mistake, and never restate the heading.
- Follow `DESIGN.md` for visual tokens and UI rules, and `GLOSSARY.md` for product names.

## Testing and verification

- Default to no new test, including for bug fixes: prove the change by running the real app (preview, simulator, or CLI).
- Add or extend a test only for a realistic, costly regression missed by types, lint, and existing checks (data loss, security or privacy leaks, sync or update breaks, dictation or cleanup pipeline).
- Prefer end-to-end flows over micro unit tests, and extend an existing test file instead of creating a new one per fix. Never pin UI wording, labels, or layout constants (except a sync check between two live implementations).
- Run focused checks while editing (`bun run check:rules` for repo or doc changes; `scripts/mac-check.sh` on Mac for heavy checks). Leave full suites to CI unless diagnosing a failure or CI won't cover the change. See `docs/build.md`.

## Code comments

- Comment only a non-obvious _why_ or external constraint the code cannot show (1–4 lines). Never narrate obvious code, and remove stale comments on lines you touch.

## Architecture and docs

- Desktop (macOS and Windows): Rust in `src-tauri/` and React in `src/`.
- iPhone and iPad: React Native screens in `ios/AppScreens/`, Swift app and keyboard in `ios/`. Read `ios/AGENTS.md` before working there.
- Shared dictation rules: `core/`.
- Vulnerable dependencies: follow `.github/osv-scanner.toml`.
- If an instruction doc conflicts with active code, inspect the codebase, trust the active implementation, and update the doc in the same PR.

## Related repositories

Open related repositories only as needed. Use this thread's copy and read its `AGENTS.md` before editing.

- `../ServeMate/` runs speech and text models. Edit there, never `server/`. Update the submodule pin here in a PR and run `git submodule update --init server` after cloning or a pin change.
- `../Website/` handles the website, downloads, app updates, licensing, and model distribution.

## Changes and releases

- Use branches and PRs. Push or merge only when Anshy asks.
- Prepare desktop version bumps only when Anshy asks. Anshy handles all desktop releases personally—never trigger a desktop preview, promote a preview, or publish a desktop release.
- Load rare release playbooks only when asked: `.agents/skills/ios-release/SKILL.md` (iOS previews, App Store, screen updates) and `.agents/skills/publish-models/SKILL.md` (publishing the signed model list via `scripts/publish-models.sh`).
