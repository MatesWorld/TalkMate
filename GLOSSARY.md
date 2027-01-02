# TalkMate Glossary

Canonical names for TalkMate's shared and desktop parts. Use them in UI, code, PRs, and when talking with Anshy. iOS names live in `ios/GLOSSARY.md`. Keep entries to one line plus `_Avoid_` words—behavior belongs in code and data handling in `docs/privacy.md`.

## Both apps

**AI Text Cleanup**: AI post-processing that improves a transcription using the chosen model or provider.

**Vocabulary**: The user's own terms that guide speech recognition.
_Avoid_: Personal Vocabulary

**Shortcut**: A saved phrase that expands into text when spoken or typed (typed-only trigger: **Typed version**, labelled "When I type").
_Avoid_: Voice Shortcut

**Hotkey**: A key or key combination that triggers an action in Settings › Hotkeys.
_Avoid_: keyboard shortcut

**Spoken Formatting**: Non-AI setting turning spoken punctuation, line breaks, and numbers into text.

**Copy Fallback Modal**: Panel holding a dictation (and any **Screenshots**) when TalkMate cannot safely paste it.

**Partial paste**: A paste with **Screenshots** that stopped partway, falling back to the **Copy Fallback Modal**.

**ServeMate**: The local server running speech and text models (`server/` submodule; binary/folder still named `talkmate-server` for compatibility).
_Avoid_: TalkMate Server, helper, host

**Server Key**: The owner's secret for a **ServeMate** (never shown in TalkMate).
_Avoid_: password

**Pairing Code**: One-time 6-digit code (with QR code for iPhone/iPad) used to pair devices under Settings › Devices.
_Avoid_: PIN, invite

**Device Key**: Per-device credential issued in exchange for a **Pairing Code**.
_Avoid_: token

**Network access**: Switch in Settings › Devices enabling direct encrypted sync and computer transcription between paired devices.

**Writing style**: Cleanup formality levels: **very casual** (`semi_casual`), **Casual** (`semi_formal`), and **Formal.** (`formal`).
_Avoid_: Friendly, Professional

**Automatic styling**: ServeMate setting that picks **Writing style** from the active app or website's **Category**.

**Category**: Dictation destination group: **Email**, **Work chat**, **Personal chat**, or **Everything else**.
_Avoid_: kind, destination type

**Apps and websites**: ServeMate window mapping detected apps and websites to a **Category**.

**Update Prompt**: The "Update available" dialog or sheet shown once an update is ready.
_Avoid_: update dialog, update toast

**Automatic updates**: Desktop setting for background update checks, downloads, and install-on-quit.
_Avoid_: update checks

**Urgent**: Website flag marking a release to re-prompt after one day instead of seven.

**Hillside**: Welcome and update illustration (`meadow-welcome.webp`).

## Desktop

**TalkMate Bar**: Small edge pill between dictations that opens on hover into the **Bar Buttons** (**Microphone Button**, **Recent Button**, **Shortcuts Button**).

**Recent**: **Bar Menu** listing recent dictations and copied texts, newest first.

**Clipboard list**: Recent copied texts kept while the **TalkMate Bar** is enabled.

**Bar Menu**: Popover list opened by a **Bar Button**.

**Dictation Capsule**: Floating overlay during dictation, with **Classic Capsule** and **Orb Capsule** looks.

**Draw**: Holding the **Draw hotkey** while dictating to mark the screen and attach a **Screenshot**.
_Avoid_: Draw mode, annotate

**Draw hotkey**: Hotkey held to **Draw** (defaults to Shift).

**Screenshot**: Marked screen image attached to a dictation via **Draw** (never sent to AI).
_Avoid_: image attachment

**Always paste and send**: Setting under Settings › Hotkeys that presses Enter after pasting a dictation.
_Avoid_: Auto-send

**Stop Phrase**: Optional spoken phrase that ends hands-free dictation without being pasted.

**Write for me**: Spoken or typed request to write, rewrite, or answer questions about text.

**Write Card**: Floating result card for **Write for me** (Copy or Replace).

**Write Editor**: Editable request input beneath the **Dictation Capsule** (`write_editor` in code).
_Avoid_: Write Box, composer

**Setup Assistant**: First-run setup flow (distinct from the post-update setup modal).
_Avoid_: onboarding screen, onboarding flow

**Your AI**: Setup step and settings section ("Bring your own AI") for connecting AI subscriptions or API keys.

**Focused Insertion Snapshot**: Captured target field, selection, and nearby text used for cleanup and safe pasting.
