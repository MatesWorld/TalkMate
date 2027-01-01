// Standalone assert check (no JS unit-test runner in this repo). Run with:
//   bun src/components/settings/settingsSearchItems.test.ts
import assert from "node:assert/strict";
import en from "../../i18n/locales/en/translation.json";
import type { SettingsCategory } from "./SettingsModal";
import {
  SETTINGS_SEARCH_ITEMS,
  type SettingsSearchContext,
  searchSettings,
} from "./settingsSearchItems";

const CATEGORY_LABEL_KEYS: Record<SettingsCategory, string> = {
  general: "settings.general.title",
  dictation: "sidebar.dictation",
  ai_models: "settings.aiModels.title",
  devices: "settings.devices.title",
  shortcuts: "settings.shortcuts.title",
  privacy: "settings.general.privacy",
  about: "settings.about.title",
};

const translate = (key: string) => {
  const value = key
    .split(".")
    .reduce<unknown>(
      (node, part) => (node as Record<string, unknown> | undefined)?.[part],
      en,
    );
  assert.equal(typeof value, "string", `missing English label: ${key}`);
  return value as string;
};

const search = (query: string, context: Partial<SettingsSearchContext> = {}) =>
  searchSettings(query, {
    translate,
    categoryLabelKey: (category) => CATEGORY_LABEL_KEYS[category],
    platform: "macos",
    settings: null,
    modelsElsewhere: false,
    canPickLanguages: true,
    canWrite: true,
    realtimeSpeech: true,
    ...context,
  }).map((item) => translate(item.labelKey));

assert.deepEqual(search("write for me", { canWrite: false }), []);
assert.ok(search("write for me").includes("Write for me"));
assert.ok(search("write for me").includes("Let Write for me read the screen"));

// Every row and category label exists in English.
for (const item of SETTINGS_SEARCH_ITEMS) {
  translate(item.labelKey);
  translate(CATEGORY_LABEL_KEYS[item.category]);
  item.innerKeys?.forEach(translate);
}

// An empty query lists nothing.
assert.deepEqual(search("   "), []);

// Labels match regardless of case, accents, or extra spaces.
assert.deepEqual(search("  THÉME "), ["Theme"]);

// A keyword finds a row whose label does not hold it.
assert.deepEqual(search("dark mode"), ["Theme"]);
assert.deepEqual(search("muffle"), ["Background audio"]);
assert.deepEqual(search("music volume"), ["Background audio"]);
assert.deepEqual(search("text replacement"), ["Shortcuts as you type"]);
assert.deepEqual(search("suggest only", { platform: "linux" }), []);
assert.deepEqual(search("upgrade"), ["Automatic updates"]);

// Each shortcut goes straight to its own row.
assert.deepEqual(search("hands-free"), ["Hands-free"]);
assert.deepEqual(search("paste last dictation"), ["Paste last dictation"]);
assert.deepEqual(search("paste last clipboard entry"), [
  "Paste last clipboard entry",
]);

// Every word must match, but each may match a different field.
assert.deepEqual(search("privacy audio"), [
  translate("settings.general.recordingRetention.label"),
]);

// The category name lists its rows.
assert.equal(search("privacy").length, 7);

// The hotkey still shows up when the bar is hidden.
assert.deepEqual(search("talkmate bar"), [
  "Show or hide TalkMate Bar",
  "Show between dictations",
  "Screen edge",
]);
assert.deepEqual(
  search("bar hotkey", {
    settings: {
      overlay_style: "live",
      show_talkmate_bar: false,
      screen_vocabulary: true,
    },
  }),
  ["Show or hide TalkMate Bar"],
);

// Rows hidden right now are not offered.
assert.deepEqual(search("taskbar", { platform: "macos" }), []);
assert.deepEqual(search("taskbar", { platform: "windows" }), [
  translate("settings.general.showTaskbarIcon"),
]);
assert.deepEqual(search("share models", { modelsElsewhere: true }), [
  "Network access",
]);
assert.deepEqual(search("add device"), ["Network access"]);
assert.deepEqual(search("pairing"), ["Network access"]);
assert.deepEqual(search("auto-detect"), ["Dictation languages"]);
assert.deepEqual(
  search("dictation languages", { canPickLanguages: false }),
  [],
);
assert.deepEqual(search("window picture"), ["Send active window picture"]);
assert.deepEqual(search("window picture", { realtimeSpeech: false }), []);
assert.deepEqual(search("draw", { platform: "linux" }), []);
const capsuleOff = {
  overlay_style: "none",
  show_talkmate_bar: true,
  screen_vocabulary: true,
} satisfies SettingsSearchContext["settings"];
assert.deepEqual(search("talkmate bar", { settings: capsuleOff }), []);

console.log("settingsSearchItems: ok");
