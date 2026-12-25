import { Platform } from 'react-native';
import type { ColorValue, StyleProp, ViewStyle } from 'react-native';
import Svg, { Path, Rect } from 'react-native-svg';

import { flips, isRTL, palette, useTextSize } from '../theme';
import type { IconName, TextCategory } from '../theme';
import { drawing } from '../theme/icons';

type Props = {
  name: IconName;
  /** The solid drawing, for what is selected. */
  filled?: boolean;
  /** Its side at the default text size. It grows with the user's text size unless `fixed`. */
  size: number;
  fixed?: boolean;
  /** The text size it stops growing at, with the text beside it. */
  cap?: TextCategory;
  color?: ColorValue;
  style?: StyleProp<ViewStyle>;
};

/**
 * One of TalkMate's icons, as `Icon` in Swift. VoiceOver skips it: what it sits in carries the label.
 */
export function Icon({ name, filled = false, size, fixed = false, cap, color = palette.text, style }: Props) {
  const { scaled } = useTextSize();
  const side = fixed ? size : scaled(size, cap);
  const { box, shapes } = drawing(name, filled, size);
  // The web render's colours are CSS variables, which an SVG takes through `currentColor`.
  const web = Platform.OS === 'web';
  const paint = web ? 'currentColor' : color;
  return (
    <Svg
      width={side}
      height={side}
      viewBox={`0 0 ${box} ${box}`}
      accessible={false}
      accessibilityElementsHidden
      importantForAccessibility="no-hide-descendants"
      style={[web && ({ color } as ViewStyle), flips(name) && isRTL() && { transform: [{ scaleX: -1 }] }, style]}
    >
      {shapes.map((shape, index) =>
        'rect' in shape ? (
          <Rect
            key={index}
            x={shape.rect[0]}
            y={shape.rect[1]}
            width={shape.rect[2]}
            height={shape.rect[3]}
            rx={shape.rect[4]}
            fill={paint}
          />
        ) : shape.stroke ? (
          <Path
            key={index}
            d={shape.d}
            fill="none"
            stroke={paint}
            strokeWidth={shape.stroke}
            strokeLinecap={shape.cap ? 'round' : 'butt'}
            strokeLinejoin={shape.join ? 'round' : 'miter'}
          />
        ) : (
          <Path key={index} d={shape.d} fill={paint} fillRule={shape.evenOdd ? 'evenodd' : 'nonzero'} />
        ),
      )}
    </Svg>
  );
}
