import { memo, useLayoutEffect, useRef, type MutableRefObject } from "react";
import { BARS } from "@/components/icons/TalkMateLogo";
import {
  BAR_WIDTH,
  RADIUS,
  satinStitches,
} from "@/components/icons/logoStitches";

// The update setup hoop's scenes, drawn on a 120-unit fabric. They're just
// for fun: none of them maps to real setup work. Each scene registers a
// frame function that SewingHoop's animation loop calls with the time into
// the scene, and writes straight to the DOM through refs.

/** Draws a scene `t` milliseconds in. */
export type FrameFn = (t: number) => void;

interface SceneProps {
  frameRef: MutableRefObject<FrameFn | null>;
}

interface Point {
  x: number;
  y: number;
}

const easeInOut = (t: number) =>
  t < 0.5 ? 4 * t ** 3 : 1 - (-2 * t + 2) ** 3 / 2;
const clamp01 = (t: number) => Math.max(0, Math.min(1, t));

/** Eases between [time, point] keyframes. */
function along(keyframes: [number, Point][], t: number): Point {
  let [t0, p0] = keyframes[0];
  for (const [t1, p1] of keyframes) {
    if (t <= t1) {
      const k = t1 > t0 ? easeInOut((t - t0) / (t1 - t0)) : 1;
      return { x: p0.x + (p1.x - p0.x) * k, y: p0.y + (p1.y - p0.y) * k };
    }
    [t0, p0] = [t1, p1];
  }
  return p0;
}

/** Registers `draw` as the scene's frame function and draws its first frame. */
function useFrame(frameRef: SceneProps["frameRef"] | undefined, draw: FrameFn) {
  useLayoutEffect(() => {
    if (!frameRef) return;
    frameRef.current = draw;
    draw(0);
    return () => {
      if (frameRef.current === draw) frameRef.current = null;
    };
  }, [frameRef, draw]);
}

const SPARKLE = "M0 -4Q.6 -.6 4 0Q.6 .6 0 4Q-.6 .6 -4 0Q-.6 -.6 0 -4Z";

/** A sparkle at (x, y) that grows and shrinks as `k` runs from 0 to 1. */
function twinkle(el: SVGPathElement | null, x: number, y: number, k: number) {
  const scale = Math.sin(Math.PI * clamp01(k));
  el?.setAttribute("transform", `translate(${x} ${y}) scale(${scale})`);
}

// The thread misses the needle's eye once, backs off, then goes through.
const THREAD_TIP: [number, Point][] = [
  [0, { x: 46, y: 62 }],
  [800, { x: 77.2, y: 25.4 }],
  [1100, { x: 66, y: 31 }],
  [1700, { x: 71.1, y: 28.2 }],
  [2000, { x: 76.7, y: 30.4 }],
  [2500, { x: 89.7, y: 35.5 }],
];

export const ThreadScene = memo(function ThreadScene({ frameRef }: SceneProps) {
  const threadRef = useRef<SVGPathElement>(null);
  const sparkleRef = useRef<SVGPathElement>(null);
  const draw = useRef<FrameFn>((t) => {
    const tip = along(THREAD_TIP, t);
    threadRef.current?.setAttribute(
      "d",
      `M40 70Q${(40 + tip.x) / 2 - 4} ${(70 + tip.y) / 2 + 10} ${tip.x} ${tip.y}`,
    );
    twinkle(sparkleRef.current, 94, 22, (t - 2450) / 500);
  }).current;
  useFrame(frameRef, draw);

  return (
    <g>
      <rect
        x={22}
        y={68}
        width={20}
        height={3}
        rx={1}
        className="fill-text-muted"
      />
      <rect
        x={24}
        y={70}
        width={16}
        height={14}
        rx={2}
        className="fill-text-primary"
      />
      <rect
        x={22}
        y={83}
        width={20}
        height={3}
        rx={1}
        className="fill-text-muted"
      />
      <line
        x1={50}
        y1={98}
        x2={80}
        y2={22}
        strokeWidth={2.4}
        strokeLinecap="round"
        className="stroke-text-muted"
      />
      {/* The eye is a hole, so it takes the dialog's colour. */}
      <ellipse
        cx={76.7}
        cy={30.4}
        rx={0.8}
        ry={3}
        transform="rotate(21.5 76.7 30.4)"
        className="fill-surface-raised"
      />
      <path
        ref={threadRef}
        fill="none"
        strokeWidth={1.1}
        strokeLinecap="round"
        className="stroke-text-primary"
      />
      <path ref={sparkleRef} d={SPARKLE} className="fill-text-primary" />
    </g>
  );
});

