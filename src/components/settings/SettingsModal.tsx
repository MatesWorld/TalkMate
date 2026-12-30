import { SecondaryButton, fieldChrome } from "../shared/dialogChrome";
import React, { useEffect, useId, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { getVersion } from "@tauri-apps/api/app";
import { openUrl } from "@tauri-apps/plugin-opener";
import { platform, version } from "@tauri-apps/plugin-os";
import {
  checkScreenRecordingPermission,
  requestScreenRecordingPermission,
} from "tauri-plugin-macos-permissions-api";
import { create } from "zustand";
import { useSettings } from "../../hooks/useSettings";
import { useSettingsStore } from "../../stores/settingsStore";
import { commands } from "@/bindings";
import { developmentLabel } from "@/lib/development";
import { applyTheme } from "@/lib/utils/theme";
import type {
  DictationSound,
  OverlayPosition,
  RecordingRetention,
  Theme,
  TypedShortcutsMode,
} from "@/bindings";
import { NavItem } from "../ui/NavItem";
import {
  type IconComponent,
  DevicesNavIcon,
  InfoNavIcon,
  MoonIcon,
  SunIcon,
  MicNavIcon,
  ShieldIcon,
  SlidersIcon,
  SparklesNavIcon,
  KeyboardIcon,
  ChevronRightIcon,
} from "../icons/sf";
import { BrandMark } from "../icons/TalkMateLogo";
import { ModalFrame } from "../ui/ModalFrame";
import { SettingsGroup } from "../ui/SettingsGroup";
import { SettingContainer } from "../ui/SettingContainer";
import { ToggleSwitch } from "../ui/ToggleSwitch";
import { Dropdown } from "../ui/Dropdown";
import { Dialog } from "../ui/Dialog";
import { ShortcutsSetting } from "./ShortcutsSetting";
import { UpdateButton } from "../update-checker/UpdateButton";
import { LicenceRow } from "./LicenceSettings";
import { MicrophoneSelector } from "./MicrophoneSelector";
import { DictationIndicatorRow } from "./DictationIndicatorRow";
import { AiModelsSettings } from "./ai-models/AiModelsSettings";
import { DevicesSettings } from "./devices/DevicesSettings";
import { SettingsSearch, revealSettingRow } from "./SettingsSearch";

export type SettingsCategory =
  | "general"
  | "dictation"
  | "ai_models"
  | "devices"
  | "shortcuts"
  | "privacy"
  | "about";

interface CategoryConfig {
  labelKey: string;
  content: React.FC;
  icon: IconComponent;
}

const CATEGORIES: Record<SettingsCategory, CategoryConfig> = {
  general: {
    labelKey: "settings.general.title",
    icon: SlidersIcon,
    content: GeneralSettings,
  },
  dictation: {
    labelKey: "sidebar.dictation",
    icon: MicNavIcon,
    content: DictationSettings,
  },
  shortcuts: {
    labelKey: "settings.shortcuts.title",
    icon: KeyboardIcon,
    content: ShortcutsSetting,
  },
  ai_models: {
    labelKey: "settings.aiModels.title",
    icon: SparklesNavIcon,
    content: AiModelsSettings,
  },
  devices: {
    labelKey: "settings.devices.title",
    icon: DevicesNavIcon,
    content: DevicesSettings,
  },
  privacy: {
    labelKey: "settings.general.privacy",
    icon: ShieldIcon,
    content: PrivacySettings,
  },
  about: {
    labelKey: "settings.about.title",
    icon: InfoNavIcon,
    content: () => (
      <SettingsGroup>
        <PreviewCodeRow />
        <LicenceRow />
        <AcknowledgementsRow />
      </SettingsGroup>
    ),
  },
};

/**
 * Settings as a modal over the app: a category sidebar on
 * the left, the selected category's settings on the right. `category` is the
 * one to show, or null when closed.
 */
export const SettingsModal: React.FC<{
  category: SettingsCategory | null;
  onCategoryChange: (category: SettingsCategory) => void;
  onClose: () => void;
}> = ({ category, onCategoryChange, onClose }) => {
  const { t } = useTranslation();
  const titleId = useId();
  const contentRef = useRef<HTMLDivElement>(null);
  if (category === null) return null;
  const Content = CATEGORIES[category].content;
  const categories = (Object.keys(CATEGORIES) as SettingsCategory[]).filter(
    (id) => id !== "about",
  );
  const navItem = (id: SettingsCategory) => (
    <NavItem
      key={id}
      label={t(CATEGORIES[id].labelKey)}
      icon={CATEGORIES[id].icon}
      height={32}
      isActive={category === id}
      onClick={() => onCategoryChange(id)}
    />
  );

  return (
    <ModalFrame
      labelledBy={titleId}
      onDismiss={onClose}
      width={880}
      padded={false}
      className="h-[620px]"
    >
      <div className="flex min-h-0 flex-1">
        <nav
          aria-labelledby={titleId}
          className="flex w-[220px] shrink-0 flex-col gap-1 overflow-y-auto border-e border-border bg-canvas px-3 pt-6 pb-4"
        >
          <h2
            id={titleId}
            className="flex items-center gap-2.5 px-2.5 pb-3 text-heading-3 text-text-primary"
          >
            <BrandMark size={22} />
            {t("sidebar.settings")}
          </h2>
          <SettingsSearch
            categories={CATEGORIES}
            onPick={(item) => {
              onCategoryChange(item.category);
              revealSettingRow(contentRef.current, t(item.labelKey));
            }}
          >
            {categories.map(navItem)}
          </SettingsSearch>
          <div className="mt-auto flex flex-col gap-0.5">
            <SidebarFooter
              active={category === "about"}
              onOpen={() => onCategoryChange("about")}
            />
          </div>
        </nav>
        <section className="flex min-w-0 flex-1 flex-col bg-surface">
          {category !== "devices" && (
            <h3 className="shrink-0 px-10 pt-7 pb-5 text-heading-2 text-text-primary">
              {t(CATEGORIES[category].labelKey)}
            </h3>
          )}
          <div
            ref={contentRef}
            className="min-h-0 flex-1 space-y-5 overflow-y-auto px-10 pb-6"
          >
            <Content />
          </div>
        </section>
      </div>
    </ModalFrame>
  );
};

/**
 * The app's name and version, with the update button beside them. Clicking
 * the version reveals the tester's preview code on the About page.
 */
function SidebarFooter({
  active,
  onOpen,
}: {
  active: boolean;
  onOpen: () => void;
}) {
  const { t } = useTranslation();
  const [version, setVersion] = useState("");
  const clicks = useRef(0);
  useEffect(() => {
    getVersion()
      .then(setVersion)
      .catch(() => {});
  }, []);
  return (
    <div className="flex items-center justify-between gap-2 pt-1.5">
      <button
        type="button"
        aria-current={active ? "page" : undefined}
        className={
          "flex min-w-0 flex-1 cursor-pointer items-center justify-between gap-1 rounded-sm px-2.5 py-1.5 text-small select-none " +
          (active
            ? "bg-nav-selection text-text-primary"
            : "text-text-muted hover:bg-overlay-hover hover:text-text-primary")
        }
        onClick={() => {
          onOpen();
          if (++clicks.current >= PREVIEW_REVEAL_CLICKS)
            usePreviewRevealed.setState({ revealed: true });
        }}
      >
        <span className="sr-only">{t("settings.about.title")}</span>
        <span className="truncate">
          {`TalkMate${version ? ` v${version}` : ""}`}
        </span>
        <ChevronRightIcon className="rtl:rotate-180" />
      </button>
      {!developmentLabel && <UpdateButton />}
    </div>
  );
}

const mediaOsTheme = (): "light" | "dark" =>
  window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";

/**
 * The OS appearance. Picking an explicit theme makes the app force its own
 * appearance, which also forces the webview's `prefers-color-scheme` — so the
 * media query is only trustworthy where nothing is forced (Linux) or as a
 * last resort; the backend reads the real system setting.
 */
const readOsTheme = async (): Promise<"light" | "dark"> => {
  try {
    const fromOs = await commands.getSystemTheme();
    if (fromOs === "light" || fromOs === "dark") return fromOs;
  } catch (error) {
    console.warn("Failed to read the system theme:", error);
  }
  return mediaOsTheme();
};

/**
 * Light/Dark segmented control. The stored setting stays "system" while the
 * user's pick matches the OS theme (so TalkMate keeps following the OS
 * silently); picking the opposite theme stores an explicit override. The UI
 * only ever shows the resolved Light/Dark state.
 */
const ThemeRow: React.FC = () => {
  const { t } = useTranslation();
  const { settings, updateSetting } = useSettings();
  const [osTheme, setOsTheme] = useState<"light" | "dark">(mediaOsTheme);

  useEffect(() => {
    let cancelled = false;
    const sync = () =>
      void readOsTheme().then((next) => {
        if (!cancelled) setOsTheme(next);
      });
    sync();
    // Only fires while nothing is forcing the appearance, hence the re-read
    // in `select` below.
    const query = window.matchMedia("(prefers-color-scheme: dark)");
    query.addEventListener("change", sync);
    return () => {
      cancelled = true;
      query.removeEventListener("change", sync);
    };
  }, []);

  const stored: Theme = settings?.theme ?? "system";
  const resolved = stored === "system" ? osTheme : stored;

  const select = async (next: "light" | "dark") => {
    // Re-read rather than trusting cached state: with an override active the
    // media query never fires, so `osTheme` can be stale if the OS changed (or
    // if the first read hasn't landed yet) — and a stale value here would pin
    // or unpin the wrong theme.
    const os = await readOsTheme();
    setOsTheme(os);
    // Matching the OS means following it again rather than pinning a value.
    const value: Theme = next === os ? "system" : next;
    applyTheme(value);
    await updateSetting("theme", value);
    // The updater rolls the store back if the write failed; re-apply so the
    // palette and localStorage can never drift from what was persisted.
    const persisted = useSettingsStore.getState().settings?.theme ?? "system";
    if (persisted !== value) applyTheme(persisted);
  };

  return (
    <SettingContainer title={t("theme.title")} description="" grouped>
      <div className="flex gap-0.5 rounded-full border border-border bg-surface-sunk p-0.5">
        {(["light", "dark"] as const).map((value) => (
          <button
            key={value}
            type="button"
            onClick={() => select(value)}
            aria-label={t(`theme.options.${value}`)}
            data-tip={t(`theme.options.${value}`)}
            className={`flex h-[22px] w-8 cursor-pointer active:scale-[0.94] items-center justify-center rounded-full transition-[color,background-color,border-color,scale] duration-100 ${
              resolved === value
                ? "bg-action text-action-text"
                : "text-text-muted hover:text-text-secondary"
            }`}
          >
            {value === "light" ? <SunIcon /> : <MoonIcon />}
          </button>
        ))}
      </div>
    </SettingContainer>
  );
};

const SoundFeedbackRow: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  return (
    <ToggleSwitch
      checked={getSetting("audio_feedback") ?? true}
      onChange={(enabled) => updateSetting("audio_feedback", enabled)}
      isUpdating={isUpdating("audio_feedback")}
      label={t("settings.sound.audioFeedback.label")}
      description=""
      grouped
    />
  );
};

