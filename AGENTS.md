# TalkMate

TalkMate makes speaking the most natural way to use your computer.

Today, TalkMate lets people dictate across their devices. We are building towards a future where people can control their computer, interact with AI and get things done using their voice.

## Product principles

- Simplicity is fundamental. TalkMate should remain effortless to use, regardless of how powerful it becomes.
- Design exceptional user experiences and beautiful interfaces. Everything should feel obvious. Prefer familiar interactions that people already understand.
- Keep TalkMate provider agnostic. Support local models, AI subscriptions and API keys. Design for existing and future providers without tying the product to any one of them.
- Make voice interactions feel instant and natural.

## Architecture

- Desktop uses Rust in `src-tauri/` and React in `src/`.
- iOS uses Swift. Read `ios/AGENTS.md` before working there.
- Shared dictation rules belong in `core/`. Both apps use them.
- Follow `DESIGN.md` for all UI work, including minor visual and wording changes. Use `GLOSSARY.md` for terminology.

## Related repositories

Open related repositories only as needed. Use this T3 Code thread's copy and read its `AGENTS.md` before editing.

- ServeMate runs speech and text models. Edit `../ServeMate/`, never `server/`. Update the submodule pin here in a PR. Run `git submodule update --init server` after cloning or a pin change.
- `../Website/` handles the website, accounts, licensing, sync, downloads, app updates and model distribution.

## Verification

- While editing, run focused tests for what changed. Leave the full relevant suites to the PR. Run a full suite locally when diagnosing a failure, when CI won't cover it or when asked.
- On a Mac, prefix heavy checks with `scripts/mac-check.sh` so local worktrees and CI take turns. Reuse the checkout's build output. Avoid cleaning it or disabling incremental builds unless investigating a build problem.
- Frontend examples include `bun run test:playwright tests/<file>.spec.ts --workers=2` and `bun run check:translations`. Use `bun run check:rules` for repository changes.
- If the security check finds a vulnerable dependency, follow the steps at the top of `.github/osv-scanner.toml`.
- Rust example on Mac: `scripts/mac-check.sh cargo test --manifest-path core/Cargo.toml <filter>`. Desktop tests use `src-tauri/Cargo.toml` and require the submodule.
- For iOS, see `ios/AGENTS.md`. For clean builds, run the GitHub test workflows manually.
- A Mac job cancelled after fifteen minutes with no steps means GitHub had no Mac to give, not that the change is wrong. The `mac retry` workflow starts such a run again, up to three times.

## Changes and desktop releases

- Use branches and PRs. Push or merge only when Anshy asks.
- For model changes, read the guidance in `scripts/publish-models.sh`. For update setup and What's New, see `src/components/update-setup/UpdateSetupGate.tsx`.
- Prepare desktop version bumps when Anshy asks. Anshy handles all desktop releases personally. Never trigger a desktop preview, promote a preview or publish a desktop release.
