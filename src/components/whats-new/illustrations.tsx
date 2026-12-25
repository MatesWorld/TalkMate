import { useTranslation } from "react-i18next";

// The pictures on the What's New cards: 360 × 196, in cream on the card's
// dark backdrop. Their looping motion is in `motion.css`; with reduced motion
// each shows its last frame.

/** The heights of the waveform's bars. */
const BARS = [14, 26, 44, 30, 62, 84, 52, 96, 70, 40, 58, 28, 46, 20, 12];

/** A new model: a voice's waveform. */
export function Waveform() {
  return (
    <div aria-hidden className="flex h-[110px] items-center gap-2">
      {BARS.map((height, index) => (
        <span
          key={index}
          className="w-[7px] rounded-sm bg-text-on-ink/[0.92]"
          style={{ height }}
        />
      ))}
    </div>
  );
}

/** 1.0.58, Draw: a window sketch. Two marks draw themselves, their letters
 * pop in, and what the user said types in below. */
export function DrawSketch() {
  const { t } = useTranslation();
  return (
    <div aria-hidden className="relative h-[196px] w-[360px]">
      <div className="absolute inset-0 rounded-md border border-text-on-ink/[0.18] bg-text-on-ink/[0.08]" />
      <div className="absolute left-6 top-[26px] h-2.5 w-[140px] rounded-sm bg-text-on-ink/30" />
      <div className="absolute left-6 top-[46px] h-2 w-[196px] rounded-sm bg-text-on-ink/[0.18]" />
      <div className="absolute left-6 top-[62px] h-2 w-[168px] rounded-sm bg-text-on-ink/[0.18]" />
      <div className="absolute left-6 top-[98px] h-[30px] w-24 rounded-md bg-text-on-ink/90" />
      <div className="absolute right-6 top-[26px] h-[102px] w-[104px] rounded-md bg-text-on-ink/[0.12]" />
      <svg
        width="360"
        height="196"
        viewBox="0 0 360 196"
        fill="none"
        strokeWidth="2.5"
        strokeLinecap="round"
        className="absolute inset-0"
      >
        <path
          className="tour-mark"
          pathLength={1}
          stroke="var(--draw-ink-0)"
          d="M18 112c4-16 30-22 60-20s48 10 46 22-30 22-60 20-50-8-46-22z"
        />
        <path
          className="tour-mark tour-later"
          pathLength={1}
          stroke="var(--draw-ink-2)"
          d="M246 20c26-6 78-4 92 8s6 104-6 112-80 8-92-4-18-108 6-116z"
        />
      </svg>
      <MarkLetter className="left-1.5 top-[88px] bg-(--draw-ink-0)" index={0} />
      <MarkLetter
        className="tour-later right-0.5 top-2 bg-(--draw-ink-2)"
        index={1}
      />
      <p className="absolute inset-x-0 bottom-3.5 text-center text-caption">
        <span className="tour-typed">{t("whatsNew.v1_0_58.draw.caption")}</span>
      </p>
    </div>
  );
}

/** A mark's letter, as Draw letters its screenshots: A, B and so on. */
function MarkLetter({
  className,
  index,
}: {
  className: string;
  index: number;
}) {
  return (
    <span
      className={`tour-pop absolute flex size-5 items-center justify-center rounded-full text-small font-semibold text-(--draw-edge) ${className}`}
    >
      {String.fromCharCode(65 + index)}
    </span>
  );
}