const IRON_PASS_MS = 2300;
const FABRIC_Y = 76;

export const IronScene = memo(function IronScene({ frameRef }: SceneProps) {
  const fabricRef = useRef<SVGPathElement>(null);
  const ironRef = useRef<SVGGElement>(null);
  const steamRef = useRef<SVGGElement>(null);
  const sparkleRef = useRef<SVGPathElement>(null);
  const draw = useRef<FrameFn>((t) => {
    const ironX = -6 + easeInOut(clamp01(t / IRON_PASS_MS)) * 128;
    // Creases ahead of the iron's nose, flat fabric behind it.
    let d = "";
    for (let i = 0; i <= 48; i++) {
      const x = 16 + (88 * i) / 48;
      const crease = clamp01((x - (ironX + 13)) / 6);
      const y =
        FABRIC_Y -
        crease *
          3 *
          Math.abs(Math.sin(i * 0.9)) *
          (0.6 + 0.4 * Math.sin(i * 1.7));
      d += `${i ? "L" : "M"}${x.toFixed(2)} ${y.toFixed(2)}`;
    }
    fabricRef.current?.setAttribute("d", d);
    ironRef.current?.setAttribute(
      "transform",
      `translate(${ironX} ${FABRIC_Y})`,
    );
    const puffs = steamRef.current?.children ?? [];
    for (let i = 0; i < puffs.length; i++) {
      const rise = (t / 650 + i / puffs.length) % 1;
      const puff = puffs[i];
      puff.setAttribute("cx", String(ironX + 7 + Math.sin(rise * 6 + i) * 2));
      puff.setAttribute("cy", String(FABRIC_Y - 12 - rise * 18));
      puff.setAttribute("r", String(1.2 + rise * 2.4));
      puff.setAttribute(
        "opacity",
        String(t < IRON_PASS_MS ? (1 - rise) * 0.45 : 0),
      );
    }
    twinkle(sparkleRef.current, 60, 58, (t - 2350) / 500);
  }).current;
  useFrame(frameRef, draw);

  return (
    <g>
      <path
        ref={fabricRef}
        fill="none"
        strokeWidth={1.6}
        strokeLinecap="round"
        strokeLinejoin="round"
        className="stroke-text-primary"
      />
      <g ref={steamRef} className="fill-text-secondary">
        <circle />
        <circle />
        <circle />
      </g>
      <g ref={ironRef} className="fill-text-muted stroke-text-muted">
        <path d="M-15 0H16C11 -7 3 -12 -8 -12Q-15 -12 -15 -6Z" stroke="none" />
        <path
          d="M-9 -12V-18Q-9 -21 -6 -21H5Q8 -21 6 -17L3 -12"
          fill="none"
          strokeWidth={2.2}
          strokeLinejoin="round"
        />
      </g>
      <path ref={sparkleRef} d={SPARKLE} className="fill-text-primary" />
    </g>
  );
});

const THREAD_Y = 58;
const CUT_X = 54;
const SNIP_AT = 1150;
// The scissors come in open, snip at SNIP_AT, then leave.
const SCISSORS: [number, Point][] = [
  [0, { x: 30, y: 4 }],
  [700, { x: CUT_X, y: 41 }],
  [1300, { x: CUT_X, y: 41 }],
  [1900, { x: 84, y: 6 }],
];

