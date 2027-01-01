# TalkMate Glossary

The names for TalkMate's parts, for the desktop app and for what both apps share. Use them in code, comments, PRs and when talking with Anshy. The iOS app's names are in `ios/GLOSSARY.md`.

Each term has one name. Words under _Avoid_ are old or rejected names. When we agree on a new name, add it here.

## Both apps

**AI Text Cleanup**:
The AI that improves a transcription using the user's chosen model or provider.

**Vocabulary**:
The user's own terms, which guide recognition to find them.
_Avoid_: Personal Vocabulary

**Shortcut**:
A saved phrase that expands into text when spoken or typed. A **Typed version** replaces the phrase for typing only; the editor calls it "When I type". Misspellings apply only to speech.
_Avoid_: Voice Shortcut

**Hotkey**:
A key or combination of keys that runs an action, configured in Settings › Hotkeys.
_Avoid_: keyboard shortcut

**Spoken Formatting**:
The setting that turns spoken punctuation, line breaks and numbers into text, with no AI: "comma" becomes ",", "new line" a line break, "twenty five" "25". Off by default.

**Copy Fallback Modal**:
The panel that keeps a dictation when TalkMate cannot safely paste it. Your previous clipboard stays intact unless you choose Copy. The panel shows up to six lines, then fades and scrolls. Copy takes the whole text and every **Screenshot**, also after a **Partial paste**. Each numbered thumbnail can also be dragged into another app. The save shortcut saves the dictation to Notes. Once either is done, the panel closes and a toast in its place says so.

**Partial paste**:
A paste of a dictation with **Screenshots** that stopped part way, because the app stopped reading the clipboard or focus moved. The **Copy Fallback Modal** then offers the whole dictation again. A partial paste never sends.

**ServeMate**:
The program that runs speech and text models on a computer the user owns. It supports local models, AI subscriptions and API keys. TalkMate sends it audio or text and gets the result back. It has its own repository, which TalkMate pins as the submodule `server/`, and holds none of TalkMate's own rules. Its first name, "TalkMate Server", stays where the system looks for it: the program file TalkMate ships it as (`talkmate-server`) and the app's folder for it.
_Avoid_: TalkMate Server, helper, host

**Server Key**:
The owner's secret for a **ServeMate**: what the owner's own programs send to use it. The server shows it when it starts. It never shows in TalkMate.
_Avoid_: password

**Pairing Code**:
A one-time code that works for two minutes. Turn on **Network access** in Settings › Devices on the computer and choose **Add device**. **iPhone or iPad** shows a QR code to scan, with the six digits under it. **Computer** shows the digits alone.
_Avoid_: PIN, invite

**Device Key**:
The secret a device gets in trade for a **Pairing Code**, from a **ServeMate** or a computer it pairs with for **Network access**. The device sends it with every request. Disconnecting or removing the device ends it.
_Avoid_: token

**Network access**:
The switch in Settings › Devices that lets paired devices sync directly over Wi-Fi, a cable or a VPN. It starts off. New pairs sync Shortcuts, Vocabulary, notes, Recent Dictations and the **Clipboard list**. Each pair shares one set of switches. Computer transcription starts off.

**Writing style**:
How formal **AI Text Cleanup** writes, from the least formal: **very casual** (less caps, less punctuation), **Casual** (caps and punctuation) and **Formal.** (caps, punctuation and full words). In code they are `semi_casual`, `semi_formal` and `formal`; an old saved `casual` reads as very casual.
_Avoid_: Friendly, Professional

**Automatic styling**:
The **ServeMate** setting that makes the **Writing style** follow the **Category** of the place the user dictates in. On by default. Off, or where TalkMate cannot tell, the place counts as Everything else.

**Category**:
The kind of place a user dictates in: **Email**, **Work chat**, **Personal chat** or **Everything else**. Each has its own **Writing style**; Everything else's is the Writing style setting itself.
_Avoid_: kind, destination type

**Apps and websites**:
The **ServeMate** window that lists the apps and websites dictated in, with TalkMate's guess of each one's **Category** and the owner's own choice. A website's choice comes before its browser's.

**Update Prompt**:
The dialog or sheet that says an update is ready: "Update available". On desktop it shows once the update has downloaded, on iPhone and iPad once the version is on the App Store. "Not now" hides it for a week for that version, or a day for an **Urgent** one.
_Avoid_: update dialog (that is the plain dialog of a manual check), update toast

**Automatic updates**:
The desktop setting, on by default, that lets TalkMate check for updates, download them, show the **Update Prompt** and install a downloaded update when it quits. Off, only "Check for updates" checks, and nothing installs until "Update & restart".
_Avoid_: update checks

**Urgent**:
A version the website marks as one to install soon. Its **Update Prompt** comes back a day after "Not now".

**Hillside**:
The picture of a woman resting on a flowered hillside (`meadow-welcome.webp`), shown in the **Setup Assistant**'s welcome and in the **Update Prompt**.

## Desktop

**TalkMate Bar**:
The small pill at the edge of the screen between dictations. It opens on hover into the **Bar Buttons**. It starts at the bottom. Choose another edge in Settings › General. Show or hide it in General, or with its hotkey. The default hotkey is Left Alt+B on Windows, Option+B on Mac and Alt+B on Linux.

**Bar Buttons**:
The three buttons on the open **TalkMate Bar**, in order from left to right or top to bottom, are the **Microphone Button**, **Recent Button** and **Shortcuts Button**.

**Microphone Button**:
The **Bar Button** that switches microphones.

**Recent Button**:
The middle **Bar Button** opens **Recent**.

