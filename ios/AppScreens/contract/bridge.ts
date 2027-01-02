// The bridge contract: every message that crosses between the screens (JavaScript) and the
// app (Swift, ios/TalkMateApp/ScreenHost). This file is part of the runtime version, so a
// change here makes a new runtime and JavaScript never meets a host with a different contract.
//
// The Swift side of each type is in ios/Packages/TalkMateScreenContract, and both sides are
// tested against contract/examples.json.
//
// Rules:
// - The app does the logic and answers with data that is ready to show. JavaScript owns layout
//   and words. Where the app already has the words (a model's name, a failure it wrote), it
//   sends them as they are.
// - No secret crosses: no API key, token or pairing code. Those stay in the
//   Swift sheets, which a method opens and which answer only with an outcome.
// - State is get + changed: ask with `x.get` or `x.list` after listening, and `x.changed` then
//   carries the whole new value. Lists leave out what waits to be deleted with Undo.
// - A result's field is never left out: one without a value is `null`. A parameter marked
//   optional may be left out.
// - Dates are ISO 8601 with an offset, ids are strings, money is a number of US dollars.
import { z } from 'zod';

// MARK: Envelopes

/** JavaScript to Swift. Each request gets exactly one response with the same id. */
export type Request = { t: 'req'; id: number; m: string; p?: unknown };

/** Swift to JavaScript, answering a request. */
export type Response =
  { t: 'res'; id: number; ok: true; r?: unknown } | { t: 'res'; id: number; ok: false; e: { code: string } };

/** Swift to JavaScript, unasked. */
export type Event = { t: 'evt'; n: string; p?: unknown };

export type Incoming = Response | Event;

/**
 * Why a request was refused. `bad_params` also covers a value the app does not allow, such as
 * a link that is not https. `not_ready` is a request made before the app has opened its storage.
 */
export const errorCodes = ['unknown_method', 'bad_params', 'not_found', 'not_ready', 'failed'] as const;
export type ErrorCode = (typeof errorCodes)[number];

// MARK: Shared types

const none = z.undefined();
const date = z.iso.datetime({ offset: true });

export const SyncKind = z.enum(['shortcut', 'vocabulary', 'note', 'dictation', 'clipboard']);
export const CleanupStyle = z.enum(['semi-casual', 'semi-formal', 'formal']);
export const WritingFormat = z.enum(['general', 'email']);
export const APIProvider = z.enum(['openai', 'gemini', 'claude']);
export const ModelKind = z.enum(['speech', 'cleanup']);
export const GeminiMode = z.enum(['smart', 'verbatim']);

/** One choice of a picker, with the name the app has for it. */
export const Option = z.object({ id: z.string(), title: z.string() });

/** A day's dictation. `date` is the start of the day on this device. */
export const Day = z.object({ date, words: z.number().int(), dictations: z.number().int() });

// MARK: app

/** `device` is "iPhone" or "iPad", for words such as "this iPhone’s own models". */
export const Hello = z.object({
  appVersion: z.string(),
  build: z.string(),
  idiom: z.enum(['phone', 'pad']),
  device: z.string(),
  /** Whether the camera can scan a code here. Without it, Scan QR code is not offered. */
  canScanCodes: z.boolean(),
  debug: z.boolean(),
});

// MARK: deletes

export const DeleteKind = z.enum(['dictation', 'clipboard', 'note', 'word', 'shortcut', 'model']);
export const DeleteKey = z.object({ kind: DeleteKind, id: z.string() });

export const Deletes = z.object({
  /** What waits to be deleted or is being deleted now. Lists already leave these out. */
  hidden: z.array(DeleteKey),
  /** The delete whose Undo the banner offers. */
  offer: z.object({ key: DeleteKey, text: z.string() }).nullable(),
  /** A Swift sheet with its own banner is in front, so the screens show none. */
  covered: z.boolean(),
});

// MARK: dictation

