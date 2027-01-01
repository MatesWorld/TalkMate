# How TalkMate handles your data

This guide describes the code in this repository. The [privacy policy](https://gettalkmate.com/privacy) covers the service, including the website and support.

## What leaves your device

| What you use                     | What is sent                                                                                                                                                                                                                                                                                                                                                                                    | Who receives it                             |
| -------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------- |
| On-device speech and cleanup     | No audio or text                                                                                                                                                                                                                                                                                                                                                                                | Nobody                                      |
| A paired computer's models       | Audio for speech. Text for cleanup, with the cleanup details below                                                                                                                                                                                                                                                                                                                              | Your computer, over an encrypted connection |
| An online speech model           | Audio, live as you speak or after you stop. OpenAI speech models also receive your Vocabulary, language hints and screen spelling hints while **Context awareness** is on. Models that also clean up receive the cleanup details below, and `GPT-Realtime-2.1` on Mac and Windows can also receive an in-memory picture of the active window only if you turn on **Send active window picture** | The provider you chose                      |
| Online AI Text Cleanup           | The transcript and the cleanup details below                                                                                                                                                                                                                                                                                                                                                    | The provider you chose                      |
| Write for me (desktop)           | Your request, any selected text and nearby text. Window text (and, with `GPT-Realtime-2.1` and **Send active window picture** on, an in-memory picture of the active window) only if you turn on **Let Write for me read the screen**                                                                                                                                                           | Your connected writing provider             |
| Keyboard edits (iPhone and iPad) | The text you select, or the draft before the cursor when you edit at the end of a field, and your editing instructions                                                                                                                                                                                                                                                                          | Your connected writing provider             |
| Learn from corrections (desktop) | Words you corrected, when your cleanup model can review them                                                                                                                                                                                                                                                                                                                                    | Your cleanup model or provider              |

**Writing** uses a connected subscription or a saved API key. TalkMate chooses a writing model automatically. The provider can differ from the one that cleans up dictation, even when dictation stays on your device. If a model is unavailable, TalkMate may try another model with the same provider. It never sends a failed edit to a different provider.

**Cleanup details** are your cleanup instructions, Vocabulary, Shortcut phrases and the text around the cursor. On Mac and Windows, they can also include a short excerpt from the active window while **Context awareness** is on.

A paired computer can use an online provider that its owner chose. It then forwards the audio or text there. Each provider's own terms and retention rules apply.

### ChatGPT on iPhone and iPad

If you choose ChatGPT for AI Text Cleanup, nothing is sent until you sign in. Sign-in opens with OpenAI in the system browser. TalkMate keeps the connection in the device’s Keychain so the app and keyboard can use it. Your credentials don’t sync to your other devices.

When ChatGPT handles cleanup, your device sends the transcript straight to OpenAI under your ChatGPT account, along with the text around the cursor and your vocabulary, shortcuts and writing style. None of it passes through TalkMate’s servers. This connection doesn’t send audio or give TalkMate access to your ChatGPT conversations. TalkMate keeps your ChatGPT email address and account ID on your device and never sends them to TalkMate. Your speech model is a separate choice. Choose on-device speech if you want to keep audio on your device.

Cleanup and keyboard edits sent to ChatGPT use your eligible ChatGPT subscription or credits. You can [manage usage in ChatGPT](https://chatgpt.com/settings/usage). If ChatGPT is unavailable, TalkMate tries on-device cleanup and keeps the original transcript if that also fails. It never switches to paid API credits on its own.

Disconnecting removes the local tokens and email address. TalkMate keeps the account, client and installation IDs in the Keychain so you can reconnect the same account. If OpenAI can’t confirm sign-out, TalkMate tells you how to disconnect it in ChatGPT settings.

### Text and pictures from your screen

- **Context awareness** is on by default on Mac and Windows. It reads names and nearby text from the active window when you dictate. TalkMate skips password fields and recognised banking, payment and password apps and websites. It hides text that looks like a password, key or code, but no filter catches everything. Turn it off in Settings › Privacy to keep window text, pictures and text around the cursor on your device. Write for me still sends text you select.
- **Screenshot recognition** is off by default. It reads text from a picture of the active window using your operating system. The picture stays in memory and is never sent. Text read from it can become part of the cleanup details.
- **Send active window picture** is off by default. When you choose `GPT-Realtime-2.1` with your OpenAI API key on this computer (never on a paired computer) and turn on **Send active window picture** in Settings › Privacy while **Context awareness** is on, TalkMate sends an in-memory picture of the active window alone (never other windows, never stored or logged) to OpenAI—including in Write for me when **Let Write for me read the screen** is also on. Before any picture is sent, TalkMate verifies the focused field, completes its password-field scan and runs local text recognition on the entire picture to check for secrets; if verification or text recognition cannot finish or any sensitive content is found, the picture is omitted.
- **Screenshots** you make with Draw are never sent to AI. They stay with the dictation and can sync to your paired computers.
- **The Clipboard list** is never sent to AI. It syncs only if you turn that on. Pasting into another app gives that app the text, as usual.

## Sync between your devices

Network access in Settings â€º Devices is off until you turn it on. Devices pair with a one-time code and connect directly over Wi-Fi, a cable or a VPN. The connection is encrypted, and each device checks the other's identity.

Only items selected on both devices travel. These can be dictations, notes, Vocabulary, Shortcuts and the Clipboard list, which starts turned off. Computers also sync attached screenshots. Recordings and keys never sync.

While Network access is on, your computer announces its name on the local network so your other devices can find it.

Deleting an item can delete it on paired devices too. Removing a pairing stops sync and leaves the copies on both devices.

### Earlier accounts and cloud sync

TalkMate accounts and cloud sync have ended, and the data stored for them has been deleted. There is no cloud copy to recover or delete. Your devices keep their local copies when you update. To move them to another device, pair the two devices.

## What is stored and for how long

| Data                            | Kept on desktop                                          | Kept on iPhone and iPad                      |
| ------------------------------- | -------------------------------------------------------- | -------------------------------------------- |
| Recordings                      | 3 days by default. Choose 1, 3, 7 or 30 days, or Forever | 3 days by default. Choose 1, 3, 7 or 30 days |
| Dictation text                  | Until you delete it                                      | 30 days                                      |
| Clipboard list                  | The latest 50 texts                                      | The latest 50 texts                          |
| Notes, Vocabulary and Shortcuts | Until you delete them                                    | Until you delete them                        |
| API keys and pairing keys       | In the system's credential store, until removed          | In the Keychain, until removed               |

Deleting a dictation also deletes its recording and screenshots. Desktop keeps a log on your computer. Check it for private information before you share it.

To remove everything on desktop, first remove your API keys and paired devices in Settings, because they are stored separately. Then quit TalkMate and delete both folders below. This also deletes downloaded models.

| System  | Data folder                                      | Logs                              |
| ------- | ------------------------------------------------ | --------------------------------- |
| Windows | `%APPDATA%\com.talkmate.app`                     | `%LOCALAPPDATA%\com.talkmate.app` |
| macOS   | `~/Library/Application Support/com.talkmate.app` | `~/Library/Logs/com.talkmate.app` |
| Linux   | `~/.local/share/com.talkmate.app`                | Inside the data folder            |

Providers and paired devices keep their own copies. Delete those there.

## Permissions

| Permission                           | Why TalkMate asks                                                                                  |
| ------------------------------------ | -------------------------------------------------------------------------------------------------- |
| Microphone                           | To hear your dictation                                                                             |
| Accessibility (Mac)                  | To type for you, use hotkeys and read text around the cursor                                       |
| Screen recording (Mac)               | For Draw, Screenshot recognition and Send active window picture                                    |
| System audio (Mac)                   | To lower other apps' sound while you dictate with Muffle. This audio is never saved or transcribed |
| Local network                        | To reach paired devices                                                                            |
| Allow Full Access (iPhone and iPad)  | To let the keyboard use the microphone, network and settings it shares with the app                |
| Speech recognition (iPhone and iPad) | To transcribe on the device while TalkMate's own model loads                                       |
| Camera (iPhone and iPad)             | To scan a pairing code                                                                             |

## Network connections

These requests don't include your audio, dictations, Vocabulary or Shortcuts. Every server you contact can see your IP address.

| Destination                                     | When                                                                                               | What it receives                                                                                                 |
| ----------------------------------------------- | -------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| `gettalkmate.com`                               | Desktop update checks at launch and hourly, while Automatic updates is on                          | Version, system and any preview code you entered                                                                 |
| `gettalkmate.com`                               | At launch and once a day in the desktop app                                                        | A random installation ID, to count active installations. The ID and time are kept for three months               |
| `gettalkmate.com`                               | At launch and once a day, only if you saved a licence key                                          | The licence key                                                                                                  |
| `gettalkmate.com`                               | Up to every six hours, for the signed model list                                                   | Nothing extra                                                                                                    |
| `itunes.apple.com`                              | On iPhone and iPad, at most hourly                                                                 | A request for the latest App Store version. If it is newer, TalkMate asks `gettalkmate.com` whether it is urgent |
| `gettalkmate.com`                               | On iPhone and iPad, in builds with [screen updates](verify.md#models-and-iphone-screens) turned on | A random ID, the current screens, any crash error and the screen preview code if you entered one                 |
| `huggingface.co` and its download servers       | When you download a model or TalkMate adds the vocabulary helper to Cohere Transcribe 2            | The model requested                                                                                              |
| `raw.githubusercontent.com` or `api.github.com` | When you open Usage                                                                                | A request for a public price list                                                                                |

If you use an online provider, TalkMate also contacts it to check your key, list models and process requests. API keys use `api.openai.com`, `generativelanguage.googleapis.com` and `api.anthropic.com`. Signing in with an AI subscription also contacts that provider's sign-in and download servers. Claude Code and Antigravity run as separate programs with their own connections.

## Check it yourself

1. Use sample text and recordings, never private ones.
2. Download the models you need. Choose on-device models for both Speech and Cleanup.
3. Disconnect from the internet, then dictate. It should still work.
4. Reconnect and watch TalkMate and `talkmate-server` in a network monitor. Compare the destinations with the table above.
5. Choose an online provider and dictate again. You should see connections to that provider.

A network monitor shows destinations, but not what is inside encrypted requests. For that, read the code. The website and its backend are private, so you can't check from this repository what they keep.

Good places to start in the code are [desktop connections to the website](../src-tauri/src/lib.rs), [the daily count](../src-tauri/src/installation.rs), [window text](../src-tauri/src/insertion/window_text.rs), [device sync](../src-tauri/src/network_sync/mod.rs), [iPhone API requests](../ios/Packages/TalkMateCore/Sources/TalkMateCore/PersonalAPI.swift) and [ServeMate's providers](https://github.com/MatesWorld/ServeMate/tree/main/src).
