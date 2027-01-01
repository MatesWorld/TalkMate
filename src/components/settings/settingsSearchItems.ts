import type { Platform } from "@tauri-apps/plugin-os";
import type { AppSettings } from "@/bindings";
import type { SettingsCategory } from "./SettingsModal";

/** What a search needs to know beyond the query. */
export interface SettingsSearchContext {
  translate: (key: string) => string;
  categoryLabelKey: (category: SettingsCategory) => string;
  platform: Platform;
  settings: Pick<
    AppSettings,
    "overlay_style" | "show_talkmate_bar" | "screen_vocabulary"
  > | null;
  modelsElsewhere: boolean;
  canPickLanguages: boolean;
  canWrite: boolean;
  realtimeSpeech: boolean;
}

/** One settings row the search can find and jump to. */
export interface SettingsSearchItem {
  /** The row's label. The jump finds the row on screen by this label. */
  labelKey: string;
  category: SettingsCategory;
  /** Labels inside the row's dialog, so their names find the row too. */
  innerKeys?: readonly string[];
  /** English words people may search for instead of the label. */
  keywords?: string;
  /** Only offered while this holds: mirrors the row's own reason to hide. */
  shownWhen?: (context: SettingsSearchContext) => boolean;
}

/** The capsule rows hide while the Dictation Capsule is turned off. */
const capsuleShown = ({ settings }: SettingsSearchContext) =>
  settings?.overlay_style !== "none";

/** Every searchable row, in sidebar order. Add a row here when you add one
    to Settings. */
