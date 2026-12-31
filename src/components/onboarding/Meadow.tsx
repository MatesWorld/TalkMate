import type { CSSProperties, ReactNode } from "react";
import { Trans, useTranslation } from "react-i18next";
import { Butterfly } from "./Butterfly";
import meadowWelcome from "@/assets/onboarding/meadow-welcome.webp";
import meadowMic from "@/assets/onboarding/meadow-mic.webp";
import vignetteAccess from "@/assets/onboarding/vignette-access.webp";
import vignetteWalk from "@/assets/onboarding/vignette-walk.webp";
import vergeWest from "@/assets/onboarding/verge-west.webp";
import vergeEast from "@/assets/onboarding/verge-east.webp";
import floraYellow from "@/assets/onboarding/flora-yellow.webp";
import floraBlue from "@/assets/onboarding/flora-blue.webp";
import floraRed from "@/assets/onboarding/flora-red.webp";

/** The picture behind a screen. */
export type Scene = "welcome" | "mic" | "access" | "walk" | "practice";

function Picture({ scene, shown }: { scene: Scene; shown: Scene }) {
  const art = (src: string, className: string, data?: object) => (
    <img
      src={src}
      className={className}
      alt=""
      draggable={false}
      decoding="async"
      {...data}
    />
  );
  const bank = (src: string) => (
    <>
      <div className="setup-bank">{art(src, "")}</div>
      {art(floraYellow, "setup-flora")}
      {art(floraYellow, "setup-flora", { "data-small": true })}
    </>
  );
  const visitor = (
    <span className="setup-visitor">
      <Butterfly />
    </span>
  );
  return (
    <div className="setup-scene" data-scene={scene} data-show={scene === shown}>
      {scene === "welcome" && bank(meadowWelcome)}
      {scene === "mic" && bank(meadowMic)}
      {scene === "access" && art(vignetteAccess, "setup-vignette")}
      {scene === "walk" && (
        <>
          {art(vignetteWalk, "setup-vignette")}
          {visitor}
        </>
      )}
      {scene === "practice" && (
        <>
          {art(vergeWest, "setup-verge")}
          {art(vergeEast, "setup-verge", { "data-east": true })}
          {art(floraBlue, "setup-flora", { "data-flower": "blue" })}
          {art(floraRed, "setup-flora", { "data-flower": "red" })}
          {art(floraYellow, "setup-flora", { "data-flower": "yellow" })}
        </>
      )}
    </div>
  );
}

const SCENES: Scene[] = ["welcome", "mic", "access", "walk", "practice"];

/** Every scene stays in place, so one fades into the next. */
export function Scenes({ shown }: { shown: Scene }) {
  return (
    <div className="setup-view" aria-hidden="true">
      {SCENES.map((scene) => (
        <Picture key={scene} scene={scene} shown={shown} />
      ))}
    </div>
  );
}

const SHAPES = {
  next: "M4 12h16m-7-7 7 7-7 7",
  back: "M20 12H4m7-7-7 7 7 7",
  done: "M21.5 12a9.5 9.5 0 1 1-19 0 9.5 9.5 0 0 1 19 0M8 12l3 3 5-6",
  open: "M8 5H4v15h15v-4M13 4h7v7m0-7L9 15",
  down: "m6 9 6 6 6-6",
};

/** The Meadow's line icons. The arrows point the way the language reads. */
export function MeadowIcon({ shape }: { shape: keyof typeof SHAPES }) {
  return (
    <svg
      className={
        shape === "next" || shape === "back" ? "rtl:-scale-x-100" : undefined
      }
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.8"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d={SHAPES[shape]} />
    </svg>
  );
}

/** A translation as plain words, for a label: without its `<0>` marks. */
export const plain = (text: string) => text.replace(/<\/?\d+>/g, "");

/** A screen's headline. `<0>…</0>` in the translation is its serif accent. */
export function Heading({
  i18nKey,
  values,
}: {
  i18nKey: string;
  values?: Record<string, string>;
}) {
  return (
    <h1 className="setup-heading" aria-live="polite">
      <Trans
        i18nKey={i18nKey}
        values={values}
        components={[<em key="accent" />]}
      />
    </h1>
  );
}

/** A screen's words and controls, over its scene. */
export function Copy({
  layout = "split",
  children,
  ...data
}: {
  layout?: "welcome" | "split" | "testing" | "lesson" | "ai";
  children: ReactNode;
  style?: CSSProperties;
  "data-state"?: string;
  "data-round"?: string;
  "data-focused"?: boolean;
  "data-flying"?: boolean;
}) {
  return (
    <main className="setup-copy" data-layout={layout} {...data}>
      <div className="setup-enter">{children}</div>
    </main>
  );
}

/** Back sits under the bar, outside the screen's words. */
export function BackButton({ onClick }: { onClick: () => void }) {
  const { t } = useTranslation();
  const label = t("onboarding.setup.actions.back");
  return (
    <button
      type="button"
      className="setup-back"
      aria-label={label}
      title={label}
      onClick={onClick}
    >
      <MeadowIcon shape="back" />
    </button>
  );
}
