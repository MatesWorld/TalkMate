# Code from Hex

Source: https://github.com/anomalyco/hex, commit
`f6edaaef2ae76c3272b79511641956d54fae2121`, MIT licensed (Copyright (c) 2026
Christopher Langton). The licence notice ships with the desktop app in
`src-tauri/resources/third-party-licenses.txt`.

These source files are unchanged from Hex.

- `spoken_formatting.rs` from `src/dictation/spoken_formatting.rs`
- `spoken_symbols.rs` from `src/dictation/spoken_symbols.rs`
- `stop_phrase.rs` from `src/dictation/stop_phrase.rs`
- `itn.rs` from `src/dictation/cleanup/v2/`. Only its
  number grammar is used, through `number` in `mod.rs`. In Hex a model marks
  the words that are a number; `core/src/spoken_numbers.rs` finds them with
  rules instead. The file needs the `regex` crate.

Two files are excerpts.

- `itn_tests.rs` keeps the number cases from `src/dictation/cleanup/v2/itn_tests.rs`.
- `voice_prompt.rs` holds lines 134 to 197 of Hex's
  `src/dictation/voice_prompt.rs`, unchanged: the word helpers
  `stop_phrase.rs` imports. The rest of that file is another Hex feature.

The files use Rust 2024 `let` chains, so `core/` builds on edition 2024
(`core/rustfmt.toml` keeps the 2021 formatting style).

TalkMate's own code that uses them is outside this folder:
`core/src/spoken_formatting.rs`, `core/src/spoken_numbers.rs`,
`core/src/stop_phrase.rs` and
`src-tauri/src/stop_phrase.rs`. `HEX_SOURCES.md` at the repo root lists every
piece of Hex in TalkMate.