export const Dictation = z.object({
  /** The app's own line about the models, such as "Check your connection". */
  status: z.string(),
  ready: z.boolean(),
  /** Storage has been read, so `ready` and the model names can be trusted. */
  prepared: z.boolean(),
  /** The download of the models, 0 to 1, while it runs. */
  progress: z.number().nullable(),
  /** Such as "1.2 GB". Empty until known. */
  downloadSize: z.string(),
  needsModels: z.boolean(),
  needsModelUpdate: z.boolean(),
  /** The keyboard has run with Full Access. */
  keyboardReady: z.boolean(),
  /** Ready, and still in the system's list of keyboards. */
  keyboardSetUp: z.boolean(),
  microphone: z.enum(['allowed', 'denied', 'undetermined']),
});

// MARK: history

export const CleanupOutcome = z.enum([
  'raw',
  'cleaned',
  'failed',
  'timedOut',
  'invalidOutput',
  'protectedTermLost',
  'truncated',
]);

export const HistoryEntry = z.object({
  kind: z.enum(['dictation', 'clipboard']),
  id: z.string(),
  createdAt: date,
  rawText: z.string(),
  finalText: z.string(),
  outcome: CleanupOutcome.nullable(),
  hasTranscript: z.boolean(),
  hasAIEdit: z.boolean(),
});

export const DictationStats = z.object({
  today: Day,
  /** Seven days, oldest first, ending today. */
  week: z.array(Day),
  weekWords: z.number().int(),
  weekDictations: z.number().int(),
  /** Thirty-five days, oldest first, ending today: the streak calendar's five weeks. */
  activity: z.array(Day),
  currentStreak: z.number().int(),
  bestStreak: z.number().int(),
});

export const History = z.object({
  /** Newest first. */
  entries: z.array(HistoryEntry),
  /** The dictations whose recording is still kept: these can play and Re-transcribe. */
  recorded: z.array(z.string()),
  stats: DictationStats,
  /** The dictation Re-transcribe works on now. */
  retranscribing: z.string().nullable(),
});

// MARK: notes

export const NoteRow = z.object({
  id: z.string(),
  /** The note's first line. Empty for an empty note. */
  title: z.string(),
  preview: z.string(),
  /** Every line in lower case, to search in. */
  searchText: z.string(),
  updatedAt: date.nullable(),
});
/** Newest first. */
export const Notes = z.object({ notes: z.array(NoteRow) });

// MARK: vocabulary

export const VocabularyTerm = z.object({
  id: z.string(),
  term: z.string(),
  aliases: z.array(z.string()),
  /** Learned from the user's edits to a dictation, not typed in. */
  addedFromSuggestion: z.boolean(),
});
/** Oldest first, in the order they were added. */
export const Vocabulary = z.object({ terms: z.array(VocabularyTerm) });

/** `term` is the word that already has the spelling; `misspelling` the spelling in the way. */
export const VocabularyProblem = z.object({
  code: z.enum(['tooShort', 'noMisspelling', 'duplicate', 'sameAsWord', 'alreadyCorrected']),
  term: z.string().nullable(),
  misspelling: z.string().nullable(),
});

// MARK: shortcuts

export const VoiceShortcut = z.object({
  id: z.string(),
  phrase: z.string(),
  /** What is typed for it, when that is not the phrase. */
  typedVersion: z.string().nullable(),
  replacement: z.string(),
  aliases: z.array(z.string()),
});
/** Oldest first, in the order they were added. */
export const Shortcuts = z.object({ shortcuts: z.array(VoiceShortcut) });

/**
 * `phrase` is the shortcut that already uses `misspelling`. `typedConflict` comes with the
 * app's own sentence in `message`.
 */
export const ShortcutProblem = z.object({
  code: z.enum(['tooShort', 'noMisspelling', 'duplicate', 'sameAsWord', 'alreadyCorrected', 'typedConflict']),
  phrase: z.string().nullable(),
  misspelling: z.string().nullable(),
  message: z.string().nullable(),
});

// MARK: settings

