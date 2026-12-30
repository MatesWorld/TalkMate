import { useEffect, useLayoutEffect, useState, useRef } from "react";
import { toast } from "@ui-sdk/react/toast";
import { useTranslation } from "react-i18next";
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { keepAllItems, windowIsBack } from "@/lib/undoDelete";
import { useRecordingErrors } from "./hooks/useRecordingErrors";
import { useWindowPresentation } from "./hooks/useWindowPresentation";
import { platform } from "@tauri-apps/plugin-os";
import {
  checkAccessibilityPermission,
  checkMicrophonePermission,
} from "tauri-plugin-macos-permissions-api";
import { ModelStateEvent } from "./lib/types/events";
import "./App.css";
import { AppToaster } from "./components/AppToaster";
import { TipLayer } from "./components/ui/TipLayer";
import SecureInputWarning from "./components/SecureInputWarning";
import PausedBanner from "./components/PausedBanner";

import { ErrorBoundary } from "./components/ErrorBoundary";
import { Sidebar, SidebarSection, SECTIONS_CONFIG } from "./components/Sidebar";
import { SettingsModal, type SettingsCategory } from "./components/settings";
import { UsageModal } from "./components/usage/UsageScreen";
import { requestNewVoiceShortcut } from "./components/settings/voice-shortcuts/VoiceShortcutsSettings";
import { WhatsNewGate } from "./components/whats-new";
import { UpdateSetupGate } from "./components/update-setup";
import UpdateNotifier from "./components/update-checker";
import { AllSetDialog } from "./components/onboarding/AllSetDialog";
import { useSettings } from "./hooks/useSettings";
import { useSettingsStore } from "./stores/settingsStore";
import { firstAiModels, missingModels } from "./stores/aiModelsStore";
import { commands } from "@/bindings";
import { unwrapCommand } from "@/lib/commandResult";
import { developmentLabel } from "@/lib/development";
import { getLanguageDirection, initializeRTL } from "@/lib/utils/rtl";

/** Wizard step index (0 = welcome) to resume at when a returning user is
    missing a permission: the first permission step. */
const WIZARD_PERMISSIONS_STEP = 1;
/** Opens setup at its Downloading screen (`SETUP_DOWNLOAD_STEP` in
    window_presentation.rs). */
const WIZARD_DOWNLOAD_STEP = 4;

/** How long a launch waits to hear whether the models are downloaded. They
    usually answer within a second of the app starting. */
const MODELS_ANSWER_MS = 5000;

// If scheduling the window failed, retry the same screen visibly.
async function completeStartup(step: number | null, recovery: boolean) {
  try {
    unwrapCommand(await commands.completeWindowStartup(step, recovery));
  } catch (error) {
    console.error("Failed to open the startup window:", error);
    await commands
      .completeWindowStartup(step, true)
      .then(unwrapCommand)
      .catch(console.error);
  }
}

const renderSection = (section: SidebarSection) => {
  const ActiveComponent =
    SECTIONS_CONFIG[section]?.component || SECTIONS_CONFIG.home.component;
  return <ActiveComponent />;
};