const DictationSoundRow: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  const options: DictationSound[] = ["keep_playing"];
  if (platform() === "windows" || platform() === "macos") options.push("lower");
  if (platform() === "macos") {
    const [major, minor] = (version() ?? "").split(".").map(Number);
    if (major > 14 || (major === 14 && minor >= 2)) options.push("muffle");
  }
  options.push("mute");
  const saved = getSetting("dictation_sound") ?? "keep_playing";
  const selected = options.includes(saved)
    ? saved
    : options.includes("lower")
      ? "lower"
      : "keep_playing";
  const label = t("settings.sound.dictation.label");
  return (
    <SettingContainer
      title={label}
      description=""
      caption={
        selected === "muffle"
          ? t("settings.sound.dictation.permission")
          : undefined
      }
      grouped
    >
      <Dropdown
        label={label}
        options={options.map((value) => ({
          value,
          label: t(`settings.sound.dictation.${value}`),
        }))}
        selectedValue={selected}
        onSelect={(value) =>
          updateSetting("dictation_sound", value as DictationSound)
        }
        disabled={isUpdating("dictation_sound")}
      />
    </SettingContainer>
  );
};

const LaunchAtLoginRow: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  return (
    <ToggleSwitch
      checked={getSetting("autostart_enabled") ?? false}
      onChange={(enabled) => updateSetting("autostart_enabled", enabled)}
      isUpdating={isUpdating("autostart_enabled")}
      label={t("settings.advanced.autostart.label")}
      description=""
      grouped
    />
  );
};

