import {
  Fragment,
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useMemo,
  useState,
  type CSSProperties,
  type ReactNode,
} from "react";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { platform } from "@tauri-apps/plugin-os";
import { useTranslation } from "react-i18next";
import { commands } from "@/bindings";
import { useSettingsStore } from "@/stores/settingsStore";
import { unwrapCommand } from "@/lib/commandResult";
import { logInternalError } from "@/lib/internalLog";
import { BARS } from "../icons/TalkMateLogo";
import { Butterfly } from "./Butterfly";
import { Copy, MeadowIcon, Scenes, type Scene } from "./Meadow";
import { MicrophoneStep } from "./MicrophoneStep";
import { PermissionStep } from "./PermissionStep";
import { DownloadStep } from "./DownloadStep";
import { PracticeStep } from "./PracticeStep";
import { useSetupModels } from "./useSetupModels";
import type { OSKey } from "./usePermission";
import "./butterfly.css";
import "./fonts.css";
import "./onboarding.css";

interface OnboardingWizardProps {
  /** Setup is done. `practiced`: it ended with Practice (finished or
      skipped), so the app greets the user over Home. */
  onComplete: (practiced: boolean) => Promise<void> | void;
  /** Where to start: 0 is Welcome, `RECOVERY_ENTRY` the first permission
      step (permissions revoked after first run), `DOWNLOAD_ENTRY` the
      Downloading screen (models missing). */
  initialStep?: number;
  onReady: () => Promise<unknown> | void;
  isCurrent?: () => boolean;
}

type StepKind = "mic" | "accessibility" | "input" | "download" | "practice";

/** Entry points the backend opens setup at (App.tsx, window_presentation.rs). */
const RECOVERY_ENTRY = 1;
/** Must match `SETUP_DOWNLOAD_STEP` in window_presentation.rs. */
const DOWNLOAD_ENTRY = 4;

const PLATFORMS: Record<OSKey, { permission?: "accessibility" | "input" }> = {
  macos: { permission: "accessibility" },
  windows: {},
  linux: { permission: "input" },
};

/** Welcome is step 0; these follow it as steps 1, 2, … */
const stepsFor = (os: OSKey): StepKind[] => [
  "mic",
  ...(PLATFORMS[os].permission ? [PLATFORMS[os].permission] : []),
  "download",
  "practice",
];

/** The scene behind each step. */
const SCENE: Record<StepKind, Scene> = {
  mic: "mic",
  accessibility: "access",
  input: "access",
  download: "walk",
  practice: "practice",
};

/** The headline's faces, asked for by name so they are loaded before the
    window shows. */
const FONTS = ['445 1em "Fraunces"', 'italic 415 1em "Fraunces"'];

const alwaysCurrent = () => true;

function detectOS(): OSKey {
  const p = platform();
  if (p === "windows") return "windows";
  if (p === "macos") return "macos";
  return "linux";
}

