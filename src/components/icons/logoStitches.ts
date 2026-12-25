// The TalkMate mark, embroidered: each bar outlined and filled with satin
// stitches. Shared by the overlay's getting-ready loader and the update
// setup hoop. Coordinates are on the logo's 64-grid (see TalkMateLogo.tsx).
export const BAR_WIDTH = 7;
export const RADIUS = BAR_WIDTH / 2;
export const STITCH_SPACING = 1.8;
const STITCH_INSET = 0.9; // gap between the satin fill and the outline
export const STITCH_SLANT = 0.45;

export interface Stitch {
  x1: number;
  y1: number;
  x2: number;
  y2: number;
}

/** The capsule's half-width at height y, so stitches follow its round ends. */
function halfWidth(top: number, height: number, y: number) {
  const dy = Math.max(top + RADIUS - y, y - (top + height - RADIUS), 0);
  return Math.sqrt(Math.max(0, RADIUS * RADIUS - dy * dy));
}

/** One satin stitch across a bar at height y, slanting down to the right. */
export function stitchAt(x: number, h: number, y: number): Stitch {
  const top = (64 - h) / 2;
  const cx = x + RADIUS;
  const hw = Math.max(0.4, halfWidth(top, h, y) - STITCH_INSET);
  return {
    x1: cx - hw,
    y1: y - STITCH_SLANT,
    x2: cx + hw,
    y2: y + STITCH_SLANT,
  };
}

/** Satin stitches across one bar, bottom to top. Each runs from its left end,
 * where the thread comes up, to its right end, where it goes down. */
export function satinStitches(x: number, h: number): Stitch[] {
  const top = (64 - h) / 2;
  const stitches: Stitch[] = [];
  for (let y = top + h - 1.4; y >= top + 1.4; y -= STITCH_SPACING) {
    stitches.push(stitchAt(x, h, y));
  }
  return stitches;
}