const KeepRunningOnCloseRow: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  return (
    <ToggleSwitch
      checked={getSetting("keep_running_on_close") ?? true}
      onChange={(enabled) => updateSetting("keep_running_on_close", enabled)}
      isUpdating={isUpdating("keep_running_on_close")}
      label={t("settings.general.keepRunningOnClose")}
      description=""
      grouped
    />
  );
};

/** Off: TalkMate only checks when asked, and installs nothing by itself. */
const AutomaticUpdatesRow: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  return (
    <ToggleSwitch
      checked={getSetting("update_checks_enabled") ?? true}
      onChange={(enabled) => updateSetting("update_checks_enabled", enabled)}
      isUpdating={isUpdating("update_checks_enabled")}
      label={t("settings.general.automaticUpdates")}
      description=""
      grouped
    />
  );
};

/** Live transcript beneath the Dictation Capsule. Not offered while the
    capsule is hidden, since there is nothing to show it beneath. */
const LiveTranscriptionRow: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  return (
    <ToggleSwitch
      checked={getSetting("live_transcription") ?? false}
      onChange={(enabled) => updateSetting("live_transcription", enabled)}
      isUpdating={isUpdating("live_transcription")}
      label={t("settings.general.liveTranscription")}
      description=""
      grouped
    />
  );
};

