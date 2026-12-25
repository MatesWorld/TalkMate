import React, { useEffect, useState } from "react";
import { Radio, RadioGroup } from "@ui-sdk/react/radio";
import { useTranslation } from "react-i18next";
import type { DictationIndicator } from "@/bindings";
import { useSettings } from "../../hooks/useSettings";
import { AudioWaveform, useAudioWaveform } from "../ui/AudioWaveform";
import { DictationOrb, useDictationOrb } from "../ui/DictationOrb";
import { SettingContainer } from "../ui/SettingContainer";

const PILL_SCALE = 0.8;

/** The Dictation Capsule's look: a picture button for the orb and one for the
    waveform pill, both moving as if the user were speaking. Like the live
    transcript, not offered while the capsule is hidden. */
export const DictationIndicatorRow: React.FC = () => {
  const { t } = useTranslation();
  const { getSetting, updateSetting } = useSettings();
  const [reduceMotion] = useState(
    () => matchMedia("(prefers-reduced-motion: reduce)").matches,
  );
  const [visible, setVisible] = useState(() => !document.hidden);
  const shown = getSetting("overlay_style") !== "none";
  // Closing the main window only hides it, which may leave this page open.
  const moving = shown && visible && !reduceMotion;
  const orb = useDictationOrb(moving, false, 56);
  const waveform = useAudioWaveform(moving, "listening", PILL_SCALE);
  const { update: updateOrb } = orb;
  const { update: updateWaveform } = waveform;

  useEffect(() => {
    const sync = () => setVisible(!document.hidden);
    document.addEventListener("visibilitychange", sync);
    return () => document.removeEventListener("visibilitychange", sync);
  }, []);

  // Simulated speech, at the backend's ~30 updates a second: 2.4 s of
  // talking, then a 0.8 s pause.
  useEffect(() => {
    if (!moving) return;
    const started = performance.now();
    const timer = setInterval(() => {
      const time = performance.now() - started;
      const levels = [
        time % 3200 < 2400 ? 0.08 + 0.14 * Math.abs(Math.sin(time / 230)) : 0,
      ];
      updateOrb(levels);
      updateWaveform(levels);
    }, 33);
    return () => clearInterval(timer);
  }, [moving, updateOrb, updateWaveform]);

  if (!shown) return null;
  const current = getSetting("dictation_indicator") ?? "orb";
  // The UI SDK's radio group: the arrow keys move to the other look and pick
  // it, as in any radio group.
  const option = (value: DictationIndicator, picture: React.ReactNode) => (
    <Radio
      value={value}
      className="group flex cursor-pointer flex-col items-center gap-1.5"
    >
      <span className="flex h-[62px] w-[88px] items-center justify-center rounded-lg border-2 border-transparent bg-surface-sunk transition-colors group-hover:border-border-strong group-data-checked:border-accent">
        {picture}
      </span>
      <span className="text-small text-text-muted transition-colors group-hover:text-text-secondary group-data-checked:text-accent">
        {t(`settings.general.indicator.${value}`)}
      </span>
    </Radio>
  );

  return (
    <SettingContainer
      title={t("settings.general.indicator.label")}
      description=""
      grouped
    >
      <RadioGroup
        value={current}
        onValueChange={(value) => {
          if (value) void updateSetting("dictation_indicator", value);
        }}
        aria-label={t("settings.general.indicator.label")}
        className="flex gap-2.5 py-1.5"
      >
        {option("orb", <DictationOrb orb={orb} />)}
        {option(
          "capsule",
          // The capsule's plain pill (RecordingOverlay.css), scaled down.
          <span
            className="flex rounded-full bg-surface-raised shadow-soft"
            style={{ padding: `${3 * PILL_SCALE}px ${12.5 * PILL_SCALE}px` }}
          >
            <AudioWaveform waveform={waveform} />
          </span>,
        )}
      </RadioGroup>
    </SettingContainer>
  );
};
