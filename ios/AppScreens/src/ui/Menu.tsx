// The only file that imports @expo/ui. A real SwiftUI `Menu`, so it opens, looks and reads to
// VoiceOver as iOS's own. `Menu.web.tsx` stands in for it in the web render.
import { Button, Host, Menu as NativeMenu, Picker, RNHostView, Text } from '@expo/ui/swift-ui';
import {
  accessibilityLabel as label,
  accessibilityValue as value,
  disabled as off,
  tag,
} from '@expo/ui/swift-ui/modifiers';
import { View } from 'react-native';

import type { MenuProps } from './Menu.types';

/**
 * Opens a menu from whatever is drawn inside it. Give `options`, `value` and `onChange` for a
 * choice (the chosen one is ticked), or `actions` for things to do.
 */
export function Menu<Id extends string>(props: MenuProps<Id>) {
  const { accessibilityLabel, disabled, children } = props;
  const chosen = 'options' in props ? props.options.find((option) => option.id === props.value)?.title : undefined;
  return (
    <Host matchContents>
      <NativeMenu
        modifiers={[label(accessibilityLabel), ...(chosen ? [value(chosen)] : []), ...(disabled ? [off(true)] : [])]}
        label={
          <RNHostView matchContents>
            {/* The label only draws: taps go to the menu around it. */}
            <View pointerEvents="none" style={disabled ? { opacity: 0.5 } : undefined}>
              {children}
            </View>
          </RNHostView>
        }
      >
        {'options' in props ? (
          <Picker
            label={props.title ?? accessibilityLabel}
            selection={props.value}
            onSelectionChange={(id: Id) => props.onChange(id)}
          >
            {props.options.map((option) => (
              <Text key={option.id} modifiers={[tag(option.id)]}>
                {option.title}
              </Text>
            ))}
          </Picker>
        ) : (
          props.actions.map((action) => (
            <Button
              key={action.title}
              label={action.title}
              role={action.destructive ? 'destructive' : 'default'}
              onPress={action.onPress}
              modifiers={action.disabled ? [off(true)] : []}
            />
          ))
        )}
      </NativeMenu>
    </Host>
  );
}
