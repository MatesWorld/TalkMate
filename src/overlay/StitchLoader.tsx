import { useEffect, useRef, useState } from "react";
import { BARS } from "@/components/icons/TalkMateLogo";
import {
  BAR_WIDTH,
  RADIUS,
  STITCH_SLANT,
  STITCH_SPACING,
  satinStitches,
  stitchAt,
} from "@/components/icons/logoStitches";

// The getting-ready loader: the TalkMate mark, embroidered. Every bar's
// outline is already sewn and the first four bars are filled; a needle fills
// the last bar one satin stitch a second, the way it's sewn by hand: it
// pierces the bar's right edge, surfaces on the left, and pulls the thread
// taut. If models are still loading at the last stitch, it waits there. Once
// `finished`, it sews the rest quickly and dives into the fabric (overlay.rs
// closes the modal shortly after).
const NEEDLE_LENGTH = 18;
const EYE = NEEDLE_LENGTH - 2; // the eye's distance from the tip
const AIM = 1.2; // how far short of the fabric the tip pauses
const CLEAR = NEEDLE_LENGTH - EYE + 0.5; // pull until the needle's end clears
const SWING_BOW = 3; // how far the needle bows out as it swings back
const STITCH_MS = 1000;
// Within one stitch: swing back to the right edge, pause, then push through.
const SWING_END = 0.4;
const PUSH_START = 0.5;
const WAIT_AT = 0.45; // where in the last stitch the needle waits
const HOVER = 0.8;
const HOVER_MS = 1800;
const FAST_STITCH_MS = 150;
const FINISH_MAX_MS = 600;

interface Point {
  x: number;
  y: number;
}

/** The needle's tip position and its tip-to-eye direction, in radians. */
interface Pose extends Point {
  angle: number;
}

const SEWN_BARS = BARS.slice(0, -1).map((bar) => satinStitches(bar.x, bar.h));
const LAST_BAR = BARS[BARS.length - 1];
const LAST_STITCHES = satinStitches(LAST_BAR.x, LAST_BAR.h);

// Each stitch's pass under the fabric: in at its right end, out at the next
// stitch's left end. The last needs only a direction, as it never surfaces.
const SCOOPS = LAST_STITCHES.map((s, i) => {
  const next =
    LAST_STITCHES[i + 1] ??
    stitchAt(LAST_BAR.x, LAST_BAR.h, s.y1 + STITCH_SLANT - STITCH_SPACING);
  const entry = { x: s.x2, y: s.y2 };
  const exit = { x: next.x1, y: next.y1 };
  const length = Math.hypot(exit.x - entry.x, exit.y - entry.y);
  const dir = {
    x: (exit.x - entry.x) / length,
    y: (exit.y - entry.y) / length,
  };
  return {
    entry,
    exit,
    dir,
    width: i < LAST_STITCHES.length - 1 ? length : Infinity,
    angle: Math.atan2(-dir.y, -dir.x),
  };
});

const easeInOut = (t: number) =>
  t < 0.5 ? 4 * t ** 3 : 1 - (-2 * t + 2) ** 3 / 2;

/** The needle aimed at stitch i's right end, drawn back by `hover`. */
function poised(i: number, hover = 0): Pose {
  const { entry, dir, angle } = SCOOPS[i];
  const along = -AIM - hover;
  return { x: entry.x + dir.x * along, y: entry.y + dir.y * along, angle };
}

/** The needle just pulled through the hole stitch i starts from. */
function pulledThrough(i: number): Pose {
  const { dir, angle } = SCOOPS[Math.max(0, i - 1)];
  const hole = LAST_STITCHES[i];
  return {
    x: hole.x1 + dir.x * (EYE + CLEAR),
    y: hole.y1 + dir.y * (EYE + CLEAR),
    angle,
  };
}

interface Frame {
  pose: Pose;
  /** Spans of the needle above the fabric, measured back from the tip. */
  segments: [number, number][];
  eyeVisible: boolean;
  /** Where the thread comes out of the fabric to the eye, if it shows. */
  thread: Point | null;
  laid: number;
}

/** Everything `progress` stitches in, or null once the bar is sewn. `hover`
 * draws back the needle waiting at an entry. */
function frameAt(progress: number, hover: number): Frame | null {
  if (progress >= LAST_STITCHES.length) return null;
  const i = Math.floor(progress);
  const phase = progress - i;
  const hole = { x: LAST_STITCHES[i].x1, y: LAST_STITCHES[i].y1 };
  const whole: [number, number][] = [[0, NEEDLE_LENGTH]];

  if (phase < SWING_END) {
    const t = easeInOut(phase / SWING_END);
    const from = pulledThrough(i);
    const to = poised(i);
    const dx = to.x - from.x;
    const dy = to.y - from.y;
    // Bow the swing upward, so it reads as a lift rather than a slide.
    const bow =
      ((SWING_BOW * Math.sin(Math.PI * t)) / (Math.hypot(dx, dy) || 1)) *
      (dx < 0 ? -1 : 1);
    const pose = {
      x: from.x + dx * t + dy * bow,
      y: from.y + dy * t - dx * bow,
      angle: from.angle + (to.angle - from.angle) * t,
    };
    return { pose, segments: whole, eyeVisible: true, thread: hole, laid: i };
  }
  if (phase < PUSH_START) {
    const pose = poised(i, hover);
    return { pose, segments: whole, eyeVisible: true, thread: hole, laid: i };
  }

  // Push the tip under the bar and out its left edge until the eye clears;
  // on the last stitch, until the whole needle is under.
  const { entry, exit, dir, width, angle } = SCOOPS[i];
  const t = easeInOut((phase - PUSH_START) / (1 - PUSH_START));
  const end = Number.isFinite(width)
    ? width + EYE + CLEAR
    : NEEDLE_LENGTH + 0.3;
  const back = AIM + hover;
  const tip = -back + (end + back) * t; // the tip's distance past the entry
  const segments: [number, number][] = [];
  if (tip > width) segments.push([0, Math.min(NEEDLE_LENGTH, tip - width)]);
  if (tip < NEEDLE_LENGTH) segments.push([Math.max(0, tip), NEEDLE_LENGTH]);
  const eye = tip - EYE;
  const eyeUnder = eye > 0 && eye < width;
  return {
    pose: { x: entry.x + dir.x * tip, y: entry.y + dir.y * tip, angle },
    segments,
    eyeVisible: !eyeUnder,
    thread: eye < 0 ? hole : eyeUnder ? null : exit,
    // The stitch is laid once the eye pulls its thread into the entry.
    laid: eye < 0 ? i : i + 1,
  };
}

