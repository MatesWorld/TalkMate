// The design's tokens for drawing: `Palette`, `Corner` and the shadows of `Theme.swift`.
// The values are in `values.ts`; here they become colours that follow light and dark natively.
import type { ColorValue, ViewStyle } from 'react-native';

import { dynamic } from './dynamic';
import { colors, corner, fonts, readableWidth, shadows } from './values';
import type { ColorName } from './values';

export { corner, readableWidth };

export const palette = Object.fromEntries(
  Object.entries(colors).map(([name, [light, dark]]) => [name, dynamic(light, dark)]),
) as Record<ColorName, ColorValue>;

/** Splits `#rrggbb` or `rgba(r,g,b,a)` into its parts. */
function parts(color: string): [number, number, number, number] {
  if (color.startsWith('#')) {
    const value = parseInt(color.slice(1), 16);
    return [(value >> 16) & 255, (value >> 8) & 255, value & 255, 1];
  }
  const [r = 0, g = 0, b = 0, a = 1] = color
    .slice(color.indexOf('(') + 1, -1)
    .split(',')
    .map(Number);
  return [r, g, b, a];
}

const washes = new Map<string, ColorValue>();

/** A palette colour at a lower strength, as SwiftUI's `.opacity` on a colour: `wash('warning', 0.14)`. */
export function wash(name: ColorName, opacity: number): ColorValue {
  const key = `${name}/${opacity}`;
  let color = washes.get(key);
  if (!color) {
    const [light, dark] = colors[name].map((value) => {
      const [r, g, b, a] = parts(value);
      return `rgba(${r},${g},${b},${+(a * opacity).toFixed(4)})`;
    }) as [string, string];
    color = dynamic(light, dark);
    washes.set(key, color);
  }
  return color;
}

/** White at a low strength, for tiles and chips on a backdrop. The same in light and dark. */
export const onInkTile = 'rgba(255,255,255,0.14)';
export const onInkChip = 'rgba(255,255,255,0.16)';

/** The two shadows under a dialog or a popup. CSS blur is twice SwiftUI's radius. */
function shadow(kind: keyof typeof shadows): ViewStyle {
  return {
    boxShadow: shadows[kind].map(({ color, radius, y }) => ({
      offsetX: 0,
      offsetY: y,
      blurRadius: radius * 2,
      color: palette[color],
    })),
  };
}

export const dialogShadow = shadow('dialog');
export const popupShadow = shadow('popup');

/** The shadow under a switch's thumb and a chosen segment. */
export const thumbShadow: ViewStyle = {
  shadowColor: palette.shadowThumb,
  shadowOpacity: 1,
  shadowRadius: 2,
  shadowOffset: { width: 0, height: 1 },
};

/** The design's card: the plain shade with a hairline border. Banners and dialogs pass 16. */
export function card(radius: number = corner.card, fill: ColorValue = palette.raised): ViewStyle {
  return {
    backgroundColor: fill,
    borderRadius: radius,
    borderCurve: 'continuous',
    borderWidth: 1,
    borderColor: palette.border,
  };
}

/** For the proof page only; removed with it. Screens use `sans()` from `type.ts`. */
export const inter = { regular: fonts.regular, medium: fonts.medium, semibold: fonts.semibold };
