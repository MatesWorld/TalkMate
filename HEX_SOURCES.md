# Code from Hex

TalkMate copies or adapts some code from Hex (https://github.com/anomalyco/hex,
MIT licence). One line per piece: our path, the Hex path, the Hex commit, and
whether it is copied (unchanged) or adapted (rewritten for TalkMate).

- `core/src/hex/spoken_formatting.rs`, Hex `src/dictation/spoken_formatting.rs`, `f6edaaef2ae76c3272b79511641956d54fae2121`, copied
- `core/src/hex/spoken_symbols.rs`, Hex `src/dictation/spoken_symbols.rs`, `f6edaaef2ae76c3272b79511641956d54fae2121`, copied
- `core/src/hex/stop_phrase.rs`, Hex `src/dictation/stop_phrase.rs`, `f6edaaef2ae76c3272b79511641956d54fae2121`, copied
- `core/src/hex/voice_prompt.rs`, Hex `src/dictation/voice_prompt.rs` (lines 134 to 197 only), `f6edaaef2ae76c3272b79511641956d54fae2121`, copied
- `core/src/hex/itn.rs`, Hex `src/dictation/cleanup/v2/itn.rs`, `f6edaaef2ae76c3272b79511641956d54fae2121`, copied
- `core/src/hex/itn_tests.rs`, Hex `src/dictation/cleanup/v2/itn_tests.rs` (number cases only), `f6edaaef2ae76c3272b79511641956d54fae2121`, copied
- `src-tauri/src/stop_phrase.rs`, Hex `src/recognition/stop_phrase.rs`, `f6edaaef2ae76c3272b79511641956d54fae2121`, adapted
- `src-tauri/src/audio_toolkit/audio/first_sound.rs`, Hex `src/dictation/audio/first_audio.rs`, `0d798b8`, adapted
- `src-tauri/src/audio_toolkit/audio/airpods.m` and `airpods/macos.rs`, Hex `src/audio/airpods_stereo/hal.rs` and `src/microphone_activity.rs`, `32942163770fc1299732166903364961febd6fa6`, adapted
- `src-tauri/src/audio_toolkit/audio/airpods.rs`, Hex `src/audio/airpods_stereo/state.rs`, `traits.rs` and `volume.rs`, `32942163770fc1299732166903364961febd6fa6`, adapted
- `src-tauri/src/audio_toolkit/audio/release_tail.rs`, Hex `src/dictation/release_tail.rs`, `ed21914` (file read at `f6edaae`), adapted
- `src-tauri/src/audio_toolkit/audio/speech_level.rs`, Hex `src/transcription/pause_segmenter.rs` (`SpeechFrames`) and `src/transcription/engine/pause_chunks.rs` (`speech_level`), `ed21914` (files read at `f6edaae`), adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/ReviewPrompt.swift`, Hex `ios/HEXMobile/ReviewPrompt.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/MicrophoneRoute.swift`, Hex `ios/HEXShared/MicrophoneChoice.swift` and `ios/HEXShared/AudioSessionControlling.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/TalkMateKeyboard/KeyboardMicrophone.swift`, Hex `ios/HEXKeyboard/KeyboardWebCapture.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/TalkMateKeyboard/KeyboardDictation.swift`, Hex `ios/HEXKeyboard/KeyboardLocalDictation.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/TalkMateKeyboard/KeyboardViewController.swift`, Hex `ios/HEXKeyboard/KeyboardViewController.swift`, `ios/HEXKeyboard/KeyboardViewController+NeuralLM.swift`, `ios/HEXShared/FullKeyboard/KeyboardLaunchWork.swift`, `ios/HEXShared/FullKeyboard/View/FullKeyboardView.swift`, `ios/HEXShared/FullKeyboard/View/FullKeyboardView+Clipboard.swift`, `ios/HEXShared/FullKeyboard/View/FullKeyboardView+Emoji.swift`, and `ios/HEXShared/FullKeyboard/Engine/FullKeyboardEngine+NeuralLM.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/KeyboardPCMFile.swift`, Hex `ios/HEXShared/StreamingAudioResampler.swift` (`KeyboardPCMFile`), `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/KeyboardMemoryPolicy.swift`, Hex `ios/HEXShared/KeyboardParakeetSettings.swift` (`KeyboardParakeetBudget`) and `ios/HEXKeyboard/KeyboardParakeet.swift` (`reloadAfterWarning`), `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/TalkMateKeyboard/AppleSpeechRecognizer.swift`, Hex `ios/HEXKeyboard/KeyboardSpeech.swift` and `ios/HEXShared/AppleSpeechModule.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/SpeechEngineChoice.swift`, Hex `ios/HEXKeyboard/KeyboardParakeet.swift` and `ios/HEXKeyboard/KeyboardCohereNano.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/TypingDecoder.swift`, Hex `ios/HEXShared/FullKeyboard/TypingDecoder.swift` (`hasPair`, `calibratedPairCost`, `tapCostMatrix`), `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/RetroactiveWordRepair.swift`, Hex `ios/HEXShared/FullKeyboard/RetroactiveWordRepair.swift`, `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+Context.swift`, and `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+TokenPolicy.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/DeleteWordSwipe.swift`, Hex `ios/HEXShared/FullKeyboard/DeleteWordSwipe.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/KeyboardFieldRouting.swift`, Hex `ios/HEXShared/FullKeyboard/KeyboardFieldKind.swift`, `ios/HEXShared/FullKeyboard/ShiftStateMachine.swift` (`KeyboardFieldRouting`), and `ios/HEXShared/FullKeyboard/KeyboardNumberPad.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/KeyHapticDriver.swift`, Hex `ios/HEXShared/FullKeyboard/CoreHapticsKeyTickDriver.swift` and `ios/HEXShared/FullKeyboard/View/FullKeyboardView.swift` (`keyTickStyle`, `keyTickIntensity`), `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/TalkMateKeyboard/TypingKeyboardView.swift`, Hex `ios/HEXShared/FullKeyboard/KeyboardNumberPad.swift`, `ios/HEXShared/FullKeyboard/KeyboardKeyPlaneView.swift` (`drawNumberPadKey`, delete-slide gesture), and `ios/HEXShared/FullKeyboard/View/FullKeyboardView.swift` (haptic tick wiring), `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/PhoneKeyboardRows.swift`, `ios/TalkMateKeyboard/PadKeyboardLayout.swift` and `ios/TalkMateKeyboard/TypingKeyboardView.swift`, Hex `ios/HEXShared/FullKeyboard/KeyboardLayout.swift` (iPhone rows, bottom key spacing and iPad measurements), `0e62371a735aeb4715058f918c1f94ab658f70f1`, adapted
- `ios/TalkMateKeyboard/TypingKeyboardView.swift`, Hex `ios/HEXShared/FullKeyboard/FullKeyboardPalette.swift`, `ios/HEXShared/FullKeyboard/KeyboardKeyPlaneView.swift` and `ios/HEXShared/FullKeyboard/ReturnKeyStyle.swift` (typing key colours, labels and actions), `0e62371a735aeb4715058f918c1f94ab658f70f1`, adapted
- `ios/TalkMateApp/Screens/SettingsView.swift`, Hex `ios/HEXMobile/Settings/KeyboardSettingsPage.swift` (haptic strength selector, preview tick, and Labs whole-line typing toggle), `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/Resources/emoji-index-en.txt`, Hex `ios/HEXShared/FullKeyboard/Emoji/emoji-index-en.txt`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, copied
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/Resources/emoji-search.txt`, Hex `ios/HEXShared/FullKeyboard/Emoji/emoji-index-{en,es,de,nb}.txt`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted by `ios/Scripts/build-emoji-search.mjs`
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/DictationUndo.swift`, Hex `ios/HEXShared/FullKeyboard/DictationUndo.swift` and `ios/HEXShared/FullKeyboard/View/FullKeyboardView.swift` (`undoPlan`), `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/KeyboardClipboard.swift`, Hex `ios/HEXShared/FullKeyboard/KeyboardClipboard.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/EmojiSuggester.swift`, Hex `ios/HEXShared/FullKeyboard/Emoji/EmojiLibrary.swift` and `ios/HEXShared/FullKeyboard/Emoji/EmojiSuggester.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/TalkMateKeyboard/KeyboardBarView.swift`, Hex `ios/HEXShared/FullKeyboard/KeyboardStripView.swift` (Undo dictation pill, Paste / Code from Messages pills, Allow Paste notice, emoji suggestion slots), `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/TypingLMTokenizer.swift`, Hex `ios/HEXShared/FullKeyboard/NeuralLM/TypingLMTokenizer.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/TypingLMScoring.swift`, Hex `ios/HEXShared/FullKeyboard/NeuralLM/TypingLMScoring.swift` and `ios/HEXShared/FullKeyboard/NeuralLM/KeyboardNeuralLM.swift` (`wholeWords`, `logProb`), `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/TypingLMModelStore.swift`, Hex `ios/HEXShared/FullKeyboard/TypingLMModelStore.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/TypingDecoder+NeuralLM.swift`, Hex `ios/HEXShared/FullKeyboard/TypingDecoder+NeuralLM.swift`, `ios/HEXShared/FullKeyboard/TypingDecoder.swift` (`completions`, `neuralCompletions`), and `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+NeuralLM.swift` (`neuralNextWords`), `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/SwipeNeuralBlend.swift`, Hex `ios/HEXShared/FullKeyboard/SwipeTyping+NeuralLM.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/SwipeTyping.swift`, Hex `ios/HEXShared/FullKeyboard/SwipeDecoder.swift` (`Candidate` `geo`, `lm`, `lmWeight`, `isOwnWord`), `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/TalkMateApp/Adapters/TypingLMDownloader.swift`, Hex `ios/HEXMobile/TypingLMDownload.swift` and `ios/HEXMobile/CleanupV3/CleanupV3Archive.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/TalkMateKeyboard/KeyboardNeuralLM.swift`, Hex `ios/HEXShared/FullKeyboard/NeuralLM/KeyboardNeuralLM.swift`, `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/TalkMateKeyboard/TypingAssistant.swift`, Hex `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+NeuralLM.swift` and `ios/HEXShared/FullKeyboard/RetroactiveWordRepair.swift` (neural completions, next-word predictions, retroactive context, and cache eviction), `49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/LetterHitTargets.swift`, Hex `ios/HEXShared/FullKeyboard/Engine/FullKeyboardEngine+Keys.swift` (`key(at:)`, `personalKey`, `continuationMass`) and `ios/HEXShared/FullKeyboard/TypingDecoder.swift` (`continuations`), `1989fe32b090d925cbaf7b24d005a9d8b388313c`, adapted
- `ios/TalkMateKeyboard/TypingKeyboardView.swift`, Hex `ios/HEXShared/FullKeyboard/Engine/FullKeyboardEngine.swift` (claimed touches in `touchBegan` and `touchMoved`), `1989fe32b090d925cbaf7b24d005a9d8b388313c`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/TypingDecoder.swift`, Hex `ios/HEXShared/FullKeyboard/TypingDecoder.swift` (margins, `calibratedLiteralLM`, `merge`, `missedSpaceReading`, `search`) and `ios/HEXShared/FullKeyboard/TypingDecoder+Policy.swift`, `cf8a0e942ea6f0b1166094db5d47cf6817770601`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/TypingWordList.swift`, Hex `ios/HEXShared/Spelling/HexWordList.swift`, `cf8a0e942ea6f0b1166094db5d47cf6817770601`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/AutocorrectRules.swift`, Hex `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine.swift` (`hasTwoLetterNameEvidence`), `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+TokenPolicy.swift`, `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+SureFixes.swift`, `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+Dictionaries.swift` and `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+Spellings.swift`, `cf8a0e942ea6f0b1166094db5d47cf6817770601`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/Resources/en.hextm`, `en.names`, `en.spellings` and `en.valid`, Hex `ios/HEXKeyboard/TypingModel/` (same names), `cf8a0e942ea6f0b1166094db5d47cf6817770601`, copied
- `ios/TalkMateKeyboard/TypingAssistant.swift`, Hex `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine.swift` (`ownReplacement`, `suggestionSearch`, `merge`), `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+Vocabulary.swift` and `ios/HEXShared/FullKeyboard/TextChecking.swift` (`computeWordValidity`), `cf8a0e942ea6f0b1166094db5d47cf6817770601`, adapted
- `ios/TalkMateKeyboard/KeyboardViewController.swift`, Hex `ios/HEXShared/FullKeyboard/Engine/FullKeyboardEngine.swift` (joining words in `finishWord`), `cf8a0e942ea6f0b1166094db5d47cf6817770601`, adapted
- `ios/Packages/TalkMateCore/Tests/TalkMateCoreTests/SpatialTypingTests.swift`, Hex `ios/HEXMobileTests/AutocorrectEngineTests.swift` (`deli ate`, `specialchsracter` and `seeyoutomorrow`), `cf8a0e942ea6f0b1166094db5d47cf6817770601`, adapted
- `ios/TalkMateKeyboardTests/TypingParityTests.swift`, Hex `ios/HEXMobileTests/TypingPolicyH1Tests.swift` and `ios/HEXMobileTests/AutocorrectEngineTests.swift` (example words), `cf8a0e942ea6f0b1166094db5d47cf6817770601`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/AdaptiveTouch.swift`, Hex `ios/HEXShared/FullKeyboard/AdaptiveTouch.swift` and `ios/HEXShared/FullKeyboard/AdaptiveTouchLabels.swift`, commit not recorded (files present at `cf8a0e942ea6f0b1166094db5d47cf6817770601`), adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/RepeatedTypingWords.swift`, Hex `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+OwnWords.swift` and `ios/HEXShared/FullKeyboard/Autocorrect/LearnedWordsStore.swift`, commit not recorded (files present at `cf8a0e942ea6f0b1166094db5d47cf6817770601`), adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/TypingJournal.swift`, Hex `ios/HEXShared/FullKeyboard/TypingJournal.swift` and `ios/HEXShared/FullKeyboard/TypingJournalLearning.swift`, commit not recorded (files present at `cf8a0e942ea6f0b1166094db5d47cf6817770601`), adapted