export const SETTINGS_SEARCH_ITEMS: readonly SettingsSearchItem[] = [
  {
    labelKey: "theme.title",
    category: "general",
    keywords: "dark mode light appearance color",
  },
  {
    labelKey: "settings.general.showDockIcon",
    category: "general",
    keywords: "dock icon hide",
    shownWhen: ({ platform }) => platform === "macos",
  },
  {
    labelKey: "settings.general.showTaskbarIcon",
    category: "general",
    keywords: "taskbar icon hide",
    shownWhen: ({ platform }) => platform === "windows",
  },
  {
    labelKey: "settings.general.showTalkmateBar",
    category: "general",
    keywords: "talkmate bar pill",
    shownWhen: capsuleShown,
  },
  {
    labelKey: "settings.general.barPosition.label",
    category: "general",
    keywords: "talkmate bar position edge top bottom left right",
    shownWhen: (context) =>
      capsuleShown(context) && (context.settings?.show_talkmate_bar ?? true),
  },
  {
    labelKey: "settings.general.typedShortcuts.title",
    category: "general",
    keywords: "typing text replacement expansion abbreviation",
    innerKeys: [
      "settings.general.typedShortcuts.suggest_only",
      "settings.general.typedShortcuts.expand_on_space",
    ],
    shownWhen: ({ platform }) => platform === "macos" || platform === "windows",
  },
  {
    labelKey: "settings.advanced.autostart.label",
    category: "general",
    keywords: "startup autostart boot open start",
  },
  {
    labelKey: "settings.general.keepRunningOnClose",
    category: "general",
    keywords: "close quit tray menu",
  },
  {
    labelKey: "settings.general.automaticUpdates",
    category: "general",
    keywords: "update upgrade version install download new release",
  },
  {
    labelKey: "settings.sound.microphone.title",
    category: "dictation",
    keywords: "mic input device",
  },
  {
    labelKey: "settings.sound.dictation.label",
    category: "dictation",
    innerKeys: [
      "settings.sound.dictation.keep_playing",
      "settings.sound.dictation.lower",
      "settings.sound.dictation.muffle",
      "settings.sound.dictation.mute",
    ],
    keywords: "music background audio volume ducking",
  },
  {
    labelKey: "settings.sound.audioFeedback.label",
    category: "dictation",
    keywords: "sound audio beep chime feedback",
  },
  {
    labelKey: "settings.general.indicator.label",
    category: "dictation",
    keywords: "capsule orb overlay waveform",
    shownWhen: capsuleShown,
  },
  {
    labelKey: "settings.general.liveTranscription",
    category: "dictation",
    keywords: "live transcript preview",
    shownWhen: capsuleShown,
  },
  {
    labelKey: "settings.general.spokenFormatting",
    category: "dictation",
    keywords: "comma punctuation symbols hashtag new line numbers digits",
  },
  {
    labelKey: "settings.general.endWithFullStop",
    category: "dictation",
    keywords: "period punctuation dot",
  },
  {
    labelKey: "settings.shortcuts.pushToTalk.title",
    category: "shortcuts",
    keywords: "hold hotkey keyboard",
  },
  {
    labelKey: "settings.shortcuts.handsFree.title",
    category: "shortcuts",
    keywords: "hands free double tap hotkey keyboard",
  },
  {
    labelKey: "settings.shortcuts.draw.title",
    category: "shortcuts",
    keywords: "screenshot image shift mark annotate",
    shownWhen: ({ platform }) => platform === "macos" || platform === "windows",
  },
  {
    labelKey: "write.name",
    category: "shortcuts",
    keywords: "draft rewrite reply",
    shownWhen: ({ canWrite }) => canWrite,
  },
  {
    labelKey: "settings.shortcuts.cancel.title",
    category: "shortcuts",
    keywords: "escape",
    shownWhen: ({ platform }) => platform !== "linux",
  },
  {
    labelKey: "settings.shortcuts.stopPhrase.title",
    category: "shortcuts",
    keywords: "end dictation phrase",
  },
  {
    labelKey: "settings.shortcuts.toggleTalkmateBar",
    category: "shortcuts",
    keywords: "talkmate bar show hide toggle hotkey keyboard pill",
    shownWhen: capsuleShown,
  },
  {
    labelKey: "settings.shortcuts.pasteAndSend.title",
    category: "shortcuts",
    keywords: "submit message chat enter",
  },
  {
    labelKey: "settings.shortcuts.alwaysPasteAndSend.title",
    category: "shortcuts",
    keywords: "auto send return enter",
  },
  { labelKey: "settings.shortcuts.pasteLastDictation", category: "shortcuts" },
  {
    labelKey: "settings.shortcuts.pasteLastClipboard",
    category: "shortcuts",
    shownWhen: ({ platform }) => platform !== "linux",
  },
  {
    labelKey: "settings.shortcuts.copy",
    category: "shortcuts",
    shownWhen: ({ platform }) => platform !== "linux",
  },
  {
    labelKey: "talkmateUi.fallback.saveToNotes",
    category: "shortcuts",
    shownWhen: ({ platform }) => platform !== "linux",
  },
  {
    labelKey: "settings.shortcuts.close",
    category: "shortcuts",
    keywords: "escape",
    shownWhen: ({ platform }) => platform !== "linux",
  },
  {
    labelKey: "settings.aiModels.speech",
    category: "ai_models",
    keywords:
      "speech model transcription recognition download chatgpt codex astra subscription",
  },
  {
    labelKey: "settings.aiModels.dictationLanguages",
    category: "ai_models",
    innerKeys: ["settings.aiModels.autoDetect"],
    shownWhen: ({ canPickLanguages }) => canPickLanguages,
  },
  {
    labelKey: "settings.aiModels.cleanup",
    category: "ai_models",
    innerKeys: ["settings.general.cleanupStyle.label"],
    keywords:
      "cleanup model ai text formal casual style chatgpt codex claude antigravity plan subscription off",
  },
  {
    labelKey: "settings.aiModels.advanced",
    category: "ai_models",
    keywords: "browser page instructions effort",
    shownWhen: ({ modelsElsewhere }) => !modelsElsewhere,
  },
  {
    labelKey: "settings.devices.networkAccess.title",
    category: "devices",
    innerKeys: ["settings.devices.paired", "settings.aiModels.devices.add"],
    keywords:
      "sync pairing paired devices connect code share models sharing phone iphone ipad computer wifi ethernet lan local tailscale vpn clipboard notes vocabulary shortcuts",
  },
  {
    labelKey: "settings.general.contextAwareness.title",
    category: "privacy",
    keywords: "screen vocabulary conversation names spelling",
    shownWhen: ({ platform }) => platform === "macos" || platform === "windows",
  },
  {
    labelKey: "settings.general.screenshotRecognition.title",
    category: "privacy",
    keywords: "screen capture ocr images",
    shownWhen: ({ platform, settings }) =>
      (platform === "macos" || platform === "windows") &&
      (settings?.screen_vocabulary ?? true),
  },
  {
    labelKey: "settings.general.realtimeScreenImage.title",
    category: "privacy",
    keywords: "screen picture image screenshot openai realtime visual context",
    shownWhen: ({ platform, settings, realtimeSpeech }) =>
      realtimeSpeech &&
      (platform === "macos" || platform === "windows") &&
      (settings?.screen_vocabulary ?? true),
  },
  {
    labelKey: "write.settings.screenText.title",
    category: "privacy",
    keywords: "write for me screen text window conversation reply context",
    shownWhen: ({ platform, settings, canWrite }) =>
      canWrite &&
      (platform === "macos" || platform === "windows") &&
      (settings?.screen_vocabulary ?? true),
  },
  {
    labelKey: "settings.general.learnVocabulary.title",
    category: "privacy",
    keywords: "learn corrections vocabulary spelling dictionary",
    shownWhen: ({ platform }) => platform === "macos" || platform === "windows",
  },
  {
    labelKey: "settings.general.recordingRetention.label",
    category: "privacy",
    keywords: "audio recordings keep delete history",
  },
  {
    labelKey: "settings.general.privacyPolicy",
    category: "privacy",
    keywords: "analytics daily installation count",
  },
  {
    labelKey: "licence.title",
    category: "about",
    innerKeys: ["sidebar.supportEmail"],
    keywords: "license terms contact",
  },
  {
    labelKey: "settings.about.acknowledgments.label",
    category: "about",
    keywords: "licenses credits open source third party",
  },
];

