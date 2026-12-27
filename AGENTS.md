# TalkMate

TalkMate makes speaking the most natural way to use your computer.

Today, TalkMate lets people dictate across their devices. We are building towards a future where people can control their computer, interact with AI and get things done using their voice.

## Product principles

- Simplicity is fundamental. TalkMate should remain effortless to use, regardless of how powerful it becomes.
- Design exceptional user experiences and beautiful interfaces. Everything should feel obvious. Prefer familiar interactions that people already understand.
- Keep TalkMate provider agnostic. Support local models, AI subscriptions and API keys. Design for existing and future providers without tying the product to any one of them.
- Make voice interactions feel instant and natural.
- TalkMate is one product across all devices. By default, implement each change across all applicable platforms in the same task, respecting each platform's native conventions.

## Architecture

- Desktop (macOS and Windows) uses Rust in `src-tauri/` and React in `src/`.
- iPhone and iPad use React Native for app screens in `ios/AppScreens/` and Swift for native functionality and the keyboard. Read `ios/AGENTS.md` before working there.
- Shared dictation rules belong in `core/`.
- Follow `DESIGN.md` for all UI work and `GLOSSARY.md` for terminology.

## Related repositories

Open related repositories only as needed. Use this T3 Code thread's copy and read its `AGENTS.md` before editing.

- ServeMate runs speech and text models. Edit `../ServeMate/`, never `server/`. Update the submodule pin here in a PR. Run `git submodule update --init server` after cloning or a pin change.
- `../Website/` handles the website, accounts, licensing, downloads, app updates and model distribution.

## Verification

- Run focused tests while editing. Leave full suites to CI unless you're diagnosing a failure or CI won't cover the change.
- On a Mac, use `scripts/mac-check.sh` for heavy checks and reuse existing build output.
- Run `bun run check:rules` for repository changes. See `docs/build.md` for build and test commands.
- For vulnerable dependencies, follow the guidance in `.github/osv-scanner.toml`.

## Changes and desktop releases

- Use branches and PRs. Push or merge only when Anshy asks.
- For model changes, read the guidance in `scripts/publish-models.sh`.
- Prepare desktop version bumps when Anshy asks. Anshy handles all desktop releases personally. Never trigger a desktop preview, promote a preview or publish a desktop release.