**Recent**:
The **Bar Menu** of dictations and copied text, newest first. A microphone or clipboard icon shows the source. Linux lists only dictations.

**Clipboard list**:
The texts the user copied while the **TalkMate Bar** was turned on, newest first: text only, each text once, at most 50.

**Shortcuts Button**:
The **Bar Button** that opens the Shortcuts **Bar Menu**.

**Bar Menu**:
The list a **Bar Button** opens to choose a microphone or paste from **Recent** or Shortcuts.

**Dictation Capsule**:
The floating overlay that replaces the **TalkMate Bar** while recording, transcribing, cleaning or pasting. It has two looks, chosen in the Indicator setting: the **Classic Capsule** and the **Orb Capsule**.

**Classic Capsule**:
The **Dictation Capsule**'s classic look: a pill with a waveform. The "Capsule" choice of the Indicator setting.

**Orb Capsule**:
The **Dictation Capsule**'s orb look. The "Orb" choice of the Indicator setting.

**Draw**:
Marking the screen while dictating on Mac and Windows. In Push to talk or Hands-free, hold the **Draw hotkey** and move the pointer to draw. Release it and draw again within 0.8 seconds to add another stroke to the same **Screenshot**. After a pause, TalkMate adds the screenshot to the dictation. Tapping the shortcut or typing alone takes no screenshot.
_Avoid_: Draw mode, annotate

**Draw hotkey**:
The hotkey held to **Draw**. It defaults to Shift. In Hotkeys, under Hands-free, users can choose modifier keys or a side mouse button, or remove the hotkey.

**Screenshot**:
A marked picture of the screen that **Draw** adds to a dictation. TalkMate numbers screenshots in the text as `[image 1: A]`, `[image 2: B]` and so on. The letter matches the mark and stays with it if another screenshot is removed. It saves, syncs and deletes them with the dictation. A copy saved to Notes belongs to the note. TalkMate pastes the screenshots first, then the text. It never sends screenshots to AI.
_Avoid_: image attachment

**Always paste and send**:
The setting that presses Enter after every dictation, under Paste and send in Settings › Hotkeys. With **Screenshots**, Enter comes only after everything pastes.
_Avoid_: Auto-send

**Stop Phrase**:
A phrase the user says to end a hands-free dictation. It is left out of the pasted text. Off by default; the user turns it on and sets it in Settings › Hotkeys, under Cancel.

**Write for me**:
The way to ask for text instead of dictating it. By default, start dictating, then press W after you start speaking. TalkMate keeps everything you’ve said and continues listening for the request. With Push to talk, release the dictation shortcut to finish. With Hands-free, press the same shortcut again or click ✓. Before speech starts, W stays available to the app you’re using. A custom shortcut can still start Write for me directly. The tray menu and the **Write Editor**'s indicator also listen hands-free. Escape or cancel stops it. While it listens and writes, it shows in the **Dictation Capsule**, with the request in a card beneath it. The card says what to say until speech is heard, then that it is listening, and shows the words with live transcription. Clicking that card while it listens types the request in the **Write Editor** instead. TalkMate cleans a spoken request using the user's dictation settings, centres it in the card and starts writing immediately. A typed request is used as typed. TalkMate automatically picks a fast writing model from a connected provider, independently of AI Text Cleanup. Without a writing provider, the menu and Hotkeys hide Write for me. It writes new text, changes the selected text, or answers a question about it. It can also read text selected where nothing can be typed, such as a web page, but never a password field. Nothing is typed until the user chooses Replace on the **Write Card**, and it never sends.

**Write Card**:
The card that shows **Write for me**'s result, an answer, or why nothing was written, in the **Copy Fallback Modal**'s chrome. It quotes the request on up to two lines, with a pencil to edit it, and has one button. A notice is centred beneath it and does not repeat the request. A result grows to show up to ten lines, then scrolls. Replace shows only for a rewritten selection the user can still edit. Everything else is copied. If the selection changed before Replace, the card shows the result again with Copy. It never takes the keyboard from the user's app.

**Write Editor**:
The editable request field beneath the **Dictation Capsule**. Click the request card while listening or the pencil on a **Write Card** to open it. Enter or ✓ runs the typed request. Push to talk or Hands-free puts the new words where the caret is, keeping the text on both sides, or in place of the text selected in the request, as typing would. A request just opened has its caret at the end. The combined request then runs automatically. The indicator lets the user say the whole request again. Cancelling the added dictation, silence or a transcription failure brings back the typed request, with its caret or selection. Escape or a click elsewhere closes the editor. In code it is `write_editor`.
_Avoid_: Write Box, composer

**Setup Assistant**:
The whole first-run flow that sets TalkMate up, from the welcome to the practice dictation. The Help menu shows it as "Setup assistant". It is not the setup modal, which shows after an update.
_Avoid_: onboarding screen, onboarding flow

**Your AI**:
The step of the **Setup Assistant**, and of setup on iPhone and iPad, headed "Bring your own AI", where the user can connect ChatGPT, Claude or Gemini with a subscription or an API key. TalkMate then picks the models itself: speech and cleanup in one request where the connection offers it, cleanup alone after local speech otherwise, and Fast where a model has it. Not now keeps local models. Everything it sets can be changed later in Settings.

**Focused Insertion Snapshot**:
The focused field, selection and nearby text. TalkMate uses the starting snapshot for cleanup. On Windows and macOS, you can choose the field while speaking. TalkMate checks the field when you finish and again just before pasting. Some pages handle Paste even when their editor lacks focus. If TalkMate cannot safely paste or the app never reads the text from the clipboard, it shows the **Copy Fallback Modal**.
