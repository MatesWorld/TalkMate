// Small pieces from `Theme.swift`: the card, the eyebrow, the wordmark, the backdrop, a divider.
import { Image, StyleSheet, View, useColorScheme } from 'react-native';
import type { ColorValue, ImageSourcePropType, ViewProps } from 'react-native';
import Svg, { Defs, LinearGradient, Rect, Stop } from 'react-native-svg';

import { card, corner, isRTL, palette, sans, serifItalic } from '../theme';
import type { TextStyleName } from '../theme';
import { Txt } from './Txt';

/** The design's card: the plain shade with a hairline border and 12pt corners. */
export function Card({
  radius = corner.card,
  fill = palette.raised,
  style,
  ...rest
}: ViewProps & { radius?: number; fill?: ColorValue }) {
  return <View {...rest} style={[card(radius, fill), style]} />;
}

/** A small section label in sentence case. */
export function Eyebrow({ text, header }: { text: string; header?: boolean }) {
  return (
    <Txt font={sans('caption1', 'semibold')} color={palette.muted} accessibilityRole={header ? 'header' : undefined}>
      {text}
    </Txt>
  );
}

/** "TalkMate" with the wordmark's italic serif "Mate", a step larger than "Talk". */
export function Wordmark({ style = 'title2', color = palette.text }: { style?: TextStyleName; color?: ColorValue }) {
  return (
    <Txt font={sans(style, 'medium')} color={color} accessibilityLabel="TalkMate">
      Talk
      <Txt font={serifItalic(style, 37 / 34)} color={color}>
        Mate
      </Txt>
    </Txt>
  );
}

/** The hairline between rows. */
export function Divider() {
  return <View style={styles.divider} />;
}

/** The photographs that ship with the screens, so a banner can change with an update. */
export const backdrops = {
  home: require('../../assets/backdrops/backdrop-home.jpg'),
  notes: require('../../assets/backdrops/backdrop-notes.jpg'),
  shortcuts: require('../../assets/backdrops/backdrop-shortcuts.jpg'),
  vocabulary: require('../../assets/backdrops/backdrop-vocab.jpg'),
} satisfies Record<string, ImageSourcePropType>;

export type BackdropName = keyof typeof backdrops;

/**
 * A photograph with its readability scrim: near opaque at the leading edge, clearing towards
 * the trailing edge. It fills what it is put in, behind the content, and takes no taps.
 */
export function Backdrop({ name }: { name: BackdropName }) {
  const dark = useColorScheme() === 'dark';
  const stops = dark ? [0.94, 0.83, 0.34] : [0.9, 0.74, 0.18];
  const [from, to] = isRTL() ? ['1', '0'] : ['0', '1'];
  return (
    <View
      style={styles.backdrop}
      pointerEvents="none"
      accessibilityElementsHidden
      importantForAccessibility="no-hide-descendants"
    >
      {/* A bundled picture brings its own size, so the size is said outright. */}
      <Image source={backdrops[name]} resizeMode="cover" style={styles.photo} accessibilityIgnoresInvertColors />
      <Svg width="100%" height="100%" style={StyleSheet.absoluteFill}>
        <Defs>
          <LinearGradient id="scrim" x1={from} y1="0" x2={to} y2="0">
            <Stop offset="0" stopColor="#000" stopOpacity={stops[0]} />
            <Stop offset="0.34" stopColor="#000" stopOpacity={stops[1]} />
            <Stop offset="1" stopColor="#000" stopOpacity={stops[2]} />
          </LinearGradient>
        </Defs>
        <Rect width="100%" height="100%" fill="url(#scrim)" />
      </Svg>
    </View>
  );
}

/** A thin progress bar in the accent, for a download. `value` runs from 0 to 1. */
export function ProgressBar({
  value,
  color = palette.accent,
  trackColor = palette.barIdle,
  label,
}: {
  value: number;
  color?: ColorValue;
  trackColor?: ColorValue;
  label?: string;
}) {
  const share = Math.max(0, Math.min(1, value));
  return (
    <View
      style={[styles.track, { backgroundColor: trackColor }]}
      accessible
      accessibilityRole="progressbar"
      accessibilityLabel={label}
      accessibilityValue={{ min: 0, max: 100, now: Math.round(share * 100) }}
    >
      <View style={[styles.progress, { width: `${share * 100}%`, backgroundColor: color }]} />
    </View>
  );
}

const styles = StyleSheet.create({
  divider: { height: StyleSheet.hairlineWidth, backgroundColor: palette.border },
  backdrop: {
    position: 'absolute',
    top: 0,
    right: 0,
    bottom: 0,
    left: 0,
    backgroundColor: palette.ink,
    overflow: 'hidden',
  },
  photo: { position: 'absolute', top: 0, left: 0, width: '100%', height: '100%' },
  track: { height: 4, borderRadius: 2, overflow: 'hidden', alignSelf: 'stretch' },
  progress: { height: 4, borderRadius: 2 },
});