export const Settings = z.object({
  cleanup: z.boolean(),
  style: CleanupStyle,
  format: WritingFormat,
  fullStop: z.boolean(),
  spokenFormatting: z.boolean(),
  /** What transcribes now: a provider, this device's model, or "Not downloaded". */
  speechTitle: z.string(),
  /** What cleans up now. Null until this device's own model is downloaded, when no provider cleans. */
  cleanupTitle: z.string().nullable(),
  /** False for a model that takes no writing style, such as Lite. */
  cleanupFollowsStyle: z.boolean(),
  /** The overview row for AI Text Cleanup, unless `usesSmart`. */
  cleanupSummary: z.string(),
  /** Gemini Smart transcribes and cleans up in one, so cleanup has no settings of its own. */
  usesSmart: z.boolean(),
  microphone: z.string(),
  microphoneOptions: z.array(Option),
  keepRecordings: z.string(),
  keepRecordingsOptions: z.array(Option),
  liveTranscription: z.boolean(),
  autoSend: z.boolean(),
  /** What Finish setup still lists: the models and the keyboard. */
  stepsLeft: z.number().int(),
  /** The Connected Computer, and whether Use computer is on. */
  computer: z.object({ name: z.string(), inUse: z.boolean() }).nullable(),
  /** The names of the computers this device syncs with directly. */
  devices: z.array(z.string()),
  /** The names of the providers with a key saved. */
  savedKeys: z.array(z.string()),
});

/** Only what is named changes. A shorter `keepRecordings` removes older recordings at once. */
export const SettingsPatch = z.object({
  cleanup: z.boolean().optional(),
  style: CleanupStyle.optional(),
  format: WritingFormat.optional(),
  fullStop: z.boolean().optional(),
  spokenFormatting: z.boolean().optional(),
  microphone: z.string().optional(),
  keepRecordings: z.string().optional(),
  liveTranscription: z.boolean().optional(),
  autoSend: z.boolean().optional(),
});

// MARK: models

export const ModelCard = z.object({
  id: z.string(),
  title: z.string(),
  recommended: z.boolean(),
  /** A label and its figure, such as ["Languages", "14"]. */
  stats: z.array(z.tuple([z.string(), z.string()])),
  installed: z.boolean(),
  /** The one this device uses for the job. None is while a provider does the job. */
  selected: z.boolean(),
  /** The provider this model stands behind: it runs if the provider fails. */
  backs: z.string().nullable(),
  /** Such as "480 MB". */
  size: z.string(),
  /** False for a model the keyboard cannot run here: its card cannot be picked or downloaded. */
  runsInKeyboard: z.boolean(),
  deletable: z.boolean(),
  /** Its download. `failure` is why it stopped, in the app's words. */
  download: z.object({ progress: z.number(), failure: z.string().nullable() }).nullable(),
});

export const Models = z.object({
  cards: z.array(ModelCard),
  /** A download or import runs, so nothing else can start, switch or be deleted. */
  busy: z.boolean(),
  /** A model of the user's own being added. 0 is not started, 1 is being checked. */
  importing: z.object({ progress: z.number() }).nullable(),
});

// MARK: api

export const APIChoice = z.object({
  /** The provider that transcribes, with only providers whose key is saved. */
  speech: APIProvider.nullable(),
  live: z.boolean(),
  geminiMode: GeminiMode,
  openaiRealtime: z.boolean(),
  /** The provider that cleans up. */
  cleanup: APIProvider.nullable(),
  /** The cleanup model in use for each provider, by the provider's id. */
  cleanupModels: z.record(z.string(), z.string()),
  usesSmart: z.boolean(),
  usesRealtime: z.boolean(),
  writing: APIProvider.nullable(),
});

/**
 * The user's ChatGPT plan, which cleans up in place of an API key. The user signs in on a Swift
 * sheet: these pages learn only whether it is connected, to which address, and its models.
 */
