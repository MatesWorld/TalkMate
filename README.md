# TalkMate

TalkMate lets you dictate across your devices. Speak in any app and it types the text for you, using models on your device, your own computer or an AI provider you choose.

TalkMate is source-available. You can inspect the code, test it and make private changes.

## Download

| Device          | Requires                                    | Get it                                                                    |
| --------------- | ------------------------------------------- | ------------------------------------------------------------------------- |
| Mac             | Apple silicon, macOS 14 or later            | [Download for Mac](https://gettalkmate.com/download?platform=mac)         |
| Windows         | 64-bit Intel or AMD PC, Windows 10 or later | [Download for Windows](https://gettalkmate.com/download?platform=windows) |
| iPhone and iPad | iOS or iPadOS 26 or later                   | [App Store](https://apps.apple.com/app/id6826575436)                      |

Linux has no official download. You can [build it yourself](docs/build.md#linux).

The Windows installer has no publisher signature, so Windows may warn you about it. [Check your download](docs/verify.md) before you run it.

## Your data

With on-device models and device sync turned off, your audio and text stay on your device. If you choose an online provider for speech, it receives your audio. If you choose one for AI Text Cleanup, it receives your text and may receive some surrounding text.

No account is needed. Paired devices sync directly with each other. TalkMate accounts and cloud sync have ended.

[See what is stored, what is sent and where](docs/privacy.md).

## Build and test

You can build TalkMate without an account, signing key or other credentials. Start with the [build guide](docs/build.md). It includes [ServeMate](https://github.com/MatesWorld/ServeMate), which runs the speech and text models on desktop.

The website, its backend and the release signing keys are private. Local dictation doesn't depend on them after the models download.

## Licence

The [TalkMate Community Licence](LICENSE) covers official downloads and copies you build yourself.

TalkMate is free for personal use and for work, including paid client work. Organisations of any size can deploy it internally. No activation is required.

Existing written agreements take precedence for the uses they cover.

Your TalkMate terms cover the bundled copy of ServeMate when you use it through TalkMate. Running ServeMate separately or connecting another app is subject to the [ServeMate Community Licence](https://github.com/MatesWorld/ServeMate/blob/main/LICENSE).

External redistribution, resale, hosting for third parties and integrating TalkMate into another product require [separate written permission](mailto:support@gettalkmate.com).

Third-party code, fonts, models and data keep their own terms. See the [desktop notices](src-tauri/resources/third-party-licenses.txt), [iOS notices](ios/Resources/Notices), [font licences](src/assets/fonts), [Handy licence](src-tauri/THIRD-PARTY-LICENSES/handy-LICENSE) and [Hex sources](HEX_SOURCES.md).

## Reports and suggestions

We welcome [bug reports and suggestions](https://github.com/MatesWorld/TalkMate/issues/new). Leave out private information, including recordings and transcripts. We do not accept outside code or documentation changes.

[Report security issues privately](SECURITY.md).