export function StitchLoader({ finished }: { finished: boolean }) {
  const [reduceMotion] = useState(
    () => window.matchMedia("(prefers-reduced-motion: reduce)").matches,
  );
  const stitchesRef = useRef<SVGGElement>(null);
  const needleRef = useRef<SVGGElement>(null);
  const bodyRef = useRef<SVGPathElement>(null);
  const eyeRef = useRef<SVGEllipseElement>(null);
  const threadRef = useRef<SVGLineElement>(null);
  // Where loading got to, so finishing picks up from there without a jump.
  const sewnRef = useRef({ progress: 0, hover: 0 });

  // Each change of `finished` restarts the loop: loading sews from scratch,
  // finishing sews on quickly from the stitches already sewn.
  useEffect(() => {
    if (reduceMotion) return;
    const n = LAST_STITCHES.length;
    const waitAt = n - 1 + WAIT_AT;
    const start = performance.now();
    if (!finished) sewnRef.current = { progress: 0, hover: 0 };
    const sewn = sewnRef.current.progress;
    const finishMs = Math.min(FINISH_MAX_MS, (n - sewn) * FAST_STITCH_MS);

    const draw = (frame: Frame | null) => {
      const laid = frame?.laid ?? n;
      const lines = stitchesRef.current?.children ?? [];
      for (let i = 0; i < lines.length; i++) {
        (lines[i] as SVGLineElement).style.opacity = i < laid ? "1" : "0";
      }
      const needle = needleRef.current;
      const thread = threadRef.current;
      if (!needle || !thread) return;
      needle.style.opacity = frame ? "1" : "0";
      thread.style.opacity = frame?.thread ? "1" : "0";
      if (!frame) return;

      const { pose } = frame;
      needle.setAttribute(
        "transform",
        `translate(${pose.x} ${pose.y}) rotate(${(pose.angle * 180) / Math.PI})`,
      );
      bodyRef.current?.setAttribute(
        "d",
        frame.segments.map(([from, to]) => `M${from} 0H${to}`).join(""),
      );
      if (eyeRef.current)
        eyeRef.current.style.opacity = frame.eyeVisible ? "1" : "0";
      if (frame.thread) {
        thread.setAttribute("x1", String(frame.thread.x));
        thread.setAttribute("y1", String(frame.thread.y));
        thread.setAttribute("x2", String(pose.x + Math.cos(pose.angle) * EYE));
        thread.setAttribute("y2", String(pose.y + Math.sin(pose.angle) * EYE));
      }
    };

    let raf = 0;
    const tick = (now: number) => {
      // A frame's timestamp can precede the performance.now() read above.
      const elapsed = Math.max(0, now - start);
      let progress: number;
      let hover = sewnRef.current.hover;
      if (!finished) {
        progress = Math.min(waitAt, elapsed / STITCH_MS);
        hover = 0;
        // Waiting on the last stitch: hover, so it doesn't look stuck.
        if (progress === waitAt) {
          const waited = elapsed - waitAt * STITCH_MS;
          hover =
            (HOVER * (1 - Math.cos((2 * Math.PI * waited) / HOVER_MS))) / 2;
        }
        sewnRef.current = { progress, hover };
      } else {
        progress = sewn + (n - sewn) * Math.min(1, elapsed / finishMs);
      }
      draw(frameAt(progress, hover));
      raf = progress < n ? requestAnimationFrame(tick) : 0;
    };
    raf = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(raf);
  }, [reduceMotion, finished]);

  return (
    <svg className="stitch-loader" viewBox="0 0 64 64" aria-hidden="true">
      {BARS.map((bar) => (
        <rect
          key={bar.x}
          className="stitch-outline"
          x={bar.x}
          y={(64 - bar.h) / 2}
          width={BAR_WIDTH}
          height={bar.h}
          rx={RADIUS}
        />
      ))}
      {SEWN_BARS.flat().map((s) => (
        <line key={`${s.x1},${s.y1}`} className="stitch" {...s} />
      ))}
      <g ref={stitchesRef}>
        {LAST_STITCHES.map((s) => (
          <line
            key={s.y1}
            className="stitch"
            {...s}
            // Reduced motion skips the sewing: the bar fills once ready.
            style={{ opacity: reduceMotion && finished ? 1 : 0 }}
          />
        ))}
      </g>
      {!reduceMotion && (
        <>
          {/* Hidden until the first frame places them. */}
          <line
            ref={threadRef}
            className="stitch-thread"
            style={{ opacity: 0 }}
          />
          <g ref={needleRef} className="stitch-needle" style={{ opacity: 0 }}>
            <path ref={bodyRef} />
            <ellipse ref={eyeRef} cx={EYE} cy={0} rx={0.9} ry={0.45} />
          </g>
        </>
      )}
    </svg>
  );
}