export const ChatGPT = z.object({
  /** `signInAgain`: the sign-in ended or was revoked, and the account waits to be signed in to again. */
  status: z.enum(['notConnected', 'connected', 'signInAgain']),
  /**
   * After Disconnect, which signs out on this device at once. `ending`: OpenAI is being asked to
   * end the session, and no sign-in starts until it is done. `unconfirmed`: OpenAI did not confirm
   * it, and the user can end it in ChatGPT's own settings.
   */
  signOut: z.enum(['ending', 'unconfirmed']).nullable(),
  /** The connected account's address, when OpenAI gave one. */
  account: z.string().nullable(),
  /** Whether the plan cleans up now: connected, and chosen in place of every provider. */
  selected: z.boolean(),
  /** The plan's model in use, among `models`. Empty until the account's models are read. */
  model: z.string(),
  models: z.array(Option),
  /** Why the last cleanup with the plan failed, in the app's words. */
  lastFailure: z.string().nullable(),
  /** The plan's limit, or the one the user set for TalkMate, is reached. */
  limitReached: z.boolean(),
});

export const API = z.object({
  choice: APIChoice,
  saved: z.array(APIProvider),
  /** Why the last request to a provider failed, in the app's words. */
  lastFailure: z.string().nullable(),
  providers: z.array(
    z.object({ id: APIProvider, name: z.string(), transcribes: z.boolean(), cleanupModels: z.array(Option) }),
  ),
  /** The Connected Computer's name while Use computer is on: it chooses the models then. */
  computer: z.string().nullable(),
  /** Null in a build that does not offer the connection. */
  chatgpt: ChatGPT.nullable(),
});

/** A provider can be chosen only once its key is saved, and the ChatGPT plan only while connected. */
export const APIPatch = z.object({
  speech: APIProvider.optional(),
  cleanup: APIProvider.optional(),
  live: z.boolean().optional(),
  geminiMode: GeminiMode.optional(),
  openaiRealtime: z.boolean().optional(),
  cleanupModel: z.object({ provider: APIProvider, id: z.string() }).optional(),
  /** Cleans up with the ChatGPT plan, in place of any provider. Choosing anything else ends it. */
  chatgpt: z.literal(true).optional(),
  chatgptModel: z.string().optional(),
});

// MARK: keyboard

export const KeyboardGroup = z.enum(['typing', 'gestures', 'feedback']);

/**
 * `notDownloaded` and `ready` are the states at rest. `progress` is set while `downloading`,
 * `failure` (the app's words) while `failed`.
 */
export const WholeLine = z.object({
  on: z.boolean(),
  state: z.enum(['unsupported', 'notDownloaded', 'downloading', 'preparing', 'ready', 'failed']),
  progress: z.number().nullable(),
  failure: z.string().nullable(),
  /** The download's size, such as "210 MB". */
  sizeText: z.string(),
  /** What the downloaded model takes on this device, when known. */
  installedSizeText: z.string().nullable(),
});

export const Keyboard = z.object({
  ready: z.boolean(),
  setUp: z.boolean(),
  /** The keyboard's last paste from another app went through without iOS asking. */
  pastesWithoutAsking: z.boolean(),
  /** The switches this device has, in order. A group with none is left out. */
  groups: z.array(
    z.object({
      id: KeyboardGroup,
      settings: z.array(z.object({ id: z.string(), title: z.string(), on: z.boolean() })),
    }),
  ),
  hapticStrength: z.string(),
  hapticStrengthOptions: z.array(Option),
  adaptiveTouch: z.object({ on: z.boolean() }),
  wholeLine: WholeLine,
});

// MARK: devices

export const Devices = z.object({
  computers: z.array(
    z.object({
      id: z.string(),
      name: z.string(),
      state: z.enum(['waiting', 'syncing', 'upToDate', 'failed', 'offline', 'offThere', 'removed', 'notSyncing']),
      lastSynced: date.nullable(),
      kinds: z.array(SyncKind),
      transcription: z.boolean().nullable(),
    }),
  ),
});

