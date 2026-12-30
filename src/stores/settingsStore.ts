import { create } from "zustand";
import { listen } from "@tauri-apps/api/event";
import type { AppSettings as Settings, AudioDevice, Result } from "@/bindings";
import { commands } from "@/bindings";
import { unwrapCommand } from "@/lib/commandResult";
import { logInternalError } from "@/lib/internalLog";

interface SettingsStore {
  settings: Settings | null;
  isLoading: boolean;
  isUpdating: Record<string, boolean>;
  audioDevices: AudioDevice[];

  // Actions
  initialize: () => Promise<void>;
  updateSetting: <K extends WritableSetting>(
    key: K,
    value: SettingValues[K],
  ) => Promise<void>;
  refreshSettings: () => Promise<void>;
  refreshAudioDevices: () => Promise<void>;
  getSetting: <K extends keyof Settings>(key: K) => Settings[K] | undefined;
  isUpdatingKey: (key: string) => boolean;

  // Internal state setters
  setUpdating: (key: string, updating: boolean) => void;
}

const DEFAULT_AUDIO_DEVICE: AudioDevice = {
  index: "default",
  name: "Default",
  is_default: true,
};

type SettingValues = Required<Settings> & { write_screen_text: boolean };
type SettingUpdaters = {
  [P in keyof SettingValues]: (
    value: SettingValues[P],
  ) => Promise<Result<null, string>>;
};

const updaters = {
  audio_feedback: (value) => commands.changeAudioFeedbackSetting(value),
  autostart_enabled: (value) => commands.changeAutostartSetting(value),
  keep_running_on_close: (value) =>
    commands.changeKeepRunningOnCloseSetting(value),
  update_checks_enabled: (value) => commands.changeUpdateChecksSetting(value),
  preview_code: (value) => commands.changePreviewCodeSetting(value),
  whats_new_last_seen_version: (value) =>
    commands.changeWhatsNewLastSeenVersionSetting(value),
  update_setup_seen_version: (value) =>
    commands.changeUpdateSetupSeenVersionSetting(value),
  selected_microphone: (value) =>
    commands.setSelectedMicrophone(
      value === "Default" || value === null ? "default" : value,
    ),
  overlay_position: (value) => commands.changeOverlayPositionSetting(value),
  auto_submit: (value) => commands.changeAutoSubmitSetting(value),
  dictation_sound: (value) => commands.changeDictationSoundSetting(value),
  theme: (value) => commands.changeThemeSetting(value),
  recording_retention: (value) =>
    commands.changeRecordingRetentionSetting(value),
  dictation_indicator: (value) =>
    commands.changeDictationIndicatorSetting(value),
  live_transcription: (value) => commands.changeLiveTranscriptionSetting(value),
  show_talkmate_bar: (value) => commands.changeShowTalkmateBarSetting(value),
  end_with_full_stop: (value) => commands.changeEndWithFullStopSetting(value),
  spoken_formatting: (value) => commands.changeSpokenFormattingSetting(value),
  typed_shortcuts: (value) => commands.changeTypedShortcutsSetting(value),
  learn_vocabulary: (value) => commands.changeLearnVocabularySetting(value),
  screen_vocabulary: (value) => commands.changeScreenVocabularySetting(value),
  screenshot_recognition: (value) =>
    commands.changeScreenshotRecognitionSetting(value),
  realtime_screen_image: (value) =>
    commands.changeRealtimeScreenImageSetting(value),
  write_screen_text: (value) => commands.changeWriteScreenTextSetting(value),
  stop_phrase_enabled: (value) =>
    commands.changeStopPhraseEnabledSetting(value),
  stop_phrase: (value) => commands.changeStopPhraseSetting(value),
  show_dock_icon: (value) => commands.changeShowDockIconSetting(value),
} satisfies Partial<SettingUpdaters>;

type WritableSetting = keyof typeof updaters;
export type BooleanSetting = {
  [K in WritableSetting]: SettingValues[K] extends boolean ? K : never;
}[WritableSetting];
const settingUpdaters: Pick<SettingUpdaters, WritableSetting> = updaters;

// The store and its native subscriptions live for the lifetime of this window.
let initialization: Promise<void> | undefined;
let settingsRead = 0;

export const useSettingsStore = create<SettingsStore>((set, get) => ({
  settings: null,
  isLoading: true,
  isUpdating: {},
  audioDevices: [],

  // Internal setters
  setUpdating: (key, updating) =>
    set((state) => ({
      isUpdating: { ...state.isUpdating, [key]: updating },
    })),

  // Getters
  getSetting: (key) => get().settings?.[key],
  isUpdatingKey: (key) => get().isUpdating[key] || false,

  // Load settings from store
  refreshSettings: async () => {
    const read = ++settingsRead;
    try {
      const result = await commands.getAppSettings();
      if (read !== settingsRead) return;
      if (result.status === "ok") {
        const settings = result.data;
        const normalizedSettings: Settings = {
          ...settings,
          selected_microphone: settings.selected_microphone ?? "Default",
          clamshell_microphone: settings.clamshell_microphone ?? "Default",
        };
        set({ settings: normalizedSettings, isLoading: false });
      } else {
        console.error("Failed to load settings:", result.error);
        set({ isLoading: false });
      }
    } catch (error) {
      if (read !== settingsRead) return;
      console.error("Failed to load settings:", error);
      set({ isLoading: false });
    }
  },

  // Load audio devices
  refreshAudioDevices: async () => {
    try {
      const result = await commands.getAvailableMicrophones();
      if (result.status === "ok") {
        const devicesWithDefault = [
          DEFAULT_AUDIO_DEVICE,
          ...result.data.filter(
            (d) => d.name !== "Default" && d.name !== "default",
          ),
        ];
        set({ audioDevices: devicesWithDefault });
      } else {
        set({ audioDevices: [DEFAULT_AUDIO_DEVICE] });
      }
    } catch (error) {
      console.error("Failed to load audio devices:", error);
      set({ audioDevices: [DEFAULT_AUDIO_DEVICE] });
    }
  },

  // Update a specific setting
  updateSetting: async <K extends WritableSetting>(
    key: K,
    value: SettingValues[K],
  ) => {
    const { settings, setUpdating } = get();
    if (key === "selected_microphone" && get().isUpdating[key]) return;
    const originalValue = settings?.[key];

    setUpdating(key, true);

    try {
      set((state) => ({
        settings: state.settings ? { ...state.settings, [key]: value } : null,
      }));

      unwrapCommand(await settingUpdaters[key](value));
    } catch (error) {
      logInternalError(`Failed to update setting ${key}`, error);
      // Restore only this field. Other settings may have changed while the
      // native operation was running.
      set((state) => ({
        settings:
          state.settings && Object.is(state.settings[key], value)
            ? { ...state.settings, [key]: originalValue }
            : state.settings,
      }));
    } finally {
      setUpdating(key, false);
    }
  },

  // Subscribe before the initial read so a concurrent settings change wins.
  // Device scans still wait for onboarding or a microphone change.
  initialize: () =>
    (initialization ??= listen<{ setting?: string }>(
      "settings-changed",
      (event) => {
        void get().refreshSettings();
        if (event.payload.setting === "selected_microphone")
          void get().refreshAudioDevices();
      },
    )
      .catch(console.warn)
      .then(() => get().refreshSettings())),
}));
