// The web render's stand-in for the SwiftUI menu: it draws the same button, and a click picks
// the next option or runs the first action. It proves layout only.
import { Pressable } from 'react-native';

import type { MenuProps } from './Menu.types';

export function Menu<Id extends string>(props: MenuProps<Id>) {
  const press = () => {
    if ('options' in props) {
      const index = props.options.findIndex((option) => option.id === props.value);
      const next = props.options[(index + 1) % props.options.length];
      if (next) props.onChange(next.id);
    } else {
      props.actions.find((action) => !action.disabled)?.onPress();
    }
  };
  return (
    <Pressable
      accessibilityRole="button"
      accessibilityLabel={props.accessibilityLabel}
      disabled={props.disabled}
      onPress={press}
      style={props.disabled ? { opacity: 0.5 } : undefined}
    >
      {props.children}
    </Pressable>
  );
}