/** `name` is the computer the code named, once a code was read. */
export const DevicePairing = z.object({
  outcome: z.enum([
    'paired',
    'modelsOnly',
    'syncOnly',
    'multiple',
    'cancelled',
    'cameraDenied',
    'notACode',
    'unreachable',
    'wrongCode',
    'failed',
  ]),
  name: z.string().nullable(),
});

// MARK: computer

/** The id of a choice only the computer's owner can make. */
export const ownerAPIModel = 'owner_api';

/** `chosen` is always among `options`. An empty id is no model; `owner_api` is the owner's API model. */
export const ComputerPicker = z.object({ chosen: z.string(), options: z.array(Option) });

export const ComputerModel = z.object({
  id: z.string(),
  name: z.string(),
  installed: z.boolean(),
  inUse: z.boolean(),
  /** 0 to 1 while it downloads to the computer. */
  downloading: z.number().nullable(),
  size: z.string().nullable(),
});

export const Computer = z.object({
  computer: z.object({ name: z.string() }).nullable(),
  inUse: z.boolean(),
  /** Null until the computer has been asked, and while Use computer is off. */
  reachable: z.boolean().nullable(),
  /** The computer's own settings, while it answers. They change for every device that uses it. */
  shared: z
    .object({
      speech: ComputerPicker,
      /** Null while the computer's Gemini Smart cleans up. */
      cleanup: ComputerPicker.nullable(),
      speechModels: z.array(ComputerModel),
      cleanupModels: z.array(ComputerModel),
    })
    .nullable(),
  /** A change is on its way to the computer. */
  busy: z.boolean(),
  /** Why the last change did not happen, in the app's words. */
  problem: z.string().nullable(),
});

// MARK: usage

export const UsageTotals = z.object({
  requests: z.number().int(),
  seconds: z.number(),
  input: z.number().int(),
  cached: z.number().int(),
  output: z.number().int(),
  cost: z.number(),
  /** How many of the requests have a price. */
  priced: z.number().int(),
  /** Some token counts are estimates. */
  estimated: z.boolean(),
});

export const Usage = z.object({
  now: date,
  total: UsageTotals,
  /** Hours for one day, days otherwise, oldest first. */
  periods: z.array(z.object({ start: date, total: UsageTotals, providers: z.record(z.string(), UsageTotals) })),
  /** Every provider in the period by its id, hidden ones too, so they can be shown again. */
  providers: z.record(z.string(), UsageTotals),
  models: z.array(
    z.object({
      provider: z.string(),
      name: z.string(),
      speech: z.boolean(),
      includesCleanup: z.boolean(),
      total: UsageTotals,
    }),
  ),
});

// MARK: prefs

/** What the screens may keep for themselves, besides any key that starts with `screens.`. */
export const prefKeys = [
  'vocabulary.promoHidden',
  'shortcuts.promoHidden',
  'notes.promoHidden',
  'usage.days',
  'usage.metric',
  'usage.hiddenProviders',
] as const;
export const PrefValue = z.union([z.string(), z.number(), z.boolean()]).nullable();

// MARK: Methods

