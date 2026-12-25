import { useId, useLayoutEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import type { DictationReadiness } from "@/bindings";
import {
  IronScene,
  LOGO_SEW_MS,
  LogoScene,
  SnipScene,
  ThreadScene,
  type FrameFn,
} from "./sewingScenes";

// While setup runs, the hoop loops these scenes with a playful caption each.
const SCENES = [
  { Scene: ThreadScene, caption: "updateSetup.captions.thread", ms: 3000 },
  { Scene: IronScene, caption: "updateSetup.captions.iron", ms: 2900 },
  { Scene: SnipScene, caption: "updateSetup.captions.snip", ms: 2700 },
] as const;
const CYCLE_MS = SCENES.reduce((total, { ms }) => total + ms, 0);

/** An embroidery hoop for the update setup modal. It loops sewing scenes
 * while `status` is preparing, stitches the TalkMate logo once ready, and
 * shows the unsewn logo if setup failed. */
export function SewingHoop({ status }: { status: DictationReadiness }) {
  const { t } = useTranslation();
  const [reduceMotion] = useState(
    () => window.matchMedia("(prefers-reduced-motion: reduce)").matches,
  );
  const [scene, setScene] = useState(0);
  // Each return to preparing starts again from the first scene.
  const [lastStatus, setLastStatus] = useState(status);
  if (status !== lastStatus) {
    setLastStatus(status);
    setScene(0);
  }
  const frameRef = useRef<FrameFn | null>(null);
  const clipId = useId();
  const sewing = status === "preparing" && !reduceMotion;

  // A layout effect, so a status change swaps scenes and loops in one commit:
  // the old loop can never drive the new scene.
  useLayoutEffect(() => {
    if (reduceMotion || status === "failed") return;
    const start = performance.now();
    let shown = 0;
    let raf = 0;
    const tick = (now: number) => {
      // A frame's timestamp can precede the performance.now() read above.
      const elapsed = Math.max(0, now - start);
      if (status === "ready") {
        frameRef.current?.(elapsed);
        raf = elapsed < LOGO_SEW_MS ? requestAnimationFrame(tick) : 0;
        return;
      }
      let at = elapsed % CYCLE_MS;
      let index = 0;
      while (at >= SCENES[index].ms) {
        at -= SCENES[index].ms;
        index++;
      }
      if (index !== shown) {
        // Hold the old scene's last frame until React mounts the next one.
        frameRef.current = null;
        shown = index;
        setScene(index);
      }
      frameRef.current?.(at);
      raf = requestAnimationFrame(tick);
    };
    raf = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(raf);
  }, [reduceMotion, status]);

  const { Scene, caption } = SCENES[scene];
  return (
    <div className="flex flex-col items-center gap-2 py-2">
      <svg
        viewBox="0 0 120 120"
        className="size-[170px] overflow-visible"
        aria-hidden="true"
      >
        <defs>
          <clipPath id={clipId}>
            <circle cx={60} cy={60} r={49} />
          </clipPath>
        </defs>
        <circle cx={60} cy={60} r={50} className="fill-heat-empty" />
        <g clipPath={`url(#${clipId})`}>
          {sewing ? (
            <Scene frameRef={frameRef} />
          ) : (
            <LogoScene
              // Remount per status, so failing after ready unsews the logo.
              key={status}
              frameRef={
                status === "ready" && !reduceMotion ? frameRef : undefined
              }
              sewn={status === "ready"}
            />
          )}
        </g>
        {/* The hoop's inner and outer rings, and its clamp. */}
        <circle
          cx={60}
          cy={60}
          r={51}
          fill="none"
          strokeWidth={2.5}
          className="stroke-chart-bar-idle"
        />
        <circle
          cx={60}
          cy={60}
          r={54.5}
          fill="none"
          strokeWidth={2.5}
          className="stroke-text-whisper"
        />
        <rect
          x={55}
          y={2}
          width={10}
          height={7}
          rx={2}
          className="fill-text-whisper"
        />
      </svg>
      <p
        key={sewing ? scene : "still"}
        className="h-5 text-[13px] text-text-muted motion-safe:animate-fade-in"
      >
        {sewing ? t(caption) : ""}
      </p>
    </div>
  );
}
