// The design's values, as plain data: no React Native here, so tests can read it.
// `Theme.swift` holds the same values for the Swift that remains; `values.test.ts` fails when
// the two differ.

/** The light palette's ink at a low strength, as `Palette.lightInk`. */
const ink = (alpha: number) => `rgba(28,28,28,${alpha})`;
const white = (alpha: number) => `rgba(255,255,255,${alpha})`;
const black = (alpha: number) => `rgba(0,0,0,${alpha})`;

/** `Palette` in `Theme.swift`: each colour's light and dark value. */
export const colors = {
  canvas: ['#f5f5f5', '#171414'],
  surface: ['#ffffff', '#201d1d'],
  raised: ['#ffffff', '#201d1d'],
  field: ['#ffffff', '#201d1d'],
  sheet: ['#ffffff', '#171414'],
  tile: ['#ebebeb', '#322e2e'],
  segment: ['#ffffff', '#4a4545'],
  ink: ['#0f0f0f', '#0f0f0f'],
  text: ['#1c1c1c', '#fdfcfc'],
  secondary: [ink(0.68), '#d4d0d0'],
  muted: ['#6b6b6b', '#a8a5a5'],
  whisper: ['#6b6b6b', '#a8a5a5'],
  accent: ['#1c1c1c', '#fdfcfc'],
  accentMuted: ['#b8b8b8', '#5e5a5a'],
  action: ['#1c1c1c', '#fdfcfc'],
  actionText: ['#ffffff', '#201d1d'],
  chart: ['#10ab61', '#4cc764'],
  chartMuted: ['rgba(20,193,111,0.14)', '#2b6e3a'],
  navSelection: ['#e4e4e4', '#322e2e'],
  navSelectionText: ['#1c1c1c', '#fdfcfc'],
  switchOn: ['#1c1c1c', '#fdfcfc'],
  switchThumbOn: ['#ffffff', '#201d1d'],
  switchOff: [ink(0.12), '#4a4545'],
  switchThumbOff: ['#ffffff', '#d4d0d0'],
  shadowThumb: [ink(0.12), black(0.32)],
  barIdle: [ink(0.08), '#3a3535'],
  heatEmpty: [ink(0.05), '#2f2b2b'],
  success: ['#1a8f34', '#4cc764'],
  warning: ['#dd5b00', '#ff9a4d'],
  error: ['#d4332f', '#ff7369'],
  textOnError: ['#ffffff', '#171414'],
  onInk: ['#fdfcfc', '#fdfcfc'],
  border: [ink(0.12), white(0.1)],
  borderStrong: [ink(0.24), white(0.22)],
  shadowDialogWide: [ink(0.1), black(0.56)],
  shadowDialogTight: [ink(0.1), black(0.36)],
  shadowPopupTight: [ink(0.1), black(0.32)],
  shadowPopupWide: [ink(0.1), black(0.36)],
  scrim: [black(0.5), black(0.7)],
  borderSubtle: [ink(0.2), white(0.18)],
} as const satisfies Record<string, readonly [string, string]>;

export type ColorName = keyof typeof colors;

/** `Corner` in `Theme.swift`. */
export const corner = { small: 4, row: 5, control: 8, card: 12, banner: 16 } as const;

/** A single column of rows is no wider than this, centred (`readableWidth`). */
export const readableWidth = 720;

/**
 * The two shadows under a dialog and under a popup, as SwiftUI draws them: `radius` is half a
 * CSS blur.
 */
export const shadows = {
  dialog: [
    { color: 'shadowDialogTight', radius: 4, y: 8 },
    { color: 'shadowDialogWide', radius: 14, y: 20 },
  ],
  popup: [
    { color: 'shadowPopupTight', radius: 3, y: 2 },
    { color: 'shadowPopupWide', radius: 12, y: 10 },
  ],
} as const;

/** The app registers these itself (`UIAppFonts`), so they are used by PostScript name. */
export const fonts = {
  regular: 'Inter-Regular',
  medium: 'Inter-Medium',
  semibold: 'Inter-SemiBold',
  bold: 'Inter-Bold',
  mediumItalic: 'Inter-MediumItalic',
  serifItalic: 'Newsreader-Italic',
} as const;

/**
 * Apple's text styles: the point size at each of the twelve text sizes, from extra small to
 * the fifth accessibility size. The fourth column is the default, which `Theme.swift` calls
 * `pointSize`. The names are React Native's `dynamicTypeRamp` values.
 */
export const textSizes = {
  largeTitle: [31, 32, 33, 34, 36, 38, 40, 44, 48, 52, 56, 60],
  title1: [25, 26, 27, 28, 30, 32, 34, 38, 43, 48, 53, 58],
  title2: [19, 20, 21, 22, 24, 26, 28, 34, 39, 44, 50, 56],
  title3: [17, 18, 19, 20, 22, 24, 26, 31, 37, 43, 49, 55],
  headline: [14, 15, 16, 17, 19, 21, 23, 28, 33, 40, 47, 53],
  body: [14, 15, 16, 17, 19, 21, 23, 28, 33, 40, 47, 53],
  callout: [13, 14, 15, 16, 18, 20, 22, 26, 32, 38, 44, 51],
  subheadline: [12, 13, 14, 15, 17, 19, 21, 25, 30, 36, 42, 49],
  footnote: [12, 12, 12, 13, 15, 17, 19, 23, 27, 33, 38, 44],
  caption1: [11, 11, 11, 12, 14, 16, 18, 22, 26, 32, 37, 43],
  caption2: [11, 11, 11, 11, 13, 15, 17, 20, 24, 29, 34, 40],
} as const satisfies Record<string, readonly number[]>;

export type TextStyleName = keyof typeof textSizes;

/** The twelve text sizes, in order. `large` is the default. */
export const textCategories = [
  'xSmall',
  'small',
  'medium',
  'large',
  'xLarge',
  'xxLarge',
  'xxxLarge',
  'accessibility1',
  'accessibility2',
  'accessibility3',
  'accessibility4',
  'accessibility5',
] as const;

export type TextCategory = (typeof textCategories)[number];

/** The default text size's place in `textCategories`. */
export const defaultCategory = 3;

/**
 * The iOS type table in `DESIGN.md`: each custom heading and count as a text style scaled to
 * the size the design gives it, so it still grows with the user's text size.
 */
export const typeTable = {
  pageTitle: { style: 'largeTitle', size: 26, weight: 'semibold', tracking: -0.39 },
  homeHeading: { style: 'title1', size: 28, weight: 'semibold', tracking: -0.42 },
  promoHeading: { style: 'title2', size: 22, weight: 'semibold', tracking: -0.33 },
  dialogHeading: { style: 'title2', size: 24, weight: 'medium', tracking: -0.19 },
  sectionHeading: { style: 'title3', size: 20, weight: 'medium', tracking: 0 },
  usageTotal: { style: 'largeTitle', size: 34, weight: 'medium', tracking: 0 },
  fieldLabel: { style: 'subheadline', size: 14, weight: 'medium', tracking: 0 },
} as const;