export const methods = {
  /** What the host is. Asked once when a surface starts. */
  'app.hello': { params: none, result: Hello },
  /** The surface has drawn; `ms` is the time since its JavaScript started. */
  'app.ready': { params: z.object({ surface: z.string(), ms: z.number() }), result: none },
  /** The surface failed. Kept in the device log only. */
  'app.jsError': { params: z.object({ surface: z.string(), message: z.string(), fatal: z.boolean() }), result: none },
  /** TalkMate's own page in iOS Settings. */
  'app.openSystemSettings': { params: none, result: none },
  /** Opens a link outside TalkMate. Only https. */
  'app.openURL': { params: z.object({ url: z.url({ protocol: /^https$/ }) }), result: none },

  /** The delete dialog over everything, for a delete Undo cannot take back. */
  'ui.confirmDelete': {
    params: z.object({ title: z.string(), message: z.string() }),
    result: z.object({ confirmed: z.boolean() }),
  },
  /** `html` is also put on the clipboard, for apps that take formatted text. */
  'clipboard.copy': { params: z.object({ text: z.string(), html: z.string().optional() }), result: none },
  'haptics.play': { params: z.object({ kind: z.enum(['success', 'selection', 'warning', 'error']) }), result: none },
  /** A key never set comes back as null. */
  'prefs.get': {
    params: z.object({ keys: z.array(z.string()) }),
    result: z.object({ values: z.record(z.string(), PrefValue) }),
  },
  /** Null removes the key. */
  'prefs.set': { params: z.object({ key: z.string(), value: PrefValue }), result: none },

  'deletes.get': { params: none, result: Deletes },
  /**
   * Hides the item and offers Undo under `text`. It is deleted when Undo's time is over.
   * A model also needs `modelKind`.
   */
  'deletes.delete': {
    params: z.object({ kind: DeleteKind, id: z.string(), text: z.string(), modelKind: ModelKind.optional() }),
    result: none,
  },
  'deletes.undo': { params: z.object({ key: DeleteKey }), result: none },
  /** Runs the deletes of one kind that wait, and answers when they are done. */
  'deletes.finish': { params: z.object({ kind: DeleteKind }), result: none },
  /** Takes back every delete that waits. Call it before an alert covers the Undo banner. */
  'deletes.keepAll': { params: none, result: none },

  'dictation.get': { params: none, result: Dictation },
  'dictation.downloadModels': { params: none, result: none },
  'dictation.cancelDownload': { params: none, result: none },
  'dictation.requestMicrophone': { params: none, result: z.object({ allowed: z.boolean() }) },

  'history.list': { params: none, result: History },
  /** `failure` is why it did not work, in the app's words. */
  'history.retranscribe': {
    params: z.object({ id: z.string() }),
    result: z.object({ failure: z.string().nullable() }),
  },
  /** Keeps a dictation's text as a new note. */
  'history.saveToNotes': {
    params: z.object({ text: z.string() }),
    result: z.object({ noteId: z.string().nullable() }),
  },
  /** Plays a dictation's recording, or stops it when it is the one playing. */
  'recordings.toggle': { params: z.object({ id: z.string() }), result: none },
  'recordings.stop': { params: none, result: none },

  'notes.list': { params: none, result: Notes },
  /** Pushes the Swift editor: the note with `id`, or a new note, which may start with `title`. */
  'notes.open': {
    params: z.object({ id: z.string().nullable(), title: z.string().nullable().optional() }),
    result: none,
  },

  'vocabulary.list': { params: none, result: Vocabulary },
  /** Adds a word, or changes the one with `originalId`. Null `misspellings` clears them. */
  'vocabulary.save': {
    params: z.object({
      originalId: z.string().nullable(),
      original: VocabularyTerm.optional(),
      term: z.string(),
      misspellings: z.array(z.string()).nullable(),
    }),
    result: z.object({ error: VocabularyProblem.nullable() }),
  },

  'shortcuts.list': { params: none, result: Shortcuts },
  'shortcuts.save': {
    params: z.object({
      originalId: z.string().nullable(),
      original: VoiceShortcut.optional(),
      phrase: z.string(),
      replacement: z.string(),
      typedVersion: z.string().nullable(),
      misspellings: z.array(z.string()).nullable(),
    }),
    result: z.object({ error: ShortcutProblem.nullable() }),
  },

  'settings.get': { params: none, result: Settings },
  'settings.set': { params: z.object({ patch: SettingsPatch }), result: none },

  'models.list': { params: z.object({ kind: ModelKind }), result: Models },
  /** Uses this device's own model for the job, in place of any provider. */
  'models.select': { params: z.object({ kind: ModelKind, id: z.string() }), result: none },
  'models.download': { params: z.object({ kind: ModelKind, id: z.string() }), result: none },
  'models.cancelDownload': { params: none, result: none },
  /** Opens the Swift sheet that adds a model of the user's own. */
  'models.add': { params: z.object({ kind: ModelKind }), result: none },

  'api.get': { params: none, result: API },
  'api.change': { params: z.object({ patch: APIPatch }), result: none },
  /** Opens the Swift page that takes the key. With `use`, a saved key does that job at once. */
  'api.addKey': { params: z.object({ provider: APIProvider, use: ModelKind.nullable() }), result: none },
  'api.removeKey': { params: z.object({ provider: APIProvider }), result: none },
  /**
   * Opens the Swift sheet that says what the plan is sent and signs in to ChatGPT. Once signed
   * in, the plan cleans up. Closed or failed, nothing changes.
   */
  'api.connectChatGPT': { params: none, result: none },
  /**
   * Signs out of ChatGPT on this device, whether or not OpenAI can be reached. Cleanup goes back
   * to this device's own model. Answers once OpenAI was asked to end the session; `signOut` says
   * how that went.
   */
  'api.disconnectChatGPT': { params: none, result: none },
  /** Puts away what an unconfirmed disconnect said. */
  'api.dismissChatGPTSignOut': { params: none, result: none },

  'keyboard.get': { params: none, result: Keyboard },
  'keyboard.openPasteGuide': { params: none, result: none },
  'keyboard.set': { params: z.object({ id: z.string(), on: z.boolean() }), result: none },
  /** Also plays one tick at that strength. */
  'keyboard.setHapticStrength': { params: z.object({ id: z.string() }), result: none },
  'keyboard.setAdaptiveTouch': { params: z.object({ on: z.boolean() }), result: none },
  'keyboard.resetAdaptiveTouch': { params: none, result: none },
  /** Smart context autocorrect: its switch, and its model's download. */
  'keyboard.wholeLine': {
    params: z.object({ action: z.enum(['on', 'off', 'download', 'cancel', 'retry', 'remove']) }),
    result: none,
  },

  'devices.paste': { params: none, result: z.object({ text: z.string() }) },
  'devices.get': { params: none, result: Devices },
  'devices.setKind': {
    params: z.object({ id: z.string(), kind: z.union([SyncKind, z.literal('transcription')]), on: z.boolean() }),
    result: none,
  },
  'devices.remove': { params: z.object({ id: z.string() }), result: none },
  /** Scans a code from a computer's Settings › Devices and pairs, all in Swift. */
  'devices.pair': { params: z.object({ digits: z.string().optional() }), result: DevicePairing },
  'devices.refresh': { params: z.object({ id: z.string() }), result: none },
  'devices.syncNow': { params: none, result: none },

  'computer.get': { params: none, result: Computer },
  /** Asks the computer now. Call it when the page shows and when TalkMate comes back. */
  'computer.check': { params: none, result: none },
  'computer.chooseSpeech': { params: z.object({ id: z.string() }), result: none },
  'computer.chooseCleanup': { params: z.object({ id: z.string() }), result: none },
  'computer.downloadModel': { params: z.object({ id: z.string() }), result: none },
  /** Removes a model from the computer, or stops its download. */
  'computer.removeModel': { params: z.object({ id: z.string() }), result: none },

  /** `days` is 1, 7, 30 or 90. `hidden` are the providers left out of the totals. */
  'usage.get': {
    params: z.object({
      days: z.union([z.literal(1), z.literal(7), z.literal(30), z.literal(90)]),
      hidden: z.array(z.string()),
    }),
    result: Usage,
  },

  /** `version` is as About shows it, such as "1.4 (52)". */
  'about.get': {
    params: none,
    result: z.object({ version: z.string(), policyURL: z.string(), notices: z.array(z.string()) }),
  },
  'about.notice': { params: z.object({ name: z.string() }), result: z.object({ text: z.string() }) },

  /** Proof page only, removed with it: which JavaScript is running, for the update round trip. */
  'proof.report': {
    params: z.object({
      label: z.string(),
      updateId: z.string().nullable(),
      embedded: z.boolean(),
      updatesOn: z.boolean(),
      runtime: z.string().nullable(),
    }),
    result: none,
  },
} as const satisfies Record<string, { params: z.ZodType; result: z.ZodType }>;

