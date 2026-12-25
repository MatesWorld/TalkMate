import { useRef } from 'react';
import { Animated, Easing, Pressable } from 'react-native';
import type { PressableProps, StyleProp, ViewStyle } from 'react-native';

import { useReduceMotion } from '../theme';

const AnimatedPressable = Animated.createAnimatedComponent(Pressable);

export type PressProps = Omit<PressableProps, 'style' | 'children'> & {
  /**
   * The press feedback, as the Swift button styles: `press` shrinks to 0.97 and dims,
   * `icon` (a small icon-only button) shrinks to 0.94 and dims, `plain` only dims.
   */
  feel?: 'press' | 'icon' | 'plain';
  /** How far it dims while held. 0.7 unless the original says otherwise. */
  dim?: number;
  /** How far it dims while disabled. */
  disabledDim?: number;
  /** Shrinks while held even with `feel="plain"`, for a style that draws its own pressed look. */
  shrink?: boolean;
  style?: StyleProp<ViewStyle>;
  children?: React.ReactNode;
};

/**
 * Every tappable thing: it dims and shrinks slightly while held, so a tap never seems ignored.
 * Nothing shrinks while Reduce Motion is on.
 */
export function Press({
  feel = 'press',
  dim = 0.7,
  disabledDim = 0.4,
  shrink,
  style,
  children,
  disabled,
  accessibilityState,
  ...rest
}: PressProps) {
  const reduceMotion = useReduceMotion();
  const pressed = useRef(new Animated.Value(0)).current;
  const to = feel === 'icon' ? 0.94 : feel === 'press' || shrink ? 0.97 : 1;
  const move = (value: number) =>
    Animated.timing(pressed, {
      toValue: value,
      duration: 100,
      easing: Easing.out(Easing.quad),
      useNativeDriver: true,
    }).start();

  return (
    <AnimatedPressable
      accessibilityRole="button"
      {...rest}
      disabled={disabled}
      accessibilityState={{ ...accessibilityState, disabled: disabled ?? undefined }}
      onPressIn={(event) => {
        move(1);
        rest.onPressIn?.(event);
      }}
      onPressOut={(event) => {
        move(0);
        rest.onPressOut?.(event);
      }}
      style={[
        style,
        {
          opacity: disabled ? disabledDim : pressed.interpolate({ inputRange: [0, 1], outputRange: [1, dim] }),
          transform: [{ scale: reduceMotion ? 1 : pressed.interpolate({ inputRange: [0, 1], outputRange: [1, to] }) }],
        },
      ]}
    >
      {children}
    </AnimatedPressable>
  );
}
