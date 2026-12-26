# TalkMate for iOS Glossary

The names for the iOS app's parts. Use them in code, comments, VoiceOver labels, PRs and when talking with Anshy. Names both apps share, such as **Shortcut**, are in the root `GLOSSARY.md`. Where a name there also appears here, this file's meaning wins for iOS.

Each term has one name. Words under _Avoid_ are old or rejected names. When we agree on a new name, add it here. The keys (Shift, Delete, Space, Return, 123, Emoji, Globe) keep Apple's names.

## Keyboard Bar

**Keyboard Bar**:
The row above the keys.
_Avoid_: dictation bar, suggestion bar, TalkMate Bar

**Hide Keyboard Button**:
The short plain bar above the **Keyboard Bar** on iPhone. A tap on it, or a swipe down on the bar, hides the keyboard.
_Avoid_: handle

**Options Button**:
The four-squares button at the leading end of the **Keyboard Bar**. It shows the **Options Row**, and turns into a **Back Button** while the row shows.
_Avoid_: More, menu button

**Options Row**:
The **Recent Dictations Button**, **Shortcuts Button** and **Clipboard Button**, shown in place of the **Suggestions** after the **Options Button** is pressed.
_Avoid_: lists' buttons

**Recent Dictations Button**:
The icon-only clock button in the **Options Row**. It opens the Recent Dictations **Options Screen**.
_Avoid_: History

**Shortcuts Button**:
The icon-only bolt button in the **Options Row**. It opens the Shortcuts **Options Screen**.

**Clipboard Button**:
The icon-only clipboard button in the **Options Row**. It opens the Clipboard **Options Screen**.

