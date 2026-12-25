import { useEffect, useState, type CSSProperties } from "react";
import { useTranslation } from "react-i18next";
import { toast } from "@ui-sdk/react/toast";
import { AudioWaveform, useAudioWaveform } from "../ui/AudioWaveform";
import { Dropdown } from "../ui/Dropdown";
import { useMicrophoneCheck } from "@/hooks/useMicrophoneCheck";
import { BackButton, Copy, Heading, MeadowIcon } from "./Meadow";
import { usePermission, type OSKey } from "./usePermission";

/** No sound for this long after listening starts suggests the wrong mic. */
const SILENCE_HINT_MS = 6000;

/** How many times the Dictation Capsule's own size the test capsule is. It
    follows the frame, as the rest of the screen does (`--q` in the styles). */
const capsuleScale = () => {
  const q = Math.min(window.innerWidth, window.innerHeight * 1.6) / 100;
  return Math.round(Math.min(3, Math.max(2, 0.24 * q)) * 20) / 20;
};

function useCapsuleScale() {
  const [scale, setScale] = useState(capsuleScale);
  useEffect(() => {
    const resize = () => setScale(capsuleScale());
    window.addEventListener("resize", resize);
    return () => window.removeEventListener("resize", resize);
  }, []);
  return scale;
}

/**
 * Microphone access and the mic test in one screen. Without access it asks
 * for it (macOS) or points to the switch in Windows Settings. With access it
 * shows the Dictation Capsule's live waveform above the microphone picker.
 */
export function MicrophoneStep({
  os,
  onNext,
  onBack,
}: {
  os: OSKey;
  onNext: () => void;
  onBack: () => void;
}) {
  const { t } = useTranslation();
  const permission = usePermission("mic", os);
  const testing = permission.granted === true;
  const check = useMicrophoneCheck(testing);
  const heard = check.hasHeardSound && check.status !== "error";
  const scale = useCapsuleScale();
  const waveform = useAudioWaveform(
    testing,
    check.status === "listening" ? "listening" : "resting",
    scale,
    true,
  );
  const { update, reset } = waveform;
  useEffect(() => {
    if (check.levels.length) update(check.levels);
    else reset();
  }, [check.levels, update, reset]);

  // Suggest another microphone when nothing comes through for a while.
  const [silent, setSilent] = useState(false);
  useEffect(() => {
    setSilent(false);
    if (!testing || heard || check.updating) return;
    const timer = setTimeout(() => setSilent(true), SILENCE_HINT_MS);
    return () => clearTimeout(timer);
  }, [testing, heard, check.updating, check.selected]);

  // A stream that fails or drops reopens by itself after a moment.
  const failed = check.status === "error";
  const { retry } = check;
  useEffect(() => {
    if (!testing || !failed) return;
    const timer = setTimeout(retry, 2000);
    return () => clearTimeout(timer);
  }, [testing, failed, retry]);
  const showHint = testing && !heard && (silent || failed);

  const [leaving, setLeaving] = useState(false);
  const next = async () => {
    if (leaving) return;
    setLeaving(true);
    try {
      await check.stop();
      onNext();
    } catch (error) {
      toast.error(String(error));
      setLeaving(false);
    }
  };

  const back = <BackButton onClick={onBack} />;
  // Until the first check answers, only the scene shows.
  if (permission.granted === null) return back;

  if (!testing) {
    return (
      <>
        <Copy data-state={os === "macos" ? "ask" : "off"}>
          <Heading i18nKey="onboarding.setup.mic.ask" />
          {os !== "macos" && (
            <p className="setup-text">{t("onboarding.setup.mic.off")}</p>
          )}
          <div className="setup-actions">
            <button
              type="button"
              className="setup-button"
              onClick={() => void permission.request()}
            >
              {t(
                os === "macos"
                  ? "onboarding.setup.mic.allow"
                  : "onboarding.setup.mic.openSettings",
              )}
              <MeadowIcon shape={os === "macos" ? "next" : "open"} />
            </button>
          </div>
        </Copy>
        {back}
      </>
    );
  }

  return (
    <>
      <Copy layout="testing" data-state={heard ? "heard" : "test"}>
        <Heading
          i18nKey={
            heard ? "onboarding.setup.mic.heard" : "onboarding.setup.mic.speak"
          }
        />
        <div
          className="setup-capsule"
          style={{ "--u": `${scale}px` } as CSSProperties}
        >
          <AudioWaveform waveform={waveform} />
        </div>
        <Dropdown
          label={t("settings.sound.microphone.title")}
          className="setup-choice"
          selectedValue={check.selected}
          disabled={check.updating}
          onSelect={(value) => void check.select(value)}
          options={[
            {
              value: "default",
              label: t(
                check.usesClamshell
                  ? "onboarding.setup.mic.useRegular"
                  : "settings.sound.microphone.systemDefault",
              ),
            },
            ...check.devices.map((device) => ({
              value: device.name,
              label: device.name,
            })),
          ]}
        />
        <div className="setup-actions">
          <button
            type="button"
            className="setup-button"
            // After the silence hint, let people through anyway: a mic the
            // check cannot hear must not trap them in setup.
            disabled={(!heard && !showHint) || leaving}
            onClick={() => void next()}
          >
            {t("onboarding.setup.actions.next")}
          </button>
        </div>
        <p className="setup-hint" aria-live="polite">
          {showHint && t("onboarding.setup.mic.silent")}
        </p>
      </Copy>
      {back}
    </>
  );
}
