import { DynamicColorIOS } from 'react-native';
import type { ColorValue } from 'react-native';

/** A colour that follows light and dark natively, without a redraw. */
export function dynamic(light: string, dark: string): ColorValue {
  return DynamicColorIOS({ light, dark });
}