/** Context Awareness, on by default: the names and terms in the window a
    dictation goes into are spelled as the window shows them. Screenshot
    Recognition, off by default, also reads a screenshot of the window; it is
    offered only while Context Awareness is on. So is Write for me's reading
    of the window, which the user is asked about the first time they use it.
    Only macOS and Windows can read a window. */
const ContextAwarenessRows: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  const contextAwareness = getSetting("screen_vocabulary") ?? true;
  return (
    <>
      <ToggleSwitch
        checked={contextAwareness}
        onChange={(enabled) => updateSetting("screen_vocabulary", enabled)}
        isUpdating={isUpdating("screen_vocabulary")}
        label={t("settings.general.contextAwareness.title")}
        description=""
        caption={t("settings.general.contextAwareness.description")}
        grouped
      />
      {contextAwareness && (
        <ToggleSwitch
          checked={getSetting("screenshot_recognition") ?? false}
          onChange={async (enabled) => {
            // System Settings can restart TalkMate before permission changes.
            // Save the choice first. Native capture checks the grant each time.
            await updateSetting("screenshot_recognition", enabled);
            if (
              enabled &&
              platform() === "macos" &&
              getSetting("screenshot_recognition")
            ) {
              try {
                if (!(await checkScreenRecordingPermission()))
                  await requestScreenRecordingPermission();
              } catch {
                // Capture remains unavailable until macOS grants permission.
              }
            }
          }}
          isUpdating={isUpdating("screenshot_recognition")}
          label={t("settings.general.screenshotRecognition.title")}
          description=""
          caption={t("settings.general.screenshotRecognition.description")}
          grouped
        />
      )}
      {contextAwareness && (
        <ToggleSwitch
          checked={getSetting("write_screen_text") ?? false}
          onChange={(enabled) => updateSetting("write_screen_text", enabled)}
          isUpdating={isUpdating("write_screen_text")}
          label={t("write.settings.screenText.title")}
          description=""
          caption={t("write.settings.screenText.description")}
          grouped
        />
      )}
    </>
  );
};

const typedShortcutModes: TypedShortcutsMode[] = [
  "off",
  "suggest_only",
  "expand_on_space",
];