export default function OnboardingWizard({
  onComplete,
  initialStep = 0,
  onReady,
  isCurrent = alwaysCurrent,
}: OnboardingWizardProps) {
  const os = useMemo(detectOS, []);
  const steps = useMemo(() => stepsFor(os), [os]);
  const [step, setStep] = useState(() =>
    initialStep === DOWNLOAD_ENTRY
      ? steps.indexOf("download") + 1
      : Math.min(Math.max(0, initialStep), steps.length),
  );
  const refreshAudioDevices = useSettingsStore((s) => s.refreshAudioDevices);
  const refreshOutputDevices = useSettingsStore((s) => s.refreshOutputDevices);
  // Opened at the Downloading screen, setup only gets a returning user's
  // missing models, such as the default that replaced a removed model, and
  // then opens the app.
  const downloadOnly = initialStep === DOWNLOAD_ENTRY;
  const returning = useSettingsStore((s) => s.settings?.onboarding_completed);
  const [retryFinish, setRetryFinish] = useState<(() => void) | null>(null);
  // The models download in the background from the first step on.
  const models = useSetupModels(step >= 1, !!returning);
  const { retry: retryModels } = models;

  const finishing = useRef(false);
  const finish = useCallback(
    async (practiced: boolean) => {
      if (finishing.current) return;
      finishing.current = true;
      // Windows used to ask to run in the background; first runs now just
      // start with Windows (the user can turn it off in Settings).
      const firstRun =
        !useSettingsStore.getState().settings?.onboarding_completed;
      try {
        unwrapCommand(await commands.completeTalkmateOnboarding());
      } catch (error) {
        // The models are not usable after all: check them again from the
        // Downloading screen, which moves on once they are.
        logInternalError("Could not finish model setup", error);
        retryModels();
        setStep(steps.indexOf("download") + 1);
        finishing.current = false;
        return;
      }
      if (os === "windows" && firstRun)
        await commands.changeAutostartSetting(true).catch(console.warn);
      await Promise.all([refreshAudioDevices(), refreshOutputDevices()]);
      const openApp = async () => {
        if (finishing.current) return;
        finishing.current = true;
        try {
          await onComplete(practiced);
        } catch (error) {
          logInternalError("Could not open the main window", error);
          finishing.current = false;
          setRetryFinish(() => openApp);
          setStep(steps.indexOf("download") + 1);
        }
      };
      finishing.current = false;
      await openApp();
    },
    [
      onComplete,
      refreshAudioDevices,
      refreshOutputDevices,
      steps,
      os,
      retryModels,
    ],
  );

  const kind = step === 0 ? null : steps[step - 1];

  // Register the actual shortcuts before first-run setup has completed.
  const dictating = kind === "practice";
  useEffect(() => {
    if (!dictating) return;
    Promise.all([
      commands.initializeEnigo(),
      commands.initializeShortcuts(),
    ]).catch(() => {});
  }, [dictating]);
  // The Downloading screen only shows while there is still something to wait for.
  const skipsDownload = (target: number) =>
    steps[target - 1] === "download" && models.ready;
  const go = (direction: 1 | -1) => {
    let target = step + direction;
    if (skipsDownload(target)) target += direction;
    if (target > steps.length) void finish(steps[step - 1] === "practice");
    else setStep(Math.max(0, target));
  };
  const next = () => go(1);
  const back = () => go(-1);
  const toPractice = useCallback(
    () => setStep(steps.indexOf("practice") + 1),
    [steps],
  );
  const toApp = useCallback(() => void finish(false), [finish]);

  let content: ReactNode;
  if (kind === null) {
    content = <WelcomeStep onNext={next} />;
  } else if (kind === "mic") {
    content = <MicrophoneStep os={os} onNext={next} onBack={back} />;
  } else if (kind === "accessibility" || kind === "input") {
    content = (
      <PermissionStep kind={kind} os={os} onNext={next} onBack={back} />
    );
  } else if (kind === "download") {
    content = (
      <DownloadStep
        models={models}
        retryFinish={retryFinish}
        onDone={downloadOnly ? toApp : toPractice}
        onBack={() => {
          setRetryFinish(null);
          back();
        }}
      />
    );
  } else {
    content = <PracticeStep os={os} onDone={next} onBack={back} />;
  }

  return (
    <WizardCanvas onReady={onReady} isCurrent={isCurrent} os={os}>
      <StageBar steps={steps} current={kind} />
      <Scenes shown={kind === null ? "welcome" : SCENE[kind]} />
      {/* Keyed by step so each screen mounts fresh: its hook state
          (permission, mic check, practice) must not bleed across steps. */}
      <Fragment key={step}>{content}</Fragment>
    </WizardCanvas>
  );
}

/** Native presentation owns the window frame; content follows its viewport. */
function WizardCanvas({
  children,
  onReady,
  isCurrent,
  os,
}: {
  children: ReactNode;
  onReady: () => Promise<unknown> | void;
  isCurrent: () => boolean;
  os: OSKey;
}) {
  useLayoutEffect(() => {
    let cancelled = false;
    const ownsWindow = () => !cancelled && isCurrent();
    void (async () => {
      await getCurrentWindow().hide().catch(console.warn);
      await Promise.all(FONTS.map((font) => document.fonts.load(font))).catch(
        () => {},
      );
      await document.fonts.ready.catch(() => {});
      if (ownsWindow()) await Promise.resolve(onReady()).catch(console.warn);
    })();
    return () => {
      cancelled = true;
    };
  }, [onReady, isCurrent]);

  return (
    <div data-setup-assistant data-os={os} className="setup-canvas select-none">
      <div className="setup-drag" data-tauri-drag-region />
      {children}
    </div>
  );
}

