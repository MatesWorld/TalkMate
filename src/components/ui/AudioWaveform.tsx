import { useCallback, useEffect, useRef } from "react";

// Springy waveform — 10 bars on a flat-topped envelope. Each bar is an
// under-damped spring chasing the live level, with a ripple phase cascading
// out from the center, so bars overshoot and settle with a bounce. While
// processing, a crest rolls across instead (the iOS keyboard's WaveformView).
const WAVE_PATTERN = [0.77, 0.87, 0.93, 0.98, 1.0, 1.0, 0.98, 0.93, 0.87, 0.77];
const BAR_MIN = 3; // resting height — a round dot
const BAR_MAX = 20;
const SPRING_K = 180; // spring constant
const SPRING_DAMP = 12; // under-damped → visible overshoot
const PROCESSING_LEVEL = 0.45; // processing wave height, as a share of a full bar
const RELEASE_TAU = 0.1; // seconds; a gentle release falls ~98% in 400 ms

/** Listening follows the live level; resting settles to dots; processing rolls a wave. */
export type WaveformMode = "listening" | "resting" | "processing";

/** Keep layout fixed while preserving round ends at every visual height. */
function drawBar(bar: HTMLElement, height: number, scale: number) {
  const stretch = Math.max(BAR_MIN, Math.min(BAR_MAX, height)) / BAR_MAX;
  bar.style.transform = `scaleY(${stretch})`;
  bar.style.borderRadius = `${(BAR_MIN * scale) / 2}px / ${(BAR_MIN * scale) / (2 * stretch)}px`;
}

/**
 * Shared audio response and animation for the Dictation Capsule and setup.
 * `gentleRelease` eases the last movement into silence on the mic test.
 */
