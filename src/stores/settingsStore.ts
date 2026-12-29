import { create } from "zustand";
import { listen } from "@tauri-apps/api/event";
import type {
  AppSettings as Settings,
  AudioDevice,
  DictationIndicator,
  DictationSound,
  OverlayPosition,
  RecordingRetention,
  TypedShortcutsMode,
} from "@/bindings";
import { commands } from "@/bindings";
import { checkCommandResult } from "@/lib/commandResult";
import { logInternalError } from "@/lib/internalLog";

interface SettingsStore {
  settings: Settings | null;
  isLoading: boolean;
  isUpdating: Record<string, boolean>;
  audioDevices: AudioDevice[];
  outputDevices: AudioDevice[];

  // Actions
  initialize: () => Promise<void>;
  updateSetting: <K extends keyof Settings>(
    key: K,
    value: Settings[K],
  ) => Promise<void>;
  refreshSettings: () => Promise<void>;
  refreshAudioDevices: () => Promise<void>;
  refreshOutputDevices: () => Promise<void>;
  updateBinding: (id: string, binding: string) => Promise<void>;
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

const settingUpdaters: {
  [K in keyof Settings]?: (value: Settings[K]) => Promise<unknown>;
} = {
  audio_feedback: (value) =>
    commands.changeAudioFeedbackSetting(value as boolean),
  audio_feedback_volume: (value) =>
    commands.changeAudioFeedbackVolumeSetting(value as number),
  sound_theme: (value) => commands.changeSoundThemeSetting(value as string),
  autostart_enabled: (value) =>
    commands.changeAutostartSetting(value as boolean),
  keep_running_on_close: (value) =>
    commands.changeKeepRunningOnCloseSetting(value as boolean),
  update_checks_enabled: (value) =>
    commands.changeUpdateChecksSetting(value as boolean),
  preview_code: (value) =>
    commands.changePreviewCodeSetting((value as string | null) ?? null),
  show_whats_new_on_update: (value) =>
    commands.changeShowWhatsNewOnUpdateSetting(value as boolean),
  whats_new_last_seen_version: (value) =>
    commands.changeWhatsNewLastSeenVersionSetting(value as string),
  update_setup_seen_version: (value) =>
    commands.changeUpdateSetupSeenVersionSetting(value as string),
  selected_microphone: (value) =>
    commands.setSelectedMicrophone(
      (value as string) === "Default" || value === null
        ? "default"
        : (value as string),
    ),
  selected_channel: async (value) => {
    const result = await commands.setSelectedChannel(
      (value as number | null | undefined) ?? null,
    );
    if (result.status === "error") {
      throw new Error(result.error);
    }
  },
  clamshell_microphone: (value) =>
    commands.setClamshellMicrophone(
      (value as string) === "Default" ? "default" : (value as string),
    ),
  selected_output_device: (value) =>
    commands.setSelectedOutputDevice(
      (value as string) === "Default" || value === null
        ? "default"
        : (value as string),
    ),
  overlay_position: (value) =>
    commands.changeOverlayPositionSetting(value as OverlayPosition),
  debug_mode: (value) => commands.changeDebugModeSetting(value as boolean),
  paste_delay_ms: (value) =>
    commands.changePasteDelayMsSetting(value as number),
  paste_delay_after_ms: (value) =>
    commands.changePasteDelayAfterMsSetting(value as number),
  reliable_paste: (value) =>
    commands.changeReliablePasteSetting(value as boolean),
  paste_method: (value) => commands.changePasteMethodSetting(value as string),
  typing_tool: (value) => commands.changeTypingToolSetting(value as string),
  clipboard_handling: (value) =>
    commands.changeClipboardHandlingSetting(value as string),
  auto_submit: (value) => commands.changeAutoSubmitSetting(value as boolean),
  auto_submit_key: (value) =>
    commands.changeAutoSubmitKeySetting(value as string),
  dictation_sound: (value) =>
    commands.changeDictationSoundSetting(value as DictationSound),
  log_level: (value) => commands.setLogLevel(value as any),
  app_language: (value) => commands.changeAppLanguageSetting(value as string),
  theme: async (value) => {
    // Surfaced rather than swallowed: ThemeRow re-applies the persisted theme
    // on failure, which only works if a failed write actually rejects.
    const result = await commands.changeThemeSetting(value as string);
    if (result.status === "error") {
      throw new Error(result.error);
    }
  },
  recording_retention: (value) =>
    commands.changeRecordingRetentionSetting(value as RecordingRetention),
  overlay_style: (value) => commands.changeOverlayStyleSetting(value as string),
  dictation_indicator: (value) =>
    commands.changeDictationIndicatorSetting(value as DictationIndicator),
  live_transcription: (value) =>
    commands.changeLiveTranscriptionSetting(value as boolean),
  show_talkmate_bar: (value) =>
    commands.changeShowTalkmateBarSetting(value as boolean),
  end_with_full_stop: (value) =>
    commands.changeEndWithFullStopSetting(value as boolean),
  spoken_formatting: (value) =>
    commands.changeSpokenFormattingSetting(value as boolean),
  typed_shortcuts: (value) =>
    commands.changeTypedShortcutsSetting(value as TypedShortcutsMode),
  learn_vocabulary: (value) =>
    commands.changeLearnVocabularySetting(value as boolean),
  screen_vocabulary: (value) =>
    commands.changeScreenVocabularySetting(value as boolean),
  screenshot_recognition: (value) =>
    commands.changeScreenshotRecognitionSetting(value as boolean),
  write_screen_text: (value) =>
    commands.changeWriteScreenTextSetting(value as boolean),
  stop_phrase_enabled: (value) =>
    commands.changeStopPhraseEnabledSetting(value as boolean),
  stop_phrase: (value) => commands.changeStopPhraseSetting(value as string),
  vad_enabled: (value) => commands.changeVadEnabledSetting(value as boolean),
  show_tray_icon: (value) =>
    commands.changeShowTrayIconSetting(value as boolean),
  show_dock_icon: (value) =>
    commands.changeShowDockIconSetting(value as boolean),
  extra_recording_buffer_ms: (value) =>
    commands.changeExtraRecordingBufferSetting(value as number),
};

// The store and its native subscriptions live for the lifetime of this window.
let initialization: Promise<void> | undefined;
let settingsRead = 0;

export const useSettingsStore = create<SettingsStore>((set, get) => ({
  settings: null,
  isLoading: true,
  isUpdating: {},
  audioDevices: [],
  outputDevices: [],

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
          selected_output_device: settings.selected_output_device ?? "Default",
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

  // Load output devices
  refreshOutputDevices: async () => {
    try {
      const result = await commands.getAvailableOutputDevices();
      if (result.status === "ok") {
        const devicesWithDefault = [
          DEFAULT_AUDIO_DEVICE,
          ...result.data.filter(
            (d) => d.name !== "Default" && d.name !== "default",
          ),
        ];
        set({ outputDevices: devicesWithDefault });
      } else {
        set({ outputDevices: [DEFAULT_AUDIO_DEVICE] });
      }
    } catch (error) {
      console.error("Failed to load output devices:", error);
      set({ outputDevices: [DEFAULT_AUDIO_DEVICE] });
    }
  },

  // Update a specific setting
  updateSetting: async <K extends keyof Settings>(
    key: K,
    value: Settings[K],
  ) => {
    const { settings, setUpdating } = get();
    const updateKey = String(key);
    if (
      (key === "selected_microphone" ||
        key === "clamshell_microphone" ||
        key === "selected_channel") &&
      get().isUpdating[updateKey]
    )
      return;
    const originalValue = settings?.[key];

    setUpdating(updateKey, true);

    try {
      set((state) => ({
        settings: state.settings ? { ...state.settings, [key]: value } : null,
      }));

      const updater = settingUpdaters[key];
      if (updater) {
        checkCommandResult(await updater(value));
      } else if (key !== "bindings") {
        console.warn(`No handler for setting: ${String(key)}`);
      }
    } catch (error) {
      logInternalError(`Failed to update setting ${String(key)}`, error);
      // Restore only this field. Other settings may have changed while the
      // native operation was running.
      set((state) => ({
        settings:
          state.settings && Object.is(state.settings[key], value)
            ? { ...state.settings, [key]: originalValue }
            : state.settings,
      }));
    } finally {
      setUpdating(updateKey, false);
    }
  },

  // Update a specific binding
  updateBinding: async (id, binding) => {
    const { settings, setUpdating } = get();
    const updateKey = `binding_${id}`;
    const originalBinding = settings?.bindings?.[id]?.current_binding;

    setUpdating(updateKey, true);

    try {
      // Optimistic update
      set((state) => ({
        settings: state.settings
          ? {
              ...state.settings,
              bindings: {
                ...state.settings.bindings,
                [id]: {
                  ...state.settings.bindings?.[id]!,
                  current_binding: binding,
                },
              },
            }
          : null,
      }));

      const result = await commands.changeBinding(id, binding);

      if (result.status === "error") {
        throw new Error(result.error);
      }

      if (!result.data.success) {
        throw new Error(result.data.error || "Failed to update binding");
      }
    } catch (error) {
      console.error(`Failed to update binding ${id}:`, error);

      // Rollback on error
      if (originalBinding && get().settings) {
        set((state) => ({
          settings: state.settings
            ? {
                ...state.settings,
                bindings: {
                  ...state.settings.bindings,
                  [id]: {
                    ...state.settings.bindings?.[id]!,
                    current_binding: originalBinding,
                  },
                },
              }
            : null,
        }));
      }

      throw error;
    } finally {
      setUpdating(updateKey, false);
    }
  },

  // Subscribe before the initial read so a concurrent settings change wins.
  // Device scans still wait for onboarding or a microphone change.
  initialize: () =>
    (initialization ??= Promise.all([
      listen("model-state-changed", () => void get().refreshSettings()).catch(
        console.warn,
      ),
      listen<{ setting?: string }>("settings-changed", (event) => {
        void get().refreshSettings();
        if (event.payload.setting === "selected_microphone")
          void get().refreshAudioDevices();
      }).catch(console.warn),
    ]).then(() => get().refreshSettings())),
}));
