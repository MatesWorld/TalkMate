import type { SVGProps } from "react";

// The few drawings the Other devices screens need that the app's icon set
// (icons/sf.tsx) does not have. They draw in the text colour.

type Props = { size?: number } & Omit<SVGProps<SVGSVGElement>, "children">;

const line = (size: number, props: Props) => ({
  width: size,
  height: size,
  viewBox: "0 0 20 20",
  fill: "none",
  stroke: "currentColor",
  strokeWidth: 1.6,
  strokeLinecap: "round" as const,
  strokeLinejoin: "round" as const,
  "aria-hidden": true,
  style: { flexShrink: 0 },
  ...props,
});

const solid = (size: number, props: Props) => ({
  width: size,
  height: size,
  viewBox: "0 0 20 20",
  fill: "currentColor",
  "aria-hidden": true,
  style: { flexShrink: 0 },
  ...props,
});

export const PhoneIcon = ({ size = 17, ...props }: Props) => (
  <svg {...line(size, props)}>
    <rect x="5.5" y="2" width="9" height="16" rx="2.2" />
    <path d="M9 15h2" />
  </svg>
);

export const LaptopIcon = ({ size = 17, ...props }: Props) => (
  <svg {...line(size, props)}>
    <rect x="3.5" y="4" width="13" height="9" rx="1.5" />
    <path d="M1.5 16h17" />
  </svg>
);

export const ScanIcon = ({ size = 17, ...props }: Props) => (
  <svg {...line(size, props)}>
    <path d="M3 7V4.5A1.5 1.5 0 0 1 4.5 3H7M13 3h2.5A1.5 1.5 0 0 1 17 4.5V7M17 13v2.5a1.5 1.5 0 0 1-1.5 1.5H13M7 17H4.5A1.5 1.5 0 0 1 3 15.5V13" />
  </svg>
);

export const AppleIcon = ({ size = 14, ...props }: Props) => (
  <svg {...solid(size, props)}>
    <path d="M13.6 10.6c0-2 1.6-2.9 1.7-3-1-1.4-2.4-1.6-2.9-1.6-1.2-.1-2.4.7-3 .7-.6 0-1.6-.7-2.6-.7C5.4 6 4 6.8 3.3 8.1c-1.6 2.7-.4 6.8 1.1 9 .8 1.1 1.6 2.3 2.8 2.3 1.1 0 1.5-.7 2.9-.7 1.3 0 1.7.7 2.9.7 1.2 0 2-1.1 2.7-2.2.9-1.3 1.2-2.5 1.2-2.6 0 0-2.3-.9-2.3-3.6zM11.4 4.6c.6-.8 1-1.8.9-2.9-.9 0-2 .6-2.6 1.4-.6.6-1.1 1.7-.9 2.7 1 .1 2-.5 2.6-1.2z" />
  </svg>
);
