import { useCallback, useEffect, useRef, useState } from "react";

// The orb indicator draws the Voice Ring: three thin strands in citron,
// mint and teal share one wobbly loop on a transparent background. Each
// strand is bright on one side of the ring and fades on the other, and the
// three sit 120° apart, so the colours sweep round as the ring turns. Live mic
// level bends the loop out of round, pulls the strands apart, and speeds the
// sweep and the wobble. While working (no live audio) the ring settles round
// and the three bright sides gather into one light that runs round it, citron
// leading and teal trailing (each strand's `gather` angle).
const STRANDS = [
  { rgb: "217, 232, 90", angle: 0, gather: 0.35, phase: 0, drift: 1 }, // citron
  {
    rgb: "127, 227, 180",
    angle: (2 * Math.PI) / 3,
    gather: 0,
    phase: 3.6,
    drift: 1.15,
  }, // mint
  {
    rgb: "42, 167, 161",
    angle: (4 * Math.PI) / 3,
    gather: 2 * Math.PI - 0.35,
    phase: 7,
    drift: 1.3,
  }, // teal
] as const;
// The overlay's canvas. The ring rests ~64px across (like the 68px orb it
// replaced); the rest is room for its loudest swings. Line widths and glow
// are drawn for this size and scale with smaller canvases.
const RING_CANVAS = 108;
const RING_RADIUS = 0.27; // resting radius, as a share of the canvas
const REST_SWAY = 0.05; // how far out of round the ring sits when quiet
const VOICE_SWAY = 0.4; // extra bend at full voice, as a share of the radius
const VOICE_SWELL = 0.06; // how much the ring grows at full voice
const LOOP_POINTS = 120;
const SPRING_K = 170; // spring constant
const SPRING_DAMP = 13; // under-damped → the ring overshoots and settles
const MAX_LEVEL = 1.15;
// Skip frames closer than this: 120–240 Hz displays draw at ~60–80 FPS while
// 60–100 Hz displays draw every frame. A faster repaint gains nothing on a
// small ring, and each one recomposites the topmost overlay window.
const MIN_FRAME_MS = 9;

/** The ring's shape this frame: `sway` and `swell` are shares of the
    radius; `spin` turns the colours and `wobble` churns the shape. `gather`
    runs from 0 (colours spread round the ring) to 1 (one running light). */
interface RingPose {
  sway: number;
  swell: number;
  spin: number;
  wobble: number;
  gather: number;
}

const mix = (from: number, to: number, amount: number) =>
  from + (to - from) * amount;

/** Traces one strand's closed loop: a circle bent by three slow waves. */
function traceLoop(
  ctx: CanvasRenderingContext2D,
  center: number,
  radius: number,
  bend: number,
  wobble: number,
  phase: number,
) {
  ctx.beginPath();
  for (let i = 0; i <= LOOP_POINTS; i++) {
    const a = (i / LOOP_POINTS) * Math.PI * 2;
    const wave =
      0.55 * Math.sin(2 * a + wobble * 0.9 + phase) +
      0.35 * Math.sin(3 * a - wobble * 1.3 + phase * 1.6) +
      0.06 * Math.sin(5 * a + wobble * 1.9 + phase * 0.7);
    const r = radius + bend * wave;
    const x = center + Math.cos(a) * r;
    const y = center + Math.sin(a) * r;
    if (i === 0) ctx.moveTo(x, y);
    else ctx.lineTo(x, y);
  }
  ctx.closePath();
}

/** Paints one frame of the ring. */
function drawRing(canvas: HTMLCanvasElement, size: number, pose: RingPose) {
  // Re-read DPR every frame: the overlay can move between monitors.
  const dpr = window.devicePixelRatio || 1;
  const pixels = Math.round(size * dpr);
  // Check both sides: a fresh canvas is 300×150, so a 300px ring (150px at
  // 2x) would otherwise keep a 150px height and draw stretched and clipped.
  if (canvas.width !== pixels || canvas.height !== pixels) {
    canvas.width = pixels;
    canvas.height = pixels;
  }
  const ctx = canvas.getContext("2d");
  if (!ctx) return;
  // Scale by the rounded bitmap so fractional DPRs (125%, 175%) fill it exactly.
  const scale = pixels / size;
  ctx.setTransform(scale, 0, 0, scale, 0, 0);
  ctx.globalCompositeOperation = "source-over";
  ctx.clearRect(0, 0, size, size);
  // Overlapping strands add up toward white, like light.
  ctx.globalCompositeOperation = "lighter";
  ctx.lineJoin = "round";

  const k = size / RING_CANVAS;
  const center = size / 2;
  const radius = size * RING_RADIUS * (1 + pose.swell);
  const bend = radius * pose.sway;
  for (const strand of STRANDS) {
    traceLoop(
      ctx,
      center,
      radius,
      bend,
      pose.wobble * strand.drift,
      strand.phase,
    );
    const angle = pose.spin + mix(strand.angle, strand.gather, pose.gather);
    const dx = Math.cos(angle) * radius * 1.1;
    const dy = Math.sin(angle) * radius * 1.1;
    const sweep = ctx.createLinearGradient(
      center - dx,
      center - dy,
      center + dx,
      center + dy,
    );
    // Gathered, the far side fades nearly out, so the light reads as moving.
    sweep.addColorStop(0, `rgba(${strand.rgb}, 1)`);
    sweep.addColorStop(
      0.55,
      `rgba(${strand.rgb}, ${mix(0.45, 0.12, pose.gather)})`,
    );
    sweep.addColorStop(
      1,
      `rgba(${strand.rgb}, ${mix(0.06, 0.03, pose.gather)})`,
    );
    ctx.strokeStyle = sweep;
    // Soft glow, then a crisp line on top. shadowBlur ignores the transform,
    // so it is scaled to device pixels by hand.
    ctx.globalAlpha = 0.4;
    ctx.lineWidth = 5 * k;
    ctx.shadowColor = `rgba(${strand.rgb}, 0.9)`;
    ctx.shadowBlur = 10 * k * scale;
    ctx.stroke();
    ctx.shadowBlur = 0;
    ctx.globalAlpha = 1;
    ctx.lineWidth = Math.max(1.4, 2.2 * k);
    ctx.stroke();
  }
}