function TypedShortcutsRow() {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  const captionId = useId();
  const selected = getSetting("typed_shortcuts") ?? "expand_on_space";
  const title = t("settings.general.typedShortcuts.title");
  return (
    <SettingContainer
      title={title}
      captionId={captionId}
      description={t(`settings.general.typedShortcuts.${selected}Description`)}
      grouped
    >
      <Dropdown
        label={title}
        describedBy={captionId}
        selectedValue={selected}
        options={typedShortcutModes.map((value) => ({
          value,
          label: t(`settings.general.typedShortcuts.${value}`),
        }))}
        onSelect={(value) =>
          updateSetting("typed_shortcuts", value as TypedShortcutsMode)
        }
        disabled={isUpdating("typed_shortcuts")}
      />
    </SettingContainer>
  );
}

function GeneralSettings() {
  const { t } = useTranslation();
  const { getSetting } = useSettings();
  return (
    <>
      <SettingsGroup title={t("settings.general.groups.appearance")}>
        <ThemeRow />
        <ShowDockIconRow />
      </SettingsGroup>
      {getSetting("overlay_style") !== "none" && (
        <SettingsGroup title={t("settings.general.groups.talkmateBar")}>
          <ShowTalkmateBarRow />
          <BarPositionRow />
        </SettingsGroup>
      )}
      {(platform() === "macos" || platform() === "windows") && (
        <SettingsGroup title={t("settings.general.groups.typing")}>
          <TypedShortcutsRow />
        </SettingsGroup>
      )}
      <SettingsGroup title={t("settings.general.groups.startup")}>
        {!developmentLabel && <LaunchAtLoginRow />}
        <KeepRunningOnCloseRow />
        {!developmentLabel && <AutomaticUpdatesRow />}
      </SettingsGroup>
    </>
  );
}

function DictationSettings() {
  const { t } = useTranslation();
  const { getSetting } = useSettings();
  return (
    <>
      <SettingsGroup title={t("settings.general.groups.audio")}>
        <MicrophoneSelector grouped />
        <DictationSoundRow />
        <SoundFeedbackRow />
      </SettingsGroup>
      {getSetting("overlay_style") !== "none" && (
        <SettingsGroup title={t("settings.general.groups.onScreen")}>
          <DictationIndicatorRow />
          <LiveTranscriptionRow />
        </SettingsGroup>
      )}
      <SettingsGroup title={t("settings.general.groups.formatting")}>
        <SpokenFormattingRow />
        <EndWithFullStopRow />
      </SettingsGroup>
    </>
  );
}

function PrivacySettings() {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  return (
    <>
      {(platform() === "macos" || platform() === "windows") && (
        <>
          <SettingsGroup title={t("settings.general.groups.screenAccess")}>
            <ContextAwarenessRows />
          </SettingsGroup>
          <SettingsGroup title={t("tray.personalVocabulary")}>
            <ToggleSwitch
              checked={getSetting("learn_vocabulary") ?? true}
              onChange={(enabled) => updateSetting("learn_vocabulary", enabled)}
              isUpdating={isUpdating("learn_vocabulary")}
              label={t("settings.general.learnVocabulary.title")}
              description=""
              caption={t("settings.general.learnVocabulary.description")}
              grouped
            />
          </SettingsGroup>
        </>
      )}
      <SettingsGroup title={t("settings.general.groups.history")}>
        <RecordingRetentionRow />
      </SettingsGroup>
      <SettingsGroup>
        <SettingContainer
          title={t("settings.general.privacyPolicy")}
          description={t("settings.general.dailyCount")}
          grouped
        >
          <SecondaryButton
            size="compact"
            onClick={() => openUrl("https://gettalkmate.com/privacy")}
            className="w-[172px]"
          >
            {t("settings.about.acknowledgments.view")}
          </SecondaryButton>
        </SettingContainer>
      </SettingsGroup>
    </>
  );
}

/** The TalkMate Bar: the capsule kept on screen between dictations. Not
    offered while the capsule is hidden, since the bar is the capsule. */
const ShowTalkmateBarRow: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  return (
    <ToggleSwitch
      checked={getSetting("show_talkmate_bar") ?? true}
      onChange={(enabled) => updateSetting("show_talkmate_bar", enabled)}
      isUpdating={isUpdating("show_talkmate_bar")}
      label={t("settings.general.showTalkmateBar")}
      description=""
      grouped
    />
  );
};

const BAR_POSITIONS: readonly OverlayPosition[] = [
  "bottom",
  "top",
  "left",
  "right",
];

