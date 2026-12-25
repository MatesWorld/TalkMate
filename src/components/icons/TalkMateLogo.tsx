/* eslint-disable i18next/no-literal-string -- brand wordmark, not translatable */
// The full brand lockup, ported from the native app's BrandLockup: the
// five-capsule waveform mark in the ink (near-black in light, white in dark), next to:
// "Talk" in Inter semibold, "Mate" in Newsreader italic.

/// The waveform mark on the design's 64-grid: 7 wide, fully rounded.
export const BARS = [
  { x: 4.5, h: 18 },
  { x: 16.5, h: 36 },
  { x: 28.5, h: 58 },
  { x: 40.5, h: 36 },
  { x: 52.5, h: 18 },
];

/// The mark in the ink, or in `fill` (e.g. "currentColor") where the ink
/// would not read, like the always-dark TalkMate Bar.
export const BrandMark = ({ size, fill }: { size: number; fill?: string }) => (
  <svg
    width={size}
    height={size}
    viewBox="0 0 64 64"
    xmlns="http://www.w3.org/2000/svg"
    aria-hidden
  >
    {BARS.map((bar) => (
      <rect
        key={bar.x}
        x={bar.x}
        y={(64 - bar.h) / 2}
        width="7"
        height={bar.h}
        rx="3.5"
        fill={fill}
        className={fill ? undefined : "fill-text-primary"}
      />
    ))}
  </svg>
);

const TalkMateLogo = ({
  size = 22,
  className,
}: {
  size?: number;
  className?: string;
}) => {
  return (
    <span
      className={`inline-flex items-center ${className ?? ""}`}
      style={{ gap: size * 0.42 }}
      role="img"
      aria-label="TalkMate"
    >
      <BrandMark size={size * 1.25} />
      <span
        dir="ltr"
        className="flex items-baseline whitespace-nowrap leading-none"
      >
        <span
          className="font-sans font-semibold text-text-primary"
          style={{ fontSize: size, letterSpacing: size * -0.035 }}
        >
          Talk
        </span>
        <span
          className="font-serif italic text-text-primary"
          style={{ fontSize: size * 1.08, letterSpacing: size * -0.01 }}
        >
          Mate
        </span>
      </span>
    </span>
  );
};

export default TalkMateLogo;