/**
 * Drives the Dictation Capsule's Voice Ring on a `size` CSS px canvas from
 * `mic-level` updates. While `active` the ring animates continuously; with
 * reduced motion it stays still and only repaints when the level changes.
 * Inactive rings paint one resting frame.
 */
export function useDictationOrb(
  active: boolean,
  working = false,
  size = RING_CANVAS,
) {
  // Held in state, so a canvas mounted afresh (the overlay remounts the
  // capsule each time it parks) gets painted too.
  const [canvas, setCanvas] = useState<HTMLCanvasElement | null>(null);
  const levelRef = useRef(0);
  const springRef = useRef({ level: 0, velocity: 0 });
  const poseRef = useRef<RingPose>({
    sway: 0,
    swell: 0,
    spin: 0,
    wobble: 0,
    gather: 0,
  });
  const wakeRef = useRef(() => {});
  const reset = useCallback(() => {
    levelRef.current = 0;
    // Mutate in place: the running frame loop holds this object.
    springRef.current.level = 0;
    springRef.current.velocity = 0;
    poseRef.current.gather = 0;
    wakeRef.current();
  }, []);
  // Same level response as the waveform bars: mean of the bins, boosted and
  // lightly smoothed between ~30 FPS backend updates.
  const update = useCallback((levels: number[]) => {
    const mean = levels.length
      ? levels.reduce(
          (sum, value) =>
            sum +
            (Number.isFinite(value) ? Math.max(0, Math.min(1, value)) : 0),
          0,
        ) / levels.length
      : 0;
    levelRef.current = levelRef.current * 0.6 + Math.min(1, mean * 4) * 0.4;
    wakeRef.current();
  }, []);

  useEffect(() => {
    if (!canvas) return;
    const reduceMotion = window.matchMedia(
      "(prefers-reduced-motion: reduce)",
    ).matches;
    const spring = springRef.current;
    const pose = poseRef.current;
    // Inactive rings rest: drop any level left over from earlier speech.
    if (!active) {
      levelRef.current = 0;
      spring.level = 0;
      spring.velocity = 0;
      pose.gather = working ? 1 : 0;
    }
    let raf = 0;
    let last = performance.now();
    let lastDraw = -Infinity;
    const frame = (now: number) => {
      raf = 0;
      if (now - lastDraw < MIN_FRAME_MS) {
        raf = requestAnimationFrame(frame);
        return;
      }
      lastDraw = now;
      const dt = Math.min(0.05, (now - last) / 1000);
      last = now;
      const time = now / 1000;
      // Square-root response lifts typical mid-scale speech toward the peak.
      const live = levelRef.current;
      const voice = live > 0.03 ? Math.sqrt(live) : 0;
      // Working settles the ring: the spring eases any speech level away.
      if (reduceMotion) {
        spring.level = working ? 0 : voice;
      } else {
        const goal = working
          ? 0
          : Math.max(voice, 0.05 + 0.03 * Math.sin(time * 2)); // idle breath
        spring.velocity +=
          (SPRING_K * (goal - spring.level) - SPRING_DAMP * spring.velocity) *
          dt;
        spring.level = Math.max(
          0,
          Math.min(MAX_LEVEL, spring.level + spring.velocity * dt),
        );
      }
      const level = spring.level;
      const pulse = working && !reduceMotion ? 0.02 * Math.sin(time * 3) : 0;
      pose.sway = REST_SWAY + VOICE_SWAY * level + pulse;
      pose.swell = VOICE_SWELL * level + pulse;
      if (reduceMotion) {
        pose.gather = working ? 1 : 0;
      } else {
        // The colours gather (or spread again) over about a third of a second.
        pose.gather = mix(pose.gather, working ? 1 : 0, Math.min(1, dt * 9));
        pose.spin += (working ? 4.2 : 0.5 + 1.8 * level) * dt;
        pose.wobble += (working ? 1.6 : 0.8 + 4 * level) * dt;
      }
      drawRing(canvas, size, pose);
      if (active && !reduceMotion) raf = requestAnimationFrame(frame);
    };
    const wake = () => {
      if (raf) return;
      raf = requestAnimationFrame(frame);
    };
    // Working rings ignore late mic events; inactive ones never wake.
    wakeRef.current = active && !working ? wake : () => {};
    // Paint now rather than on the next frame: a parked overlay must hold a
    // drawn ring before the hotkey makes it visible.
    frame(performance.now());
    return () => {
      wakeRef.current = () => {};
      cancelAnimationFrame(raf);
    };
  }, [canvas, active, working, size]);

  return { ref: setCanvas, reset, update, size };
}

export function DictationOrb({
  orb,
}: {
  orb: ReturnType<typeof useDictationOrb>;
}) {
  return (
    <canvas
      ref={orb.ref}
      data-dictation-orb
      aria-hidden="true"
      style={{
        display: "block",
        width: orb.size,
        height: orb.size,
      }}
    />
  );
}
