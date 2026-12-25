import React, { useLayoutEffect, useRef } from "react";
import type { DictationIndicator } from "@/bindings";
import { AudioWaveform, useAudioWaveform } from "@/components/ui/AudioWaveform";
import { DictationOrb, useDictationOrb } from "@/components/ui/DictationOrb";

// The Dictation Capsule and the live transcript card beneath it, as the
// overlay (RecordingOverlay.tsx) and the Write for me editor (write.tsx)
// both draw them.

/** What was heard so far, split in two: the text the previous update also
    had, then the words new or revised since. */
export interface LiveTranscript {
  settled: string;
  tentative: string;
  /** Text that follows the words heard, when they go into the middle of
      a request typed before. */
  rest?: string;
}

interface CapsuleButton {
  label: string;
  onPress: () => void;
  keys?: string;
  /** Pressing does nothing, and the button looks the same. */
  disabled?: boolean;
}

export interface CapsuleControls {
  cancel: CapsuleButton;
  /** Null keeps ✓'s place but hides it, so the capsule never changes size. */
  accept: CapsuleButton | null;
}

const CANCEL_GLYPH = (
  <path
    d="M4 4 L12 12 M12 4 L4 12"
    stroke="currentColor"
    strokeWidth="1.8"
    strokeLinecap="round"
  />
);
const ACCEPT_GLYPH = (
  <path
    d="M3.5 8.5 L6.5 11.5 L12.5 4.5"
    stroke="currentColor"
    strokeWidth="1.8"
    strokeLinecap="round"
    strokeLinejoin="round"
    fill="none"
  />
);

const CapButton: React.FC<CapsuleButton & { kind: "cancel" | "accept" }> = ({
  kind,
  label,
  onPress,
  keys,
  disabled,
}) => (
  <button
    type="button"
    className={`cap-btn ${kind}`}
    aria-label={label}
    aria-keyshortcuts={keys}
    aria-disabled={disabled || undefined}
    onClick={() => {
      if (!disabled) onPress();
    }}
  >
    <svg viewBox="0 0 16 16" aria-hidden="true">
      {kind === "cancel" ? CANCEL_GLYPH : ACCEPT_GLYPH}
    </svg>
  </button>
);

/**
 * The Dictation Capsule: the Voice Ring or the waveform pill, with cancel
 * and ✓ either side while it is hands-free. `working` rests the indicator
 * and pulses it slowly. With `say`, the indicator is a button.
 */
export const DictationCapsule: React.FC<{
  indicator: DictationIndicator;
  orb: ReturnType<typeof useDictationOrb>;
  waveform: ReturnType<typeof useAudioWaveform>;
  controls?: CapsuleControls;
  working?: boolean;
  say?: { label: string; onPress: () => void };
}> = ({ indicator, orb, waveform, controls, working, say }) => {
  const shown =
    indicator === "orb" ? (
      <DictationOrb orb={orb} />
    ) : (
      <AudioWaveform waveform={waveform} />
    );
  return (
    <div
      className={`cap ${indicator} ${controls ? "controls" : "plain"}${working ? " write-working" : ""}`}
    >
      {controls && <CapButton kind="cancel" {...controls.cancel} />}
      {say ? (
        <button
          type="button"
          className="cap-say"
          aria-label={say.label}
          title={say.label}
          onClick={say.onPress}
        >
          {shown}
        </button>
      ) : (
        shown
      )}
      {controls &&
        (controls.accept ? (
          <CapButton kind="accept" {...controls.accept} />
        ) : (
          <span className="cap-btn accept ghost" aria-hidden="true" />
        ))}
    </div>
  );
};

/**
 * The live transcript card. It keeps its place while empty, so the capsule
 * never moves as the first words arrive. Once recording stops, every word
 * counts as settled. A `placeholder` shows, quieter and centred, until words
 * arrive. `centred` centres the words too, keeping the last lines of a long
 * text in view.
 * `children` replaces the text with a field to type in. With `press`, the
 * card is a button; it acts on pointer down, as the overlay never becomes
 * the key window and a click arrives late.
 */
export const LiveTranscriptCard: React.FC<{
  transcript: LiveTranscript | null;
  listening: boolean;
  placeholder?: string;
  centred?: boolean;
  press?: { label: string; onPress: () => void };
  children?: React.ReactNode;
}> = ({ transcript, listening, placeholder, centred, press, children }) => {
  const pointerAt = useRef(-Infinity);
  const settled = transcript?.settled ?? "";
  const tentative = transcript?.tentative ?? "";
  const rest = transcript?.rest ?? "";
  const empty = !settled && !tentative && !rest;
  // Words that go into the middle of a request stay in view, whatever
  // follows them: the card shows the lines they are on.
  const heardEnd = useRef<HTMLSpanElement>(null);
  useLayoutEffect(() => {
    if (rest) heardEnd.current?.scrollIntoView({ block: "nearest" });
  }, [settled, tentative, rest, centred]);
  const hidden = !transcript && !placeholder && !children;
  const pressProps = press && {
    role: "button",
    tabIndex: 0,
    "aria-label": press.label,
    onPointerDown: (event: React.PointerEvent) => {
      if (event.button !== 0) return;
      pointerAt.current = performance.now();
      press.onPress();
    },
    onClick: () => {
      if (performance.now() - pointerAt.current > 1000) press.onPress();
    },
    onKeyDown: (event: React.KeyboardEvent) => {
      if (event.key !== "Enter" && event.key !== " ") return;
      event.preventDefault();
      press.onPress();
    },
  };
  return (
    <div
      className={`live-card${hidden ? " empty" : ""}${children ? " editor" : ""}${press ? " pressable" : ""}${empty && placeholder ? " waiting" : ""}${centred ? " centred" : ""}`}
      {...pressProps}
    >
      {children ?? (
        <div
          className={`live-text${rest ? " inserting" : ""}`}
          dir="auto"
          aria-live={placeholder !== undefined ? "polite" : undefined}
        >
          {empty && placeholder ? (
            <p className="live-placeholder">{placeholder}</p>
          ) : (
            <p>
              {listening ? settled : settled + tentative}
              {listening && tentative && (
                <span className="live-tentative">{tentative}</span>
              )}
              {rest && <span ref={heardEnd} />}
              {rest}
            </p>
          )}
        </div>
      )}
    </div>
  );
};