export function useAudioWaveform(
  active: boolean,
  mode: WaveformMode = "listening",
  scale = 1,
  gentleRelease = false,
) {
  const levelRef = useRef(0);
  const springHRef = useRef<number[]>(new Array(WAVE_PATTERN.length).fill(0));
  const springVRef = useRef<number[]>(new Array(WAVE_PATTERN.length).fill(0));
  const waveRef = useRef<HTMLDivElement>(null);
  const wakeRef = useRef(() => {});
  const reset = useCallback(() => {
    levelRef.current = 0;
    springHRef.current.fill(0);
    springVRef.current.fill(0);
    for (const bar of waveRef.current?.querySelectorAll(":scope > i") ?? []) {
      drawBar(bar as HTMLElement, BAR_MIN, scale);
    }
  }, [scale]);
  const update = useCallback((levels: number[]) => {
    const mean = levels.length
      ? levels.reduce(
          (sum, value) =>
            sum +
            (Number.isFinite(value) ? Math.max(0, Math.min(1, value)) : 0),
          0,
        ) / levels.length
      : 0;
    const target = Math.min(1, mean * 4);
    levelRef.current = levelRef.current * 0.6 + target * 0.4;
    wakeRef.current();
  }, []);

  // Drive the waveform every frame: each bar's spring integrates toward a
  // goal set by the live level, the envelope, and a center-out ripple — so
  // bars overshoot and settle with a bounce. While processing, the goal is a
  // crest rolling from the first bar to the last (the capsule's cancel side
  // toward accept) and the loop keeps running, unless motion is reduced.
  // Otherwise, once settled, sleep until another audio update or state change
  // needs a frame.
  useEffect(() => {
    if (!active) return;
    const reduceMotion = window.matchMedia(
      "(prefers-reduced-motion: reduce)",
    ).matches;
    // Reduced motion holds the processing wave still at half height.
    const rolling = mode === "processing" && !reduceMotion;
    let raf = 0;
    let last = performance.now();
    const tick = (now: number) => {
      raf = 0;
      const dt = Math.min(0.05, (now - last) / 1000);
      last = now;
      const bars = waveRef.current?.querySelectorAll(":scope > i");
      let settled = true;
      if (bars) {
        const level = mode === "listening" ? levelRef.current : 0;
        // Square-root response: typical speech sits mid-scale, and a linear
        // map leaves the bars hovering low. The curve lifts mid levels toward
        // the peak (Wispr-style tall bars) while quiet input still rests.
        const shaped = level > 0.03 ? Math.sqrt(level) : 0;
        const time = now / 1000;
        const springs = springHRef.current;
        const vels = springVRef.current;
        const releasing =
          gentleRelease &&
          mode === "listening" &&
          shaped === 0 &&
          !reduceMotion;
        const release = releasing ? Math.exp(-dt / RELEASE_TAU) : 0;
        const center = (WAVE_PATTERN.length - 1) / 2;
        for (let i = 0; i < bars.length; i++) {
          let goal: number;
          if (mode === "processing") {
            const wave = rolling
              ? 0.5 + 0.5 * Math.sin(time * 6 - i * 0.7)
              : 0.5;
            goal =
              PROCESSING_LEVEL * (BAR_MAX - BAR_MIN) * WAVE_PATTERN[i] * wave;
          } else {
            const d = Math.abs(i - center);
            const ripple = reduceMotion
              ? 1
              : 0.72 + 0.28 * Math.sin(time * 7 - d * 0.8);
            goal = shaped * (BAR_MAX - BAR_MIN) * WAVE_PATTERN[i] * ripple;
          }
          let h: number;
          if (reduceMotion) {
            // No bounce or ripple — bars track the goal directly.
            h = BAR_MIN + goal;
          } else if (releasing) {
            // Only after the live signal reaches silence. Decay from the
            // current height so the spring cannot bounce off the resting dot.
            const lift = springs[i] * release;
            springs[i] = lift < 0.05 ? 0 : lift;
            vels[i] = 0;
            if (springs[i] > 0) settled = false;
            h = BAR_MIN + springs[i];
          } else {
            vels[i] +=
              (SPRING_K * (goal - springs[i]) - SPRING_DAMP * vels[i]) * dt;
            springs[i] += vels[i] * dt;
            if (
              goal === 0 &&
              Math.abs(springs[i]) < 0.01 &&
              Math.abs(vels[i]) < 0.05
            ) {
              springs[i] = 0;
              vels[i] = 0;
            } else {
              settled = false;
            }
            h = BAR_MIN + Math.max(0, springs[i]);
          }
          drawBar(bars[i] as HTMLElement, h, scale);
        }
      }
      if (!settled || rolling) raf = requestAnimationFrame(tick);
    };
    const wake = () => {
      if (raf) return;
      last = performance.now();
      raf = requestAnimationFrame(tick);
    };
    wakeRef.current = mode === "listening" ? wake : () => {};
    wake();
    return () => {
      wakeRef.current = () => {};
      cancelAnimationFrame(raf);
    };
  }, [active, mode, scale, gentleRelease]);

  return { ref: waveRef, reset, update, scale };
}

export function AudioWaveform({
  waveform,
}: {
  waveform: ReturnType<typeof useAudioWaveform>;
}) {
  const { scale } = waveform;
  const bar = (index: number) => (
    <i
      key={index}
      style={{
        width: 3 * scale,
        height: BAR_MAX * scale,
        flex: "none",
        transform: `scaleY(${BAR_MIN / BAR_MAX})`,
        borderRadius: `${(BAR_MIN * scale) / 2}px / ${(BAR_MAX * scale) / 2}px`,
        background: "var(--color-accent)",
      }}
    />
  );
  return (
    <div
      ref={waveform.ref}
      data-audio-waveform
      aria-hidden="true"
      style={{
        display: "flex",
        alignItems: "center",
        justifyContent: "center",
        gap: 1.8 * scale,
        height: 22 * scale,
        width: 46 * scale,
      }}
    >
      {WAVE_PATTERN.map((_, index) => bar(index))}
    </div>
  );
}
