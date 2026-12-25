/** Wing, edge and spot colours: orange, blue and yellow. */
const WINGS = [
  ["#ff963d", "#532c1b", "#ffdb77"],
  ["#72bef9", "#163c54", "#ceeefa"],
  ["#ffd33f", "#503921", "#ff8140"],
] as const;

/** A butterfly in one of three colours. CSS folds its wings. */
export function Butterfly({ variant = 0 }: { variant?: number }) {
  const [wing, edge, spot] = WINGS[variant % WINGS.length];
  const side = (
    <g className="setup-wing">
      <path
        d="M0 3C-11-10-33-27-48-27Q-54-25-48-8C-45 4-38 10-29 10C-39 16-32 29-21 30C-14 31-6 22 0 10Z"
        fill={edge}
      />
      <path
        d="M-3 4Q-28-22-42-21Q-47-17-36 0Q-31 7-5 8Q-36 6-30 17Q-22 34-5 12Z"
        fill={wing}
      />
      <path
        d="M-6 5Q-28-12-39-12Q-35-1-6 5M-4 11Q-28 11-24 23Q-15 26-4 11"
        fill={spot}
      />
      <path
        d="M-3 7Q-20 3-38-15M-32-8L-41-6M-28-5L-35 4M-4 9L-27 20M-14 14L-18 25M-8 6L-26-15"
        fill="none"
        stroke={edge}
        strokeWidth="1.2"
      />
      <g fill="#fffce8">
        <circle cx="-46" cy="-19" r="1.7" />
        <circle cx="-44" cy="-12" r="1.4" />
        <circle cx="-41" cy="-5" r="1.9" />
        <circle cx="-36" cy="2" r="1.5" />
        <circle cx="-31" cy="7" r="1.2" />
        <circle cx="-27" cy="24" r="1.4" />
        <circle cx="-22" cy="26" r="1.2" />
      </g>
    </g>
  );
  return (
    <svg className="setup-flutter" viewBox="-56 -34 112 70" aria-hidden="true">
      {side}
      <g transform="scale(-1 1)">{side}</g>
      <ellipse cy="8" rx="2.3" ry="16" fill="#30281d" />
      <path
        d="M0 1Q-3-15-10-16M0 1Q3-15 10-16"
        stroke="#30281d"
        strokeWidth="1.6"
        fill="none"
      />
    </svg>
  );
}