/** Lowercase, without accents or extra spaces, so "Café  " finds "cafe". */
const normalize = (text: string) =>
  text
    .normalize("NFD")
    .replace(/\p{M}/gu, "")
    .toLowerCase()
    .replace(/\s+/g, " ")
    .trim();

/**
 * The rows that match `query` and are shown right now, best first. Every word of the query must
 * appear in the row's label, its category, its inner labels, or its keywords.
 * Rows whose label starts with the query come first, then rows whose label
 * holds it, then the rest, each in sidebar order.
 */
export function searchSettings(
  query: string,
  context: SettingsSearchContext,
): SettingsSearchItem[] {
  const { translate, categoryLabelKey } = context;
  const normalizedQuery = normalize(query);
  if (!normalizedQuery) return [];
  const words = normalizedQuery.split(" ");

  return SETTINGS_SEARCH_ITEMS.filter(
    (item) => item.shownWhen?.(context) ?? true,
  )
    .flatMap((item) => {
      const label = normalize(translate(item.labelKey));
      const fields = [
        label,
        normalize(translate(categoryLabelKey(item.category))),
        ...(item.innerKeys ?? []).map((key) => normalize(translate(key))),
        normalize(item.keywords ?? ""),
      ];
      if (!words.every((word) => fields.some((field) => field.includes(word))))
        return [];
      const rank = label.startsWith(normalizedQuery)
        ? 2
        : label.includes(normalizedQuery)
          ? 1
          : 0;
      return [{ item, rank }];
    })
    .sort((left, right) => right.rank - left.rank)
    .map(({ item }) => item);
}