/** The screen edge the TalkMate Bar rests against. Not offered while the
    capsule is hidden or the TalkMate Bar is turned off. */
const BarPositionRow: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  if (!(getSetting("show_talkmate_bar") ?? true)) return null;
  return (
    <SettingContainer
      title={t("settings.general.barPosition.label")}
      description=""
      grouped
    >
      <Dropdown
        label={t("settings.general.barPosition.label")}
        options={BAR_POSITIONS.map((position) => ({
          value: position,
          label: t(`settings.general.barPosition.options.${position}`),
        }))}
        selectedValue={getSetting("overlay_position") ?? "bottom"}
        onSelect={(value) =>
          updateSetting("overlay_position", value as OverlayPosition)
        }
        disabled={isUpdating("overlay_position")}
      />
    </SettingContainer>
  );
};

/** Off by default: the dictation's final full stop is dropped. */
const EndWithFullStopRow: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  return (
    <ToggleSwitch
      checked={getSetting("end_with_full_stop") ?? false}
      onChange={(enabled) => updateSetting("end_with_full_stop", enabled)}
      isUpdating={isUpdating("end_with_full_stop")}
      label={t("settings.general.endWithFullStop")}
      description=""
      grouped
    />
  );
};

/** Spoken Formatting. Off by default. On, a spoken "comma", "hashtag",
    "new line" or "twenty five" becomes its symbol, line break or digits,
    with no AI. */
const SpokenFormattingRow: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  return (
    <ToggleSwitch
      checked={getSetting("spoken_formatting") ?? false}
      onChange={(enabled) => updateSetting("spoken_formatting", enabled)}
      isUpdating={isUpdating("spoken_formatting")}
      label={t("settings.general.spokenFormatting")}
      description={t("settings.general.spokenExample")}
      grouped
    />
  );
};

/** Dock (macOS) / taskbar (Windows) icon. Off means the app lives in the menu
    bar / system tray only. On by default so a fresh install stays reachable.
    Not offered on Linux, where the backend leaves Dock/taskbar alone. */
const ShowDockIconRow: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  if (platform() !== "macos" && platform() !== "windows") return null;
  const label =
    platform() === "macos"
      ? t("settings.general.showDockIcon")
      : t("settings.general.showTaskbarIcon");
  return (
    <ToggleSwitch
      checked={getSetting("show_dock_icon") ?? true}
      onChange={(enabled) => updateSetting("show_dock_icon", enabled)}
      isUpdating={isUpdating("show_dock_icon")}
      label={label}
      description=""
      grouped
    />
  );
};

const RECORDING_RETENTIONS: RecordingRetention[] = [
  "one_day",
  "three_days",
  "seven_days",
  "thirty_days",
  "forever",
];

/** How long saved audio stays on disk; transcripts are kept regardless. */
const RecordingRetentionRow: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  return (
    <SettingContainer
      title={t("settings.general.recordingRetention.label")}
      description={t("settings.general.recordingRetention.description")}
      grouped
    >
      <Dropdown
        label={t("settings.general.recordingRetention.label")}
        options={RECORDING_RETENTIONS.map((retention) => ({
          value: retention,
          label: t(`settings.general.recordingRetention.options.${retention}`),
        }))}
        selectedValue={getSetting("recording_retention") ?? "three_days"}
        onSelect={(value) =>
          updateSetting("recording_retention", value as RecordingRetention)
        }
        disabled={isUpdating("recording_retention")}
      />
    </SettingContainer>
  );
};

/** Clicks on the version that reveal the tester's preview code. */
const PREVIEW_REVEAL_CLICKS = 5;

/** True once this session's clicks on the version revealed the preview code. */
const usePreviewRevealed = create(() => ({ revealed: false }));

/**
 * A tester's code for preview builds, hidden from everyone else until they
 * click the version in the sidebar. The website decides whether the code is
 * valid; clearing it goes back to stable updates.
 */
const PreviewCodeRow: React.FC = () => {
  const revealed = usePreviewRevealed((state) => state.revealed);
  const hasCode = useSettingsStore((state) => !!state.settings?.preview_code);
  return revealed || hasCode ? <PreviewCodeField /> : null;
};