/** Rough widths of a headline's letters, in ems, to size it to its frame:
    Fraunces for Latin, wider system faces for the rest. */
function headlineWidth(line: string) {
  let width = 0;
  for (const char of line) {
    if (/\p{M}/u.test(char)) continue;
    const code = char.codePointAt(0)!;
    width +=
      code >= 0x2e80 ? 1 : code < 0x250 || code >> 8 === 0x1e ? 0.43 : 0.52;
  }
  return width;
}
/** The widest line the Welcome headline holds at its full size, in ems. */
const HEADLINE_FITS = 6.3;
/** The smallest the headline shrinks to before its lines wrap. */
const HEADLINE_MIN = 0.58;

function WelcomeStep({ onNext }: { onNext: () => void }) {
  const { t } = useTranslation();
  const line1 = t("onboarding.setup.welcome.line1");
  const line2 = t("onboarding.setup.welcome.line2");
  const highlight = t("onboarding.setup.welcome.highlight");
  const fit =
    HEADLINE_FITS /
    Math.max(headlineWidth(line1), headlineWidth(`${line2} ${highlight}`));
  // The butterfly takes the place of the dot on the word's last "i".
  const dot = highlight.lastIndexOf("i");
  const visitor = (
    <span className="setup-visitor" aria-hidden="true">
      <Butterfly />
    </span>
  );
  return (
    <Copy layout="welcome">
      <h1
        className="setup-heading"
        data-wrap={fit < HEADLINE_MIN}
        style={
          { "--fit": Math.min(1, Math.max(HEADLINE_MIN, fit)) } as CSSProperties
        }
      >
        <span className="setup-line">{line1}</span> <br />
        <span className="setup-line">
          {line2}{" "}
          <em>
            {dot < 0 ? (
              <>
                {highlight}
                {visitor}
              </>
            ) : (
              <>
                {highlight.slice(0, dot)}
                <span className="setup-perch">
                  <span className="setup-stem">{highlight[dot]}</span>
                  {visitor}
                </span>
                {highlight.slice(dot + 1)}
              </>
            )}
          </em>
        </span>
      </h1>
      <div className="setup-actions">
        <button type="button" className="setup-button" onClick={onNext}>
          {t("onboarding.setup.actions.getStarted")}
          <MeadowIcon shape="next" />
        </button>
      </div>
    </Copy>
  );
}

/** The stage a step belongs to; Downloading counts as Practice, since it
    leads into it. */
const stageFor = (kind: StepKind | null) =>
  kind === null ? "welcome" : kind === "download" ? "practice" : kind;

/**
 * The floating bar: the logo, and the stages of setup with the current one
 * marked. The stages only show where setup stands. Moving is the screen's
 * own buttons, so no step can be jumped over.
 */
function StageBar({
  steps,
  current,
}: {
  steps: StepKind[];
  current: StepKind | null;
}) {
  const { t } = useTranslation();
  const stages = [
    "welcome",
    ...steps.filter((kind) => kind !== "download"),
  ] as const;
  const at = stages.indexOf(stageFor(current));
  return (
    <header className="setup-nav" data-tauri-drag-region>
      {/* eslint-disable i18next/no-literal-string -- brand wordmark, not translatable */}
      <div className="setup-brand" dir="ltr" role="img" aria-label="TalkMate">
        <svg viewBox="0 0 64 64" fill="currentColor" aria-hidden="true">
          {BARS.map((bar) => (
            <rect
              key={bar.x}
              x={bar.x}
              y={(64 - bar.h) / 2}
              width="7"
              height={bar.h}
              rx="3.5"
            />
          ))}
        </svg>
        Talk<em>Mate</em>
      </div>
      {/* eslint-enable i18next/no-literal-string */}
      <nav aria-label={t("sidebar.setupAssistant")}>
        <ol className="setup-stages">
          {stages.map((stage, index) => (
            <li
              key={stage}
              aria-current={index === at ? "step" : undefined}
              data-done={index < at}
            >
              {index < at && <MeadowIcon shape="done" />}
              {t(
                `onboarding.setup.tabs.${stage === "mic" ? "microphone" : stage}`,
              )}
            </li>
          ))}
        </ol>
      </nav>
    </header>
  );
}
