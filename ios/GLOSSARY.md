# TalkMate for iOS Glossary

Canonical names for the iOS app and keyboard. Where a name appears in both files, this file takes precedence for iOS. Standard Apple keys (Shift, Delete, Space, Return, 123, Emoji, Globe) keep Apple's names. Keep entries to one line plus `_Avoid_` words—behavior lives in code and data handling in `docs/privacy.md`.

## Keyboard

**Keyboard Bar**: Top row above the keys holding the **Options Button**, **Suggestions**, and **Talk Button**.
_Avoid_: dictation bar, suggestion bar, TalkMate Bar

**Options Button**: Four-square grid button on the **Keyboard Bar** that opens the **Options Menu** (swaps to ✕ while open).
_Avoid_: More, menu button

**Options Menu**: Dropdown under the **Options Button** listing **Recents**, **Shortcuts**, and writing actions (**Polish**, **Translate**, **Rewrite**).

**Recents**: Keyboard list of recent copied texts and dictations, newest first.

**Shortcuts**: Keyboard list of saved shortcuts with tap-to-insert and copy actions.

**Filter Button**: Button beside **Search Button** in **Recents** to filter All, Clipboard, or Dictations.

**Talk Button**: Waveform button on the **Keyboard Bar** that starts dictation (tap for hands-free, hold for push-to-talk).
_Avoid_: Dictate Button, mic button, Start button

**Suggestions**: Up to three word or emoji predictions in the middle of the **Keyboard Bar**.

**Left-handed mode**: Switch in Settings › Keyboard that mirrors **Talk Button**, **Options Button**, **Suggestions**, and **Dictation Screen** top buttons.

**Dictation Screen**: Full-keyboard view active while dictating (waveform bars, status lines, **Cancel Button**, **Done Button**, **Send Button**).
_Avoid_: Dictation Capsule, floating overlay, Live Transcript

**Cancel Button**: ✕ button on the **Dictation Screen** that discards the dictation and returns to typing.
_Avoid_: Cancel dictation

**Done Button**: ✓ button on the **Dictation Screen** that stops listening and inserts text.
_Avoid_: Stop button, Stop dictation

**Send Button**: ↑ button beside **Done Button** that inserts text and triggers Return when the field supports send/go/search.
_Avoid_: Paste and send

**Live transcription**: Switch in Settings › Dictation to insert words while speaking (distinct from **Live** streaming to online providers).
_Avoid_: live preview, live text

**Auto-send**: Switch in Settings › Dictation that triggers Return after every dictation when the field allows it.

**Options Screen**: **Recents** or **Shortcuts** view replacing the keys, with **Close Button** and **Search Button**.

**Close Button**: ✕ button returning from an **Options Screen** or emoji view directly to typing.
_Avoid_: Back Button, Cancel Button

**Search Button**: Magnifier button opening the **Search Field** with live horizontal matches.

**Search Field**: Inline search input filtering **Recents** or **Shortcuts** results.

## App and Settings

**Add word**, **Add shortcut**: Sheets for creating vocabulary terms or shortcuts ("Edit word" / "Edit shortcut" when editing).
_Avoid_: Add to Vocabulary

**Your AI**: Setup step ("Bring your own AI") and Settings page for subscriptions and **API keys**.

**Finish setup**: Settings banner and checklist listing any remaining model downloads or keyboard setup steps.

**very casual**, **Casual**, **Formal.**: The three **Writing style** choices, each styled as written.
_Avoid_: Semi-casual, Semi-formal

**Connected Computer**: Paired computer whose **ServeMate** can run speech and cleanup models for this device.
_Avoid_: TalkMate Host, host, server

**Use for transcription**: Switch under a paired computer in Settings › Devices to route dictation to that computer.

**On the computer**: Settings card showing and editing a **Connected Computer**'s own models when reachable.

**The computer's API model**: Online model chosen on a **Connected Computer** (key stays on the computer).
_Avoid_: shared API credits, shared keys

**Remove device**: Action in Settings › Devices removing both sync and transcription pairing for a computer.
_Avoid_: Disconnect, Unpair

**API keys**: Section in Settings › Your AI for managing device-local OpenAI, Gemini, and Claude API keys.
_Avoid_: personal API, BYOK

**Model Picker**: Sheet selecting between on-device models, **ChatGPT subscription**, and **Provider Cards**.

**Provider Card**: OpenAI, Gemini, or Claude option in a **Model Picker** (shows **Live**, cleanup model, or **Transcription** mode).

**ChatGPT subscription**: User's signed-in ChatGPT account used for AI Text Cleanup (behind `CHATGPT_SIGN_IN`). Use "ChatGPT plan" only where OpenAI's sign-in/usage guidelines require it.
_Avoid_: ChatGPT key, ChatGPT login

**Connect ChatGPT**: Sheet that starts OpenAI browser sign-in for **ChatGPT subscription**.

**Transcription**: Gemini speech mode: **Smart** (transcribe + clean in one request) or **Verbatim** (separate cleanup).

**Add key**: Page for saving a provider API key.

**Live**: Switch on a speech **Provider Card** controlling whether audio streams while speaking or sends after stopping.

**Recording**: Saved dictation audio kept per Settings › Dictation › **Keep recordings** (1, 3, 7, or 30 days).

**Re-transcribe**: Action in History or Recents to re-run a saved recording with current models (never inserts text).
_Avoid_: Retry, redo

## Internal terms (never shown to users)

**Price list**: Cached public provider pricing list used for Usage estimates.
_Avoid_: cloud prices, built-in prices

**Signed list**: Signed remote manifest delivering cloud model lists, cleanup instructions, and **Keyboard look**.
_Avoid_: catalogue, remote config

**Keyboard look**: Remote-updatable keyboard styling parameters (`keyboard-look.json`, bounded by `KeyboardLook`).
_Avoid_: theme, skin

**GPU page**: Hidden WebGPU page used to run speech or cleanup models on the iOS GPU.
_Avoid_: WebGPU bench, web engine, engine page