// MARK: Events

export const events = {
  'deletes.changed': Deletes,
  'dictation.changed': Dictation,
  /** History is fetched again with `history.list`. Also sent when its stats change. */
  'history.changed': z.object({ revision: z.number().int() }),
  'history.retranscribing': z.object({ id: z.string().nullable() }),
  /** `failed`: the recording is not there or is in use. */
  'recordings.playback': z.object({ playing: z.string().nullable(), failed: z.boolean() }),
  'notes.changed': Notes,
  'vocabulary.changed': Vocabulary,
  'shortcuts.changed': Shortcuts,
  'settings.changed': Settings,
  'models.changed': z.object({ speech: Models, cleanup: Models }),
  'api.changed': API,
  'keyboard.changed': Keyboard,
  'devices.changed': Devices,
  'computer.changed': Computer,
  /** Newer prices arrived: ask `usage.get` again. */
  'usage.pricesChanged': none,
} as const satisfies Record<string, z.ZodType>;

// MARK: Types

export type Method = keyof typeof methods;
export type Methods = {
  [M in Method]: { params: z.infer<(typeof methods)[M]['params']>; result: z.infer<(typeof methods)[M]['result']> };
};
export type EventName = keyof typeof events;
export type Events = { [E in EventName]: z.infer<(typeof events)[E]> };