const PreviewCodeField: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting } = useSettings();
  const saved = getSetting("preview_code") ?? "";
  const [code, setCode] = useState(saved);
  const codeRef = useRef(code);
  codeRef.current = code;
  const savedRef = useRef(saved);
  savedRef.current = saved;

  const save = () => {
    const next = codeRef.current.trim();
    if (next !== savedRef.current)
      void updateSetting("preview_code", next || null);
  };
  // Closing Settings while typing never fires blur, so save on the way out.
  useEffect(() => save, []);

  return (
    <div className="flex min-h-11 items-center justify-between gap-4 py-1.5">
      <h3 className="text-caption text-text-primary">
        {t("settings.about.previewCode")}
      </h3>
      <input
        value={code}
        onChange={(event) => setCode(event.target.value)}
        onBlur={save}
        onKeyDown={(event) => {
          if (event.key === "Enter") event.currentTarget.blur();
        }}
        spellCheck={false}
        className={`h-7 w-[172px] px-2.5 text-xs tabular-nums tracking-[0.04em] text-text-primary outline-none ${fieldChrome}`}
      />
    </div>
  );
};

const ACKNOWLEDGEMENT_KEYS = [
  "cohereTranscribe2",
  "fluidSpeechPro",
  "qwen3Asr",
  "rumble2Flash",
  "miniDictate01",
  "s1Mini",
  "emberon2",
  "fluidAudio",
  "llamaCpp",
  "sileroVad",
  "transcribeCpp",
  "handy",
] as const;

/** Lazy-loads the generated notices file bundled with the app (see
    scripts/gen_third_party_licenses.py) into the Acknowledgements dialog. */
const ThirdPartyNotices: React.FC = () => {
  const { t } = useTranslation();
  const [notices, setNotices] = useState<string | null>(null);

  const load = async () => {
    try {
      const notices =
        await import("../../../src-tauri/resources/third-party-licenses.txt?raw");
      setNotices(notices.default);
    } catch (error) {
      console.error("Failed to load third-party notices:", error);
    }
  };

  return (
    <div className="border-t border-border pt-3">
      {notices === null ? (
        <button
          type="button"
          onClick={load}
          className="cursor-pointer text-small text-accent underline underline-offset-2"
        >
          {t("settings.about.acknowledgments.thirdPartyNotices")}
        </button>
      ) : (
        <pre className="whitespace-pre-wrap font-mono text-[11px] leading-relaxed text-text-secondary">
          {notices}
        </pre>
      )}
    </div>
  );
};

const AcknowledgementsRow: React.FC = () => {
  const { t } = useTranslation();
  const [open, setOpen] = useState(false);
  return (
    <>
      <SettingContainer
        title={t("settings.about.acknowledgments.label")}
        description=""
        grouped
      >
        <SecondaryButton
          size="compact"
          onClick={() => setOpen(true)}
          className="w-[172px]"
        >
          {t("settings.about.acknowledgments.view")}
        </SecondaryButton>
      </SettingContainer>
      <Dialog
        open={open}
        onOpenChange={setOpen}
        title={t("settings.about.acknowledgments.title")}
        closeLabel={t("common.close")}
      >
        <div className="max-h-[400px] space-y-4 overflow-y-auto">
          {ACKNOWLEDGEMENT_KEYS.map((key) => (
            <div key={key} className="space-y-0.5">
              <div className="flex items-center gap-2">
                <h3 className="text-caption font-medium text-text-primary">
                  {t(`settings.about.acknowledgments.${key}.title`)}
                </h3>
                {key === "handy" && (
                  <button
                    type="button"
                    onClick={() => openUrl("https://github.com/cjpais/Handy")}
                    className="cursor-pointer text-small text-accent underline underline-offset-2"
                  >
                    {t("settings.about.acknowledgments.handy.button")}
                  </button>
                )}
              </div>
              <p className="text-caption text-text-secondary">
                {t(`settings.about.acknowledgments.${key}.description`)}
              </p>
              <p className="text-caption text-text-secondary">
                {t(`settings.about.acknowledgments.${key}.details`)}
              </p>
            </div>
          ))}
          <ThirdPartyNotices />
        </div>
      </Dialog>
    </>
  );
};