- `ios/TalkMateKeyboardTests/AutocorrectBenchmarkTests.swift`, Hex `ios/HEXMobileTests/AutocorrectBenchmarkTests.swift` (English cases, noise and measurements), `4357bd87f764adb1f2d84f4ef075b0393c876da1`, adapted
- `ios/Packages/TalkMateCore/Sources/TalkMateCore/TypingJournal.swift` and `RetroactiveWordRepair.swift`, Hex `ios/HEXShared/FullKeyboard/TypingJournalLearning.swift` and `Autocorrect/AutocorrectEngine+Context.swift` (apostrophe choices and preceding context), `4357bd87f764adb1f2d84f4ef075b0393c876da1`, adapted

## Hex's transcribe.cpp fork

From https://github.com/anomalyco/transcribe.cpp at commit
`5c01a045f55ba0068b61f1a82a2628aa7bf8919f`. Each of our paths is under
`src-tauri/vendor/transcribe-cpp-sys/` and has the same path in the fork.

- `src/arch/parakeet/vocabulary.cpp`, copied
- `src/arch/parakeet/vocabulary.h`, copied
- `src/arch/parakeet/decoder.cpp`, copied
- `src/arch/parakeet/decoder.h`, copied
- `src/arch/parakeet/parakeet.h`, copied
- `src/transcribe-asr.cpp`, copied
- `src/CMakeLists.txt`, copied
- `include/transcribe/parakeet.h`, copied
- `include/transcribe.abihash`, copied
- `bindings/rust/sys/src/transcribe_sys.rs`, copied
- `tests/parakeet_vocabulary_unit.cpp`, copied
- `src/arch/parakeet/model.cpp`, adapted (the fork's debug-dump lines for its own copy of our Fluid Speech Pro block are left out; see that folder's `TALKMATE.md`)