export type SyncKind = z.infer<typeof SyncKind>;
export type CleanupStyle = z.infer<typeof CleanupStyle>;
export type WritingFormat = z.infer<typeof WritingFormat>;
export type APIProvider = z.infer<typeof APIProvider>;
export type ModelKind = z.infer<typeof ModelKind>;
export type GeminiMode = z.infer<typeof GeminiMode>;
export type Option = z.infer<typeof Option>;
export type Day = z.infer<typeof Day>;
export type Hello = z.infer<typeof Hello>;
export type DeleteKind = z.infer<typeof DeleteKind>;
export type DeleteKey = z.infer<typeof DeleteKey>;
export type Deletes = z.infer<typeof Deletes>;
export type Dictation = z.infer<typeof Dictation>;
export type CleanupOutcome = z.infer<typeof CleanupOutcome>;
export type HistoryEntry = z.infer<typeof HistoryEntry>;
export type DictationStats = z.infer<typeof DictationStats>;
export type History = z.infer<typeof History>;
export type NoteRow = z.infer<typeof NoteRow>;
export type Notes = z.infer<typeof Notes>;
export type VocabularyTerm = z.infer<typeof VocabularyTerm>;
export type Vocabulary = z.infer<typeof Vocabulary>;
export type VocabularyProblem = z.infer<typeof VocabularyProblem>;
export type VoiceShortcut = z.infer<typeof VoiceShortcut>;
export type Shortcuts = z.infer<typeof Shortcuts>;
export type ShortcutProblem = z.infer<typeof ShortcutProblem>;
export type Settings = z.infer<typeof Settings>;
export type SettingsPatch = z.infer<typeof SettingsPatch>;
export type ModelCard = z.infer<typeof ModelCard>;
export type Models = z.infer<typeof Models>;
export type APIChoice = z.infer<typeof APIChoice>;
export type API = z.infer<typeof API>;
export type ChatGPT = z.infer<typeof ChatGPT>;
export type APIPatch = z.infer<typeof APIPatch>;
export type KeyboardGroup = z.infer<typeof KeyboardGroup>;
export type WholeLine = z.infer<typeof WholeLine>;
export type Keyboard = z.infer<typeof Keyboard>;
export type Devices = z.infer<typeof Devices>;
export type DevicePairing = z.infer<typeof DevicePairing>;
export type ComputerPicker = z.infer<typeof ComputerPicker>;
export type ComputerModel = z.infer<typeof ComputerModel>;
export type Computer = z.infer<typeof Computer>;
export type UsageTotals = z.infer<typeof UsageTotals>;
export type Usage = z.infer<typeof Usage>;
export type PrefValue = z.infer<typeof PrefValue>;
