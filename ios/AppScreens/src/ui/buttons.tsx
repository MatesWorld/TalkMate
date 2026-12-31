// The buttons of `Theme.swift` and `SettingsView.swift`. Each keeps a 44pt tap area, also
// where it looks smaller. In a column a button is as wide as the column lets it be: give the
// column `alignItems` when the button should fit its label, or pass `wide` to say it fills.
import { StyleSheet, View } from 'react-native';
import type { ColorValue, StyleProp, ViewStyle } from 'react-native';

import { card, corner, palette, sans } from '../theme';
import type { IconName } from '../theme';
import { Icon } from './Icon';
import { Press } from './Press';
import type { PressProps } from './Press';
import { Txt } from './Txt';

type ButtonProps = Omit<PressProps, 'children' | 'feel' | 'dim' | 'style'> & {
  title: string;
  /** Fills the width it is given, as a label with `.frame(maxWidth: .infinity)`. */
  wide?: boolean;
  style?: StyleProp<ViewStyle>;
};

/**
 * The primary button: the accent with its contrasting label, a quiet tile while disabled.
 * At most one per screen or sheet. `danger` is the same button in the error red.
 */
export function PrimaryButton({ title, wide, danger, disabled, style, ...rest }: ButtonProps & { danger?: boolean }) {
  const fill = disabled ? palette.tile : danger ? palette.error : palette.action;
  const label = disabled ? palette.muted : danger ? palette.textOnError : palette.actionText;
  return (
    <Press
      {...rest}
      feel="press"
      dim={0.9}
      disabledDim={1}
      disabled={disabled}
      style={[styles.regular, { backgroundColor: fill }, wide && styles.wide, style]}
    >
      <Txt font={sans('subheadline', 'medium')} color={label} align="center">
        {title}
      </Txt>
    </Press>
  );
}

/** The quiet companion to the primary button: a plain tile with a hairline ring. */
export function SecondaryButton({ title, wide, icon, style, ...rest }: ButtonProps & { icon?: IconName }) {
  return (
    <Press {...rest} feel="press" style={[styles.regular, card(corner.control), wide && styles.wide, style]}>
      {icon ? <Icon name={icon} size={16} /> : null}
      <Txt font={sans('subheadline', 'medium')} align="center">
        {title}
      </Txt>
    </Press>
  );
}

/** A small button for a card's corner or the Undo banner: the accent, or a quiet tile. */
export function CompactButton({
  title,
  quiet,
  destructive,
  style,
  ...rest
}: ButtonProps & { quiet?: boolean; destructive?: boolean }) {
  return (
    // A finger-sized target that leaves the card's height alone.
    <Press
      {...rest}
      feel="plain"
      dim={0.8}
      disabledDim={0.5}
      hitSlop={{ top: 6, bottom: 6 }}
      style={[styles.fits, style]}
    >
      <CompactButtonFace title={title} quiet={quiet} destructive={destructive} />
    </Press>
  );
}

/** What `CompactButton` draws, also for a whole card that is one button. */
export function CompactButtonFace({
  title,
  quiet,
  destructive,
}: {
  title: string;
  quiet?: boolean;
  destructive?: boolean;
}) {
  return (
    <View style={[styles.compact, { backgroundColor: quiet ? palette.tile : palette.action }]}>
      <Txt
        font={sans('footnote', 'medium')}
        color={destructive ? palette.error : quiet ? palette.text : palette.actionText}
      >
        {title}
      </Txt>
    </View>
  );
}

/** A small outlined button beside a heading or in a row, as wide as its label. */
export function SmallSecondaryButton({ title, style, ...rest }: ButtonProps) {
  return (
    <Press {...rest} feel="plain" disabledDim={0.5} hitSlop={{ top: 5, bottom: 5 }} style={[styles.small, style]}>
      <Txt font={sans('subheadline', 'medium')} lines={1}>
        {title}
      </Txt>
    </Press>
  );
}

/** A square icon button with a 44pt target, such as the pencil and the bin in a row. */
export function IconButton({
  icon,
  size,
  label,
  color = palette.whisper,
  filled,
  ...rest
}: Omit<PressProps, 'children' | 'feel'> & {
  icon: IconName;
  size: number;
  /** What VoiceOver calls it. */
  label: string;
  color?: ColorValue;
  filled?: boolean;
}) {
  return (
    <Press {...rest} feel="icon" accessibilityLabel={label} style={[styles.icon, rest.style]}>
      <Icon name={icon} size={size} color={color} filled={filled} />
    </Press>
  );
}

const styles = StyleSheet.create({
  regular: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'center',
    gap: 6,
    minHeight: 44,
    paddingHorizontal: 20,
    paddingVertical: 10,
    borderRadius: corner.control,
    borderCurve: 'continuous',
  },
  wide: { alignSelf: 'stretch' },
  fits: { flexShrink: 0 },
  compact: {
    minHeight: 32,
    paddingHorizontal: 14,
    justifyContent: 'center',
    borderRadius: corner.control,
    borderCurve: 'continuous',
  },
  small: {
    flexShrink: 0,
    minHeight: 34,
    paddingHorizontal: 14,
    justifyContent: 'center',
    backgroundColor: palette.canvas,
    borderWidth: 1,
    borderColor: palette.borderStrong,
    borderRadius: corner.control,
    borderCurve: 'continuous',
  },
  icon: { width: 44, height: 44, alignItems: 'center', justifyContent: 'center' },
});