export const SnipScene = memo(function SnipScene({ frameRef }: SceneProps) {
  const leftRef = useRef<SVGLineElement>(null);
  const spoolRef = useRef<SVGGElement>(null);
  const scissorsRef = useRef<SVGGElement>(null);
  const bladeARef = useRef<SVGGElement>(null);
  const bladeBRef = useRef<SVGGElement>(null);
  const draw = useRef<FrameFn>((t) => {
    const at = along(SCISSORS, t);
    const open =
      t < 1000
        ? 26
        : t < SNIP_AT
          ? 26 - 24 * clamp01((t - 1000) / (SNIP_AT - 1000))
          : 2 + 24 * clamp01((t - 1300) / 300);
    scissorsRef.current?.setAttribute(
      "transform",
      `translate(${at.x} ${at.y}) rotate(90)`,
    );
    scissorsRef.current?.setAttribute(
      "opacity",
      String(1 - clamp01((t - 1500) / 400)),
    );
    bladeARef.current?.setAttribute("transform", `rotate(${open})`);
    bladeBRef.current?.setAttribute("transform", `rotate(${-open})`);
    // Once cut, the spool falls away and the loose end slips out.
    const since = Math.max(0, t - SNIP_AT);
    spoolRef.current?.setAttribute(
      "transform",
      `translate(${since * 0.006} ${0.00004 * since * since}) rotate(${since * 0.01} 87 ${THREAD_Y})`,
    );
    spoolRef.current?.setAttribute("opacity", String(1 - clamp01(since / 900)));
    leftRef.current?.setAttribute(
      "x2",
      String(CUT_X - 42 * easeInOut(clamp01(since / 600))),
    );
    leftRef.current?.setAttribute("opacity", String(1 - clamp01(since / 600)));
  }).current;
  useFrame(frameRef, draw);

  return (
    <g>
      <line
        ref={leftRef}
        x1={12}
        y1={THREAD_Y}
        x2={CUT_X}
        y2={THREAD_Y}
        strokeWidth={1.4}
        strokeLinecap="round"
        className="stroke-text-whisper"
      />
      <g ref={spoolRef}>
        <line
          x1={CUT_X}
          y1={THREAD_Y}
          x2={80}
          y2={THREAD_Y}
          strokeWidth={1.4}
          strokeLinecap="round"
          className="stroke-text-whisper"
        />
        <rect
          x={80}
          y={THREAD_Y - 10}
          width={14}
          height={20}
          rx={2}
          className="fill-text-whisper"
        />
        <rect
          x={78}
          y={THREAD_Y - 12}
          width={18}
          height={3}
          rx={1}
          className="fill-text-muted"
        />
        <rect
          x={78}
          y={THREAD_Y + 9}
          width={18}
          height={3}
          rx={1}
          className="fill-text-muted"
        />
      </g>
      <g
        ref={scissorsRef}
        className="fill-text-secondary stroke-text-secondary"
      >
        {[bladeARef, bladeBRef].map((ref, i) => (
          <g key={i} ref={ref}>
            <path d="M0 -1.6L22 0L0 1.6Z" stroke="none" />
            <line x1={0} y1={0} x2={-5} y2={0} strokeWidth={1.6} />
            <circle cx={-9.5} cy={0} r={4.2} fill="none" strokeWidth={1.5} />
          </g>
        ))}
        <circle r={1} stroke="none" className="fill-surface-raised" />
      </g>
    </g>
  );
});

// The finished logo stitches in bar by bar, left to right.
const LOGO_STITCHES = BARS.flatMap((bar, b) => {
  const stitches = satinStitches(bar.x, bar.h);
  return stitches.map((stitch, i) => ({
    stitch,
    at: b * 150 + (i / stitches.length) * 300,
  }));
});
export const LOGO_SEW_MS = Math.max(...LOGO_STITCHES.map(({ at }) => at));

/** The TalkMate mark in the hoop. Animated, it stitches in; otherwise it's
 * shown `sewn` or as outlines only. */
export const LogoScene = memo(function LogoScene({
  frameRef,
  sewn,
}: {
  frameRef?: SceneProps["frameRef"];
  sewn: boolean;
}) {
  const stitchesRef = useRef<SVGGElement>(null);
  const draw = useRef<FrameFn>((t) => {
    const lines = stitchesRef.current?.children ?? [];
    for (let i = 0; i < lines.length; i++) {
      lines[i].setAttribute("opacity", t >= LOGO_STITCHES[i].at ? "1" : "0");
    }
  }).current;
  useFrame(frameRef, draw);

  return (
    <g transform="translate(31.2 31.2) scale(0.9)">
      {BARS.map((bar) => (
        <rect
          key={bar.x}
          x={bar.x}
          y={(64 - bar.h) / 2}
          width={BAR_WIDTH}
          height={bar.h}
          rx={RADIUS}
          fill="none"
          strokeWidth={0.7}
          strokeDasharray="1.8 1.4"
          strokeOpacity={0.7}
          className="stroke-text-primary"
        />
      ))}
      <g ref={stitchesRef}>
        {LOGO_STITCHES.map(({ stitch }) => (
          <line
            key={`${stitch.x1},${stitch.y1}`}
            {...stitch}
            strokeWidth={1.1}
            strokeLinecap="round"
            opacity={sewn && !frameRef ? 1 : 0}
            className="stroke-text-primary"
          />
        ))}
      </g>
    </g>
  );
});
