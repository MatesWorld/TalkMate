// The design's type, like `Font.sans` in `Theme.swift`: a text style sets the size, and the
// type grows with the user's text size. Plain data, drawn by `Txt` in `src/ui`.
import { defaultCategory, fonts, textCategories, textSizes, typeTable } from './values';
import type { TextCategory, TextStyleName } from './values';

export type Weight = 'regular' | 'medium' | 'semibold' | 'bold';

/** What `Txt` needs to draw text: the face, its size at the default text size, and how it grows. */
export type TypeFace = { family: string; size: number; ramp: TextStyleName; tracking?: number };

/** Inter in a text style: `sans('subheadline', 'medium')`. `scale` is as `Font.sans(scale:)`. */
export function sans(style: TextStyleName = 'body', weight: Weight = 'regular', scale = 1): TypeFace {
  return { family: fonts[weight], size: textSizes[style][defaultCategory] * scale, ramp: style };
}

/** Medium is the one italic the design uses. */
export function sansItalic(style: TextStyleName): TypeFace {
  return { family: fonts.mediumItalic, size: textSizes[style][defaultCategory], ramp: style };
}

/** Newsreader italic, for the wordmark's "Mate". */
export function serifItalic(style: TextStyleName, scale = 1): TypeFace {
  return { family: fonts.serifItalic, size: textSizes[style][defaultCategory] * scale, ramp: style };
}

/** A heading or count from the type table in `DESIGN.md`: `heading('pageTitle')`. */
export function heading(name: keyof typeof typeTable): TypeFace {
  const { style, size, weight, tracking } = typeTable[name];
  return { ...sans(style, weight, size / textSizes[style][defaultCategory]), tracking };
}

/** How much a text style has grown at a text size: 1 at the default. */
export function growth(style: TextStyleName, category: number): number {
  const sizes = textSizes[style];
  return (sizes[category] ?? sizes[defaultCategory]) / sizes[defaultCategory];
}

/**
 * The most a text style may grow when its text stops at `cap`, as SwiftUI's
 * `.dynamicTypeSize(...cap)`. It is React Native's `maxFontSizeMultiplier`.
 */
export function capFor(style: TextStyleName, cap: TextCategory): number {
  return growth(style, textCategories.indexOf(cap));
}

/**
 * The text size React Native's font scale stands for. iOS reports one of twelve steps; the
 * nearest one is taken, so a value in between still lands on a real size.
 */
export function categoryFor(fontScale: number): number {
  // React Native's own multipliers for the twelve sizes (`RCTAccessibilityManager`).
  const steps = [0.823, 0.882, 0.941, 1, 1.118, 1.235, 1.353, 1.786, 2.143, 2.643, 3.143, 3.571];
  let best = defaultCategory;
  steps.forEach((step, index) => {
    if (Math.abs(step - fontScale) < Math.abs(steps[best]! - fontScale)) best = index;
  });
  return best;
}

/** The first accessibility size, where layouts switch (`DynamicTypeSize.isAccessibilitySize`). */
export const firstAccessibilityCategory = textCategories.indexOf('accessibility1');
