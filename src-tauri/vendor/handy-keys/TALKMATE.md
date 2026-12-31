# TalkMate's handy-keys patch

Source: crates.io `handy-keys` 0.3.4, MIT licensed. The upstream source,
examples, tests, and license are preserved here.

Windows changes for TalkMate:

- Ignore injected keyboard events bearing `WINDOWS_IGNORED_INPUT_MARKER`.
  TalkMate sets this marker on its Enigo instance so pasting cannot trigger
  or be blocked by a Ctrl-only dictation hotkey.
- Track blocked modifier presses through repeat and release. An Alt-only
  hotkey must not leak its release and activate the target app's menu.
- Let Draw claim a physical Ctrl+V only while its copy is current. The
  listener passes injected keys through so a paste cannot trigger itself.
- Sleep until a hook call, a window message or a stop request arrives. The
  hook thread no longer wakes every 10 ms to check for shutdown. A 2 s
  safety wake bounds the harm if Windows ever fails to deliver a signal.

All platforms (`manager.rs`):

- A registered shortcut can require a held key or mouse button. After speech
  starts, TalkMate registers W for the current hold or hands-free dictation.
  The listener checks the held key and the manager checks the registered
  shortcut before dispatching the chord.
- A modifier shortcut can report its presses without blocking them. This
  keeps Ctrl and Cmd available to other apps before speech starts.
- Release a keyed hotkey only when its key is released, not when a modifier
  lifts first. Lifting Shift a moment before Space must not end a held
  Cmd+Shift+Space dictation. Modifier-only and left/right-click hotkeys keep
  releasing when their modifiers stop matching.
- A keyed hotkey that saw a modifier event while pressed treats its next
  matching key-down as a fresh press (Released, then Pressed), so a missed
  key-up cannot leave it stuck and swallow the next press.
- `new_with_blocking_handler` hands events to a closure, so TalkMate can wait
  for shortcuts and commands on one channel. The manager stops by dropping
  its listener rather than by checking a flag every 100 ms.

macOS listener:

- Claim Command+V for a Draw copy using the active keyboard layout.
  Repeat and release follow the initial press, and TalkMate's generated
  paste keys pass through.
- Check the modifier state after each side-specific change. If another
  listener consumed Option down for push-to-talk, the release must not
  leave Draw waiting for an Option key that is already up.
- Do not forward autorepeat key-downs. macOS repeats the held key across
  modifier changes, which would make the rule above see a fresh press.

The Linux listener is otherwise unchanged. Remove this Cargo
patch when an upstream release provides these fixes and wire Enigo to its
equivalent API.

Run the library's Windows unit tests without injecting desktop input:
`cargo test --manifest-path src-tauri/vendor/handy-keys/Cargo.toml --lib`