**Talk Button**:
The round microphone button at the trailing end of the **Keyboard Bar**. A tap starts a hands-free dictation; holding it dictates until the finger lifts. All dictation runs in the keyboard, on the **Dictation Screen**. When it cannot dictate, the **Keyboard Bar** says why, and a tap shows the reason on the **Dictation Screen**, whose top right button opens TalkMate at the step still missing or tries again.
_Avoid_: Dictate Button (the desktop's name), mic button, Start button

**Suggestions**:
Up to three word guesses in the middle of the **Keyboard Bar**. A matching **Shortcut** shows two choices, the quoted text to keep and the highlighted text to insert.

**Back Button**:
Any ‹ button: the **Options Button** while the **Options Row** shows, the one on an **Options Screen**, and the one beside Search emoji on the emoji keyboard.
_Avoid_: Hide options, Back to keyboard, Letters

## While dictating

**Dictation Screen**:
What takes the whole keyboard, at its height, while a dictation is active: the **Cancel Button** top left, one round button top right (a spinner, the **Done Button**, Talk to try again, Retry to transcribe the same recording again after no speech model could hear it, or Open at a setup step), the waveform's ten dots in the middle, two lines under them saying what is happening, and the globe bottom left where iOS shows none. When the dictation ends, the keys come back.
_Avoid_: Dictation Capsule (the old waveform in the **Keyboard Bar**), floating overlay, Live Transcript (removed)

**Cancel Button**:
The ✕ at the top left of the **Dictation Screen**. It throws the dictation away, or closes a message, and brings the keys back.
_Avoid_: Cancel dictation

**Done Button**:
The ✓ in the accent colour at the top right of the **Dictation Screen** while listening, right over the **Talk Button**. It stops the dictation and inserts the text.
_Avoid_: Stop button, Stop dictation

**Send Button**:
The ↑ beside the **Done Button** on the **Dictation Screen** while listening. It stops the dictation, inserts the text and presses Return. It shows only in a field whose Return key says send, go or search: a keyboard cannot tap an app's own send button.
_Avoid_: Paste and send (the desktop's shortcut)

**Auto-send**:
The switch in Settings › Dictation, off by default. On, Return is pressed after every dictation, in the fields where the **Send Button** shows.

## Options Screens

**Options Screen**:
The list that opens over the keys from an **Options Row** button: Recent Dictations, Shortcuts or Clipboard. Below the list sit a **Back Button**, the **Search Field** and, for Shortcuts, the **New Button**.
_Avoid_: Bar Menu (the desktop's name), panel, list

**Search Field**:
The field on an **Options Screen** that the keys type into to filter its list.

**New Button**:
The ＋ button on the Shortcuts **Options Screen**. It opens the **Shortcut Screen** to add a **Shortcut**. VoiceOver says "Add shortcut".
_Avoid_: New shortcut button

**Shortcut Screen**:
The screen where the user adds or edits a **Shortcut**, titled "Add shortcut" or "Edit shortcut". Once "When I say or type" has text, the keyboard icon in it opens "When I type". ✕ removes "When I type", and the spoken phrase works for typing again. Its buttons are the Shortcut Screen's **Cancel Button**, **Delete Button** and **Save Button**.
_Avoid_: form

**Delete Button**:
The red trash button on the **Shortcut Screen**, beside the Shortcut Screen's **Cancel Button**. It deletes the **Shortcut** being edited.

**Save Button**:
The button at the trailing end of the **Shortcut Screen**. It reads "Save" for a **Shortcut** being edited and "Add shortcut" for a new one.

The Shortcut Screen's **Cancel Button** is the ✕ that leaves the **Shortcut Screen** without saving. Always name it with "Shortcut Screen's" so it is not mixed up with the dictation's **Cancel Button**.

## Vocabulary and Shortcuts

**Add word**, **Add shortcut**:
The sheets that add a word or a **Shortcut**. They are titled "Edit word" and "Edit shortcut" for a saved one. Correct a misspelling puts the misspellings on the left and what they become on the right. In a **Shortcut**, the keyboard icon ("Type something shorter") opens "When I type".
_Avoid_: Add to Vocabulary

## Settings

**Finish setup**:
The dark banner at the top of Settings while a model this iPhone needs is still to download or the keyboard is not set up, and the page it opens, which lists only what is left. The banner goes once nothing is left. A job that a provider does with the user's **API keys** needs no model, and neither does cleanup while AI Text Cleanup is off.

## Writing styles

**very casual**, **Casual**, **Formal.**:
The three writing styles, from least to most formal. Each name is written in its own style, exactly as here. They are S1-mini's semi-casual, semi-formal and formal modes; **Casual** is the default.
_Avoid_: Semi-casual, Semi-formal (what the user reads)

## Using a computer's models

**Connected Computer**:
A computer of the user's that this iPhone is connected to. While **Use computer** is on, it is reachable, and what it has chosen works, its **ServeMate** runs a dictation's speech and cleanup models, with what the computer has chosen; otherwise the iPhone does all of it, with its own models or its own **API keys**. The user connects by scanning the computer's **Pairing Code** in Settings › Computer, and sees it only as "your computer".
_Avoid_: TalkMate Host, host, server (in what the user reads)

**Use computer**:
The switch in Settings › Computer, under the **Connected Computer**'s name and status. On by default, and on again for each new pairing. Off, the computer stays paired, but every dictation, Retry and **Re-transcribe** uses only the iPhone, with its own models or its own **API keys**, and never asks the computer. Only the user changes it: a computer that does not answer never turns it off.

**On the computer**:
The card in Settings › Computer, under **Use computer**, while the **Connected Computer** answers. It shows and changes the computer's own Speech and Cleanup, and its Models page downloads or removes the computer's models. An API model shows only while the computer uses it, since only the computer's owner can choose one. Each change is the computer's, so it changes for every device that uses it, and a removal asks first.

**The computer's API model**:
An API model that the **Connected Computer**'s owner chose for its Speech or Cleanup. Every paired device uses it, and only the owner changes it. The key never leaves the computer: the device sends audio and text there, and the computer asks the provider.
_Avoid_: shared API credits, shared keys

**Forget computer**:
The red button in Settings › Computer. It removes the pairing from this iPhone and tells the computer if it is reachable. To use the computer again, the user scans a new **Pairing Code**.
_Avoid_: Disconnect, Unpair

## API keys

**API keys**:
The page in Settings where the user adds and removes their own OpenAI, Gemini or Claude key. It says what uses each key, and its Cost and privacy page says what a key costs and sends; the **Model Picker** chooses what uses it. A key is kept in this device's Keychain, shared with the keyboard, and never shown again. The keys work only while no **Connected Computer** does the work. A request that fails falls back to the iPhone's own models, never to another paid provider.
_Avoid_: personal API, BYOK (in what the user reads)

**Model Picker**:
The sheet that opens from Speech model in Settings › Dictation or from Model in Settings › AI Text Cleanup. It lists the iPhone's own models under On this iPhone, then, for cleanup, the **ChatGPT plan** under With your ChatGPT plan, then the **Provider Cards** under With your API key. One card is chosen among them all. While a provider is chosen, the iPhone's own saved model runs if the provider fails. Choosing one of the iPhone's own models stops using the provider for that job only.

**Provider Card**:
OpenAI, Gemini or Claude in a **Model Picker**. Claude is only for cleanup. Without a key, it opens **Add key**. The chosen card shows **Live** for speech or the provider's model for cleanup. Gemini speech also shows **Transcription**.

**ChatGPT plan**:
The plan of the ChatGPT account the user signs in to, used for **AI Text Cleanup** in place of an API key. It is offered only in a build with `CHATGPT_SIGN_IN` on. The user connects it from its card in the cleanup **Model Picker** or from **API keys**: **Connect ChatGPT** says what is sent, then OpenAI's own page signs them in. Only text goes to it, never a recording, and nothing goes through TalkMate's servers. The sign-in is kept in this device's Keychain, shared with the keyboard so a dictation can be cleaned, and is never synced. Cleanup counts towards the plan's usage, which the user sees and limits at OpenAI through Manage usage. A cleanup it cannot do falls back to the iPhone's own model, never to an API key. Disconnect in **API keys** signs out on this device at once, online or not, asks OpenAI to end the sign-in and changes nothing else. When OpenAI cannot confirm it, API keys says so with the way to ChatGPT's own settings. After a disconnect only the IDs OpenAI gave the connection stay, never a token or the address, so the same account connects again without a new registration at OpenAI.
_Avoid_: ChatGPT key, ChatGPT login, subscription (in what the user reads)

**Connect ChatGPT**:
The sheet that connects the **ChatGPT plan**. It says what cleanup sends and what it never sends before anything is sent. Continue with ChatGPT opens OpenAI's sign-in in the system browser. When this device was connected before, it signs in to that account again, and Use a different account connects any other in its place. Signed in, the plan cleans up. The first time, the sheet says so with Got it; later sign-ins close it. Closed, declined or failed, nothing changes.

**Transcription**:
How Gemini handles live speech and recordings. **Smart** is the default. Gemini cleans up the words and can follow spoken edits in the same request. **Verbatim** lets the user choose a separate cleanup model or turn off **AI Text Cleanup**. A **Connected Computer** uses its own choice.

**Add key**:
The page that takes a provider's key. Saved from a **Model Picker**, the key is used at once for that job only. Saved from **API keys**, it is used for nothing until the user chooses it.

**Live**:
The switch on the chosen **Provider Card** for speech, on by default. On, the provider hears the recording while the user speaks. Off, the recording is sent when the user stops. Retry and **Re-transcribe** always send the recording once it is over.

**Price list**:
The public list of providers' prices that Usage reads for its API estimate. TalkMate downloads it when Usage opens and a key has been used, at most once a day, and keeps the last good copy. A request whose model the list does not price shows no cost. Gemini speech is priced by the tokens Gemini counts, so a recording without a count shows none. Never named to the user.
_Avoid_: cloud prices, built-in prices

**Signed list**:
The list of each provider's cleanup models, of the cleanup instructions and of the **Keyboard look** that TalkMate downloads from the website, at most every six hours, and uses only when its signature is right. A look that finds no list to trust is tried again after five minutes. TalkMate and the keyboard share one copy. A provider's models come from it once it is newer than the models built into the app, and the provider's standard model and the user's saved choice stay while the list still has them. Never named to the user.
_Avoid_: catalogue, remote config

**Keyboard look**:
The keyboard's colours, sizes, button icons and the order of the **Options Row**. The one built into the app is `keyboard-look.json`. A newer one in the **Signed list** changes them without an App Store release, each value only within the limits written in `KeyboardLook`: one outside them keeps the built-in value. It cannot add, remove or hide a button, or change words or what anything does. The keyboard reads it once as it starts, so a new one shows the next time iOS starts the keyboard. Never named to the user.
_Avoid_: theme, skin

## Update Prompt

The **Update Prompt** of the root glossary. On iPhone it is a sheet at the bottom with "Update now" above "Not now". On iPad it is a centred dialog with the two side by side. "Update now" opens TalkMate's App Store page. It appears only when TalkMate opens or returns to the front with nothing else on screen: never in setup, during a dictation, while a text field has the keyboard, over a sheet or dialog, after a link opened TalkMate, or after the App Store rating prompt was asked for.

## Running the models in the keyboard

**GPU page**:
A hidden web page in the keyboard or TalkMate that runs the speech model and the cleanup model on the iPhone's GPU through WebGPU. Each has its own page. The page runs only on screen. If it cannot run a model, the native copy runs it. TalkMate closes its page after each Re-transcribe. Never named to the user.
_Avoid_: WebGPU bench, web engine, engine page

## Inserting text

A finished dictation goes in at the cursor, wherever it is then. If the keyboard is hidden by then, the text is only saved in History. A recording the keyboard could not transcribe before it hid waits for its text, which is saved in History once the keyboard next appears.

## Recordings

**Recording**:
A dictation's audio, kept on the iPhone as the desktop keeps it: for as long as Settings › Dictation › **Keep recordings** says: 1, 3, 7 or 30 days, 3 unless changed. History keeps a dictation 30 days, so the desktop's Forever is not offered. Deleting a dictation deletes its recording. Cancel throws it away. One no speech model could hear waits for its text: Retry on the **Dictation Screen** tries it again at once, and otherwise it is transcribed into History when the keyboard next appears. Closing the message, leaving the field or hiding the keyboard only takes Retry away.

**Re-transcribe**:
Runs a saved recording again from its menu in History on Home or in Recent Dictations on the keyboard. Both appear only while the recording is available. It uses the current speech model, AI Text Cleanup setting and **Connected Computer**. The new text replaces the old text in History and keeps its date. Nothing is inserted.
_Avoid_: Retry (the **Dictation Screen**'s button for a dictation that failed), redo
