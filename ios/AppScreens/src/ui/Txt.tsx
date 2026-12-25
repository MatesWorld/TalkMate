import { Platform, Text } from 'react-native';
import type { ColorValue, TextProps, TextStyle } from 'react-native';

import { capFor, growth, palette, sans, useTextSize } from '../theme';
import type { TextCategory, TypeFace } from '../theme';

export type TxtProps = Omit<TextProps, 'numberOfLines'> & {
  /** From `sans()`, `sansItalic()`, `serifItalic()` or `heading()`. Settings text when left out. */
  font?: TypeFace;
  color?: ColorValue;
  /** The text size this text stops growing at, as SwiftUI's `.dynamicTypeSize(...cap)`. */
  cap?: TextCategory;
  /** `lineLimit`. */
  lines?: number;
  /** `minimumScaleFactor`: how far one line may shrink before it is cut short. */
  shrink?: number;
  /** `monospacedDigit`, for numbers that line up or change in place. */
  tabular?: boolean;
  /** Extra tracking in points, where the face has none of its own. */
  tracking?: number;
  align?: TextStyle['textAlign'];
  /** A size the screen has already scaled itself, which must not grow again (`Font.sans(size:)`). */
  fixed?: boolean;
};

const defaultFont = sans('subheadline');

/** The font styles for a face at a text size. `TextInput` shares it through `useFaceStyle`. */
export function useFaceStyle(font: TypeFace, cap?: TextCategory, fixed = false) {
  const { category } = useTextSize();
  const most = cap ? capFor(font.ramp, cap) : undefined;
  // iOS grows the type itself, by the text style. The web render has no text size, so it is done here.
  const size =
    Platform.OS === 'web' && !fixed ? font.size * Math.min(growth(font.ramp, category), most ?? Infinity) : font.size;
  return {
    style: { fontFamily: font.family, fontSize: size, letterSpacing: font.tracking } satisfies TextStyle,
    dynamicTypeRamp: font.ramp,
    maxFontSizeMultiplier: most,
  };
}

/**
 * All text in the screens: Inter in an iOS text style, growing with the user's text size.
 * Like SwiftUI's `Text` with `.font(.sans(…))` and `.foregroundStyle(…)`.
 */
export function Txt({
  font = defaultFont,
  color = palette.text,
  cap,
  lines,
  shrink,
  tabular,
  tracking,
  align,
  fixed,
  style,
  ...rest
}: TxtProps) {
  const face = useFaceStyle(font, cap, fixed);
  return (
    <Text
      dynamicTypeRamp={face.dynamicTypeRamp}
      maxFontSizeMultiplier={face.maxFontSizeMultiplier}
      numberOfLines={lines}
      adjustsFontSizeToFit={shrink !== undefined}
      minimumFontScale={shrink}
      allowFontScaling={!fixed}
      {...rest}
      style={[
        face.style,
        { color, textAlign: align },
        // A browser will not make text narrower than its longest word; iOS will, and wraps or cuts it.
        Platform.OS === 'web' && { minWidth: 0 },
        tracking !== undefined && { letterSpacing: tracking },
        tabular && { fontVariant: ['tabular-nums'] },
        style,
      ]}
    />
  );
}