function App() {
  const { t, i18n } = useTranslation();
  const [currentSection, setCurrentSection] = useState<SidebarSection>("home");
  // The open Settings modal's category, or null while it is closed.
  const [settingsCategory, setSettingsCategory] =
    useState<SettingsCategory | null>(null);
  // Usage is a modal like Settings; only one of them is open at a time.
  const [usageOpen, setUsageOpen] = useState(false);
  const openSettings = (category: SettingsCategory | null) => {
    if (category !== null) setUsageOpen(false);
    setSettingsCategory(category);
  };
  const openUsage = () => {
    setSettingsCategory(null);
    setUsageOpen(true);
  };
  const [sidebarCollapsed, setSidebarCollapsed] = useState(false);
  // Kicks off the settings store load as soon as the app mounts.
  const { settings } = useSettings();
  const direction = getLanguageDirection(i18n.language);
  const refreshAudioDevices = useSettingsStore(
    (state) => state.refreshAudioDevices,
  );
  const refreshOutputDevices = useSettingsStore(
    (state) => state.refreshOutputDevices,
  );
  // Set when startup finds a returning user's permissions in place, so the
  // shortcuts work while the models are checked.
  const [earlyInput, setEarlyInput] = useState(false);
  const inputStarted = useRef(
    new Set<"initializeEnigo" | "initializeShortcuts">(),
  );
  const devicesListed = useRef(false);
  const { presentation, contentReady } = useWindowPresentation((request) => {
    // The tray's Settings row asks for "settings", which opens the modal.
    if (request.section === "settings") {
      openSettings("general");
    } else if (request.section === "settings/ai_models") {
      // Write for me's card, when no model that can write is chosen.
      openSettings("ai_models");
    } else if (request.section === "usage") {
      openUsage();
    } else if (request.section === "shortcuts/add") {
      // The TalkMate Bar's "Add a Shortcut".
      setSettingsCategory(null);
      setUsageOpen(false);
      setCurrentSection("shortcuts");
      requestNewVoiceShortcut();
    } else if (request.section && request.section in SECTIONS_CONFIG) {
      setSettingsCategory(null);
      setUsageOpen(false);
      setCurrentSection(request.section as SidebarSection);
    }
  });
  const active =
    presentation !== null &&
    presentation.id > 0 &&
    presentation.setup_step === null;
  const initializeMain =
    active && (presentation.reveal || settings?.onboarding_completed === true);
  // Setup that ended with Practice greets the user over Home, once. The
  // other prompts wait until the greeting is closed.
  const [greeted, setGreeted] = useState<number>();
  const greeting =
    active && presentation.all_set === true && greeted !== presentation.id;
  const revealed = presentation?.reveal === true && !greeting;
  // What's New waits for update setup, if this version has it.
  const [updateSettled, setUpdateSettled] = useState(false);
  // Opening Settings dismisses the greeting.
  const settingsOpen = settingsCategory !== null;
  useEffect(() => {
    if (settingsOpen && presentation) setGreeted(presentation.id);
  }, [settingsOpen, presentation]);

  useLayoutEffect(() => {
    if (active) void contentReady();
  }, [active, contentReady]);

  const startupStarted = useRef(false);
  useEffect(() => {
    if (startupStarted.current) return;
    startupStarted.current = true;
    void checkOnboardingStatus();
  }, []);

  // Initialize RTL direction when language changes
  useEffect(() => {
    initializeRTL(i18n.language);
  }, [i18n.language]);

  // Turn on text insertion and the shortcuts once: early for a returning
  // user, otherwise when the main app opens. The audio device lists wait
  // for the main app.
  useEffect(() => {
    if (earlyInput || initializeMain) {
      for (const command of [
        "initializeEnigo",
        "initializeShortcuts",
      ] as const) {
        if (inputStarted.current.has(command)) continue;
        inputStarted.current.add(command);
        const start = () => commands[command]().then(unwrapCommand);
        void start().catch((error) => {
          console.warn("Failed to initialize:", error);
          // Retry the failed part only. A later presentation can try again.
          void start().catch((retryError) => {
            inputStarted.current.delete(command);
            console.warn("Failed to initialize:", retryError);
          });
        });
      }
    }
    if (initializeMain && !devicesListed.current) {
      devicesListed.current = true;
      refreshAudioDevices();
      refreshOutputDevices();
    }
  }, [
    earlyInput,
    initializeMain,
    presentation?.id,
    refreshAudioDevices,
    refreshOutputDevices,
  ]);

  // Early input shows its recording errors until startup picks a window.
  useRecordingErrors(active || (earlyInput && (presentation?.id ?? 0) === 0));

  // Listen for paste failures and show a toast.
  // The technical error detail is logged to talkmate.log on the Rust side
  // (see actions.rs `error!("Failed to paste transcription: ...")`),
  // so we show a localized, user-friendly message here instead of the raw error.
  // The window closed and the app keeps running: the deletes that waited
  // for their Undo are taken back, as Undo is out of reach.
  useEffect(() => {
    const hidden = listen("main-window-hidden", keepAllItems);
    // The window has the focus again only when it shows again.
    const focused = getCurrentWindow().onFocusChanged(
      ({ payload }) => payload && windowIsBack(),
    );
    return () => {
      hidden.then((fn) => fn());
      focused.then((fn) => fn());
    };
  }, []);

  useEffect(() => {
    const unlisten = listen("paste-error", () => {
      toast.error(t("errors.pasteFailedTitle"), {
        description: t("errors.pasteFailed"),
      });
    });
    return () => {
      unlisten.then((fn) => fn());
    };
  }, [t]);

  // Listen for model loading failures and show a toast
  useEffect(() => {
    const unlisten = listen<ModelStateEvent>("model-state-changed", (event) => {
      if (event.payload.event_type === "loading_failed") {
        toast.error(
          t("errors.modelLoadFailed", {
            model:
              event.payload.model_name || t("errors.modelLoadFailedUnknown"),
          }),
          {
            description: event.payload.error,
          },
        );
      }
    });
    return () => {
      unlisten.then((fn) => fn());
    };
  }, [t]);

  const checkOnboardingStatus = async () => {
    try {
      const hasCompletedOnboarding =
        unwrapCommand(await commands.getAppSettings()).onboarding_completed ===
        true;
      const currentPlatform = platform();

      // New user — run the full wizard from the welcome screen.
      if (!hasCompletedOnboarding) {
        await completeStartup(0, false);
        return;
      }

      // Returning user missing a required OS grant — resume at the permission
      // steps so the wizard walks them through re-granting.
      let needsPermissions = false;
      // Input starts early only when the checks find the permissions in
      // place. A check that fails or cannot tell leaves it to the main app.
      let permitted = false;
      if (currentPlatform === "macos") {
        try {
          const [hasAccessibility, hasMicrophone] = await Promise.all([
            checkAccessibilityPermission(),
            checkMicrophonePermission(),
          ]);
          permitted = hasAccessibility && hasMicrophone;
          needsPermissions = !permitted;
        } catch (e) {
          console.warn("Failed to check macOS permissions:", e);
        }
      } else if (currentPlatform === "windows") {
        try {
          const microphoneStatus =
            await commands.getWindowsMicrophonePermissionStatus();
          needsPermissions =
            microphoneStatus.supported &&
            microphoneStatus.overall_access === "denied";
          permitted =
            microphoneStatus.supported &&
            microphoneStatus.overall_access === "allowed";
        } catch (e) {
          console.warn("Failed to check Windows microphone permissions:", e);
        }
      } else {
        // Linux has no grant to check.
        permitted = true;
      }
      if (needsPermissions) {
        await completeStartup(WIZARD_PERMISSIONS_STEP, true);
        return;
      }

      // A dictation meanwhile waits for its model to get ready.
      if (permitted) setEarlyInput(true);
      // A fresh preview is also useful before choosing a speech model.
      // The Setup Assistant remains available from Help.
      if (developmentLabel) {
        await completeStartup(null, false);
        return;
      }

      // Permissions fine but a model in use is missing, such as the default
      // that replaced a removed model: setup downloads it before the app
      // opens. Models that do not answer in time are not held against a
      // launch into the tray.
      const models = await firstAiModels(MODELS_ANSWER_MS);
      if (models !== null && missingModels(models) !== null) {
        await completeStartup(WIZARD_DOWNLOAD_STEP, true);
        return;
      }
      await completeStartup(null, false);
    } catch (error) {
      console.error("Failed to check onboarding status:", error);
      await completeStartup(0, true);
    }
  };

  const content = (
    <div
      dir={direction}
      className="h-screen flex flex-col select-none cursor-default bg-canvas text-text-primary"
    >
      <ErrorBoundary context="Update setup">
        {initializeMain && (
          <UpdateSetupGate
            revealed={revealed}
            onSettled={() => setUpdateSettled(true)}
          />
        )}
      </ErrorBoundary>
      <ErrorBoundary context="What's New">
        {initializeMain && (
          <WhatsNewGate revealed={revealed && updateSettled} />
        )}
      </ErrorBoundary>
      {/* Headless: launch + tray-triggered update checks surface as toasts
            now that the About screen (and its inline checker) is gone. */}
      {initializeMain && !developmentLabel && <UpdateNotifier />}
      {developmentLabel && (
        <div className="pointer-events-none fixed inset-x-1/4 top-0 z-[65] flex h-8 items-center justify-center">
          <span className="truncate rounded-xs bg-nav-selection px-1.5 text-eyebrow text-nav-selection-text">
            {developmentLabel}
          </span>
        </div>
      )}
      {/* The sidebar sits on the canvas; the screen content is a lifted
            panel inset from the window edges. On macOS the title bar
            is a transparent overlay, so `window-chrome-offset` clears the
            traffic lights. */}
      {/* Only macOS has the transparent overlay strip, so the 32pt band at
            the top of the window is ours to furnish. */}
      {platform() === "macos" && (
        <>
          {/* Stands in for the title bar the Overlay style takes away:
                drag to move, double-click to zoom. Tauri only treats a
                direct hit on this element as a drag, so the toggle button
                layered above still clicks normally. Height tracks the
                `window-chrome-offset` padding that clears this strip. */}
          <div
            data-tauri-drag-region
            className="fixed top-0 inset-x-0 h-8 z-40"
          />
          {/* Sidebar toggle on the window controls' axis, as in the native
                title bar: a 28pt hit area at 88pt leading, centered in the
                32pt strip so the glyph lands on the traffic lights' axis,
                with the design's 12pt panel glyph. */}
          <button
            onClick={() => setSidebarCollapsed((collapsed) => !collapsed)}
            data-tip={t("sidebar.toggle")}
            aria-label={t("sidebar.toggle")}
            className="fixed top-[2px] start-[88px] z-50 w-7 h-7 flex items-center justify-center cursor-pointer active:scale-[0.94] text-text-muted hover:text-text-primary transition-[color,background-color,border-color,scale] duration-100"
          >
            <svg
              width="12"
              height="12"
              viewBox="0 0 12 12"
              fill="none"
              stroke="currentColor"
              strokeWidth="1"
            >
              <rect x="0.5" y="0.5" width="11" height="11" rx="2" />
              <line x1="4.2" y1="1" x2="4.2" y2="11" />
            </svg>
          </button>
        </>
      )}
      <div className="flex-1 flex overflow-hidden window-chrome-offset">
        {!sidebarCollapsed && (
          <Sidebar
            activeSection={currentSection}
            onSectionChange={setCurrentSection}
            settingsOpen={settingsCategory !== null}
            onOpenSettings={openSettings}
            usageOpen={usageOpen}
            onOpenUsage={openUsage}
            onOpenSetupAssistant={() =>
              void commands.openSetupAssistant().catch(console.warn)
            }
          />
        )}
        <div
          className={`flex-1 min-w-0 flex py-1.5 pe-1.5 overflow-hidden ${
            sidebarCollapsed ? "ps-1.5" : ""
          }`}
        >
          <main className="flex-1 min-w-0 flex flex-col bg-surface rounded-xl border border-border overflow-hidden">
            <div className="flex-1 overflow-y-auto">
              <div className="px-11 max-[1099px]:px-6 pt-6 flex flex-col gap-3 empty:hidden">
                <PausedBanner hidden={currentSection === "home"} />
                <SecureInputWarning />
              </div>
              {renderSection(currentSection)}
            </div>
          </main>
        </div>
      </div>
      {greeting && <AllSetDialog onClose={() => setGreeted(presentation.id)} />}
      <SettingsModal
        category={settingsCategory}
        onCategoryChange={setSettingsCategory}
        onClose={() => setSettingsCategory(null)}
      />
      {usageOpen && <UsageModal onClose={() => setUsageOpen(false)} />}
    </div>
  );

  return (
    <>
      <AppToaster />
      <TipLayer />
      {content}
    </>
  );
}

export default App;
