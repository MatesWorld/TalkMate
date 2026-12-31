// The pieces of a settings page (`SettingsView.swift`, and the switch from `Theme.swift`).
import { Children, Fragment, isValidElement, useEffect, useRef } from 'react';
import { Animated, Easing, StyleSheet, View } from 'react-native';
import type { ColorValue } from 'react-native';

import { card, corner, isRTL, palette, sans, thumbShadow, useTextSize, wash } from '../theme';
import type { IconName } from '../theme';
import { Divider, Eyebrow } from './basics';
import { Icon } from './Icon';
import { Menu } from './Menu';
import type { MenuOption } from './Menu.types';
import { Press } from './Press';
import { Txt } from './Txt';

/** Children as a flat list, without the empty ones and with fragments opened. */
function rows(children: React.ReactNode): React.ReactNode[] {
  return Children.toArray(children).flatMap((child) =>
    isValidElement<{ children?: React.ReactNode }>(child) && child.type === Fragment
      ? rows(child.props.children)
      : [child],
  );
}

/** Each child is one row, separated by inset hairlines. */
export function SettingsCard({ title, children }: { title?: string; children: React.ReactNode }) {
  const list = rows(children);
  return (
    <View style={styles.section}>
      {title ? (
        <View style={styles.sectionTitle}>
          <Eyebrow text={title} header />
        </View>
      ) : null}
      <View style={[styles.card, card()]}>
        {list.map((row, index) => (
          <Fragment key={index}>
            <View style={styles.cardRow}>{row}</View>
            {index < list.length - 1 ? <Divider /> : null}
          </Fragment>
        ))}
      </View>
    </View>
  );
}

/** A small heading over a control that stands on the page without a card. */
export function SettingsSection({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <View style={styles.section}>
      <View style={styles.sectionTitle}>
        <Eyebrow text={title} header />
      </View>
      {children}
    </View>
  );
}

/**
 * The switch: ink with a white thumb in light, cream with a dark thumb in dark. The whole row
 * is the switch, with its label at the leading edge. `label` is a string, or the row's own
 * title and small print.
 */
export function AccentSwitch({
  label,
  value,
  onChange,
  disabled,
  accessibilityLabel,
  accessibilityHint,
}: {
  label?: React.ReactNode;
  value: boolean;
  onChange: (value: boolean) => void;
  disabled?: boolean;
  /** Needed when `label` is not a string. */
  accessibilityLabel?: string;
  accessibilityHint?: string;
}) {
  const place = useRef(new Animated.Value(value ? 1 : 0)).current;
  useEffect(() => {
    Animated.timing(place, {
      toValue: value ? 1 : 0,
      duration: 200,
      easing: Easing.out(Easing.cubic),
      useNativeDriver: true,
    }).start();
  }, [value, place]);
  return (
    <Press
      feel="plain"
      dim={1}
      disabledDim={0.5}
      disabled={disabled}
      onPress={() => onChange(!value)}
      accessibilityRole="switch"
      accessibilityLabel={accessibilityLabel ?? (typeof label === 'string' ? label : undefined)}
      accessibilityHint={accessibilityHint}
      accessibilityState={{ checked: value }}
      style={styles.switchRow}
    >
      <View style={styles.fill}>{typeof label === 'string' ? <Txt>{label}</Txt> : label}</View>
      <View style={[styles.track, { backgroundColor: value ? palette.switchOn : palette.switchOff }]}>
        <Animated.View
          style={[
            styles.thumb,
            thumbShadow,
            { backgroundColor: value ? palette.switchThumbOn : palette.switchThumbOff },
            {
              transform: [
                { translateX: place.interpolate({ inputRange: [0, 1], outputRange: [0, isRTL() ? -20 : 20] }) },
              ],
            },
          ]}
        />
      </View>
    </Press>
  );
}

/** The dropdown: the title, then a compact value that opens a menu of the options. */
export function SettingPicker<Id extends string>({
  label,
  value,
  options,
  onChange,
  disabled,
}: {
  label: string;
  value: Id;
  options: readonly MenuOption<Id>[];
  onChange: (id: Id) => void;
  disabled?: boolean;
}) {
  const chosen = options.find((option) => option.id === value)?.title ?? '';
  return (
    // Large text moves the value under its title, where both stay whole.
    <View style={[styles.picker, disabled && styles.off]}>
      {/* The menu says its own title to VoiceOver. */}
      <Txt accessibilityElementsHidden importantForAccessibility="no" style={styles.shrinks}>
        {label}
      </Txt>
      <Menu
        options={options}
        value={value}
        onChange={onChange}
        accessibilityLabel={label}
        disabled={disabled}
      >
        <View style={[styles.pickerValue, card(corner.control, palette.canvas)]}>
          <Txt font={sans('subheadline', 'medium')} lines={1} style={styles.shrinks}>
            {chosen}
          </Txt>
          <Icon name="chevron-up-down" size={14} color={palette.muted} />
        </View>
      </Menu>
    </View>
  );
}

/** A row that goes somewhere: its title, then a quiet arrow. */
export function LinkRow({ title, icon, onPress }: { title: string; icon: IconName; onPress: () => void }) {
  return (
    <Press
      feel="plain"
      dim={0.6}
      onPress={onPress}
      accessibilityRole={icon === 'open' ? 'link' : 'button'}
      style={styles.linkRow}
    >
      <Txt style={styles.fill}>{title}</Txt>
      <Icon name={icon} size={15} color={palette.whisper} />
    </Press>
  );
}

/**
 * A row that opens a page or a picker: an optional icon on a tile, the title over what is set
 * there now, then a quiet arrow. A warning puts an amber dot before the arrow.
 */
export function NavRow({
  icon,
  title,
  value,
  warning,
  disabled,
  onPress,
}: {
  icon?: IconName;
  title: string;
  value?: string;
  warning?: boolean;
  disabled?: boolean;
  onPress: () => void;
}) {
  return (
    // The whole row takes taps, with the space its card puts around it.
    <Press
      feel="plain"
      dim={0.6}
      disabledDim={0.5}
      disabled={disabled}
      onPress={onPress}
      hitSlop={{ top: 6, bottom: 6 }}
      accessibilityLabel={value ? `${title}, ${value}` : title}
      style={styles.navRow}
    >
      {icon ? <IconTile icon={icon} /> : null}
      <View style={styles.navText}>
        <Txt>{title}</Txt>
        {/* A long value, such as a computer's name, is cut short rather than filling the page. */}
        {value ? (
          <Txt font={sans('footnote')} color={palette.muted} lines={2}>
            {value}
          </Txt>
        ) : null}
      </View>
      {warning ? <View style={styles.dot} /> : null}
      <Icon name="chevron-right" size={15} color={palette.whisper} />
    </Press>
  );
}

/** A row that does something, tappable across its width. Destructive rows pass the error red. */
export function ActionRow({
  title,
  color = palette.accent,
  disabled,
  onPress,
}: {
  title: string;
  color?: ColorValue;
  disabled?: boolean;
  onPress: () => void;
}) {
  return (
    <Press feel="plain" dim={0.6} disabledDim={0.5} disabled={disabled} onPress={onPress} style={styles.actionRow}>
      <Txt font={sans('subheadline', 'medium')} color={color}>
        {title}
      </Txt>
    </Press>
  );
}

/** A row of options with the chosen one raised, like iOS's segmented control in TalkMate's colours. */
export function SegmentedChoice<Id extends string>({
  value,
  options,
  onChange,
  disabled,
}: {
  value: Id;
  /** `spoken` is what VoiceOver says for a title that is an abbreviation, such as "24h". */
  options: readonly (MenuOption<Id> & { spoken?: string })[];
  onChange: (id: Id) => void;
  /** Takes no taps. What it stands in fades it, as SwiftUI's `.disabled` on a container. */
  disabled?: boolean;
}) {
  // The largest text stacks the options, where each stays whole.
  const stacked = useTextSize().accessibility;
  return (
    <View style={[styles.segments, stacked && styles.segmentsStacked]}>
      {options.map((option) => {
        const on = option.id === value;
        return (
          <Press
            key={option.id}
            feel="plain"
            dim={0.6}
            disabledDim={1}
            disabled={disabled}
            onPress={() => onChange(option.id)}
            accessibilityLabel={option.spoken ?? option.title}
            accessibilityState={{ selected: on }}
            style={[styles.segment, !stacked && styles.fill, on && styles.segmentOn, on && thumbShadow]}
          >
            <Txt
              font={sans('subheadline', 'medium')}
              color={on ? palette.text : palette.muted}
              lines={1}
              shrink={0.8}
              align="center"
            >
              {option.title}
            </Txt>
          </Press>
        );
      })}
    </View>
  );
}

/**
 * An icon on a quiet rounded square, at the start of a row. It stops growing before the
 * largest text sizes, which need the width.
 */
export function IconTile({
  icon,
  color = palette.text,
  fill = palette.tile,
}: {
  icon: IconName;
  color?: ColorValue;
  fill?: ColorValue;
}) {
  const side = useTextSize().scaled(32, 'xxLarge');
  return (
    <View
      style={[styles.iconTile, { width: side, height: side, backgroundColor: fill }]}
      accessibilityElementsHidden
      importantForAccessibility="no-hide-descendants"
    >
      <Icon name={icon} size={18} cap="xxLarge" color={color} />
    </View>
  );
}

/**
 * Something TalkMate still needs before it works fully, with the button that does it. Show it
 * only while it is needed. The children are its lines: a `Txt` in subheadline semibold, then
 * small print.
 */
export function AttentionCard({
  icon,
  action,
  children,
}: {
  icon: IconName;
  action?: React.ReactNode;
  children: React.ReactNode;
}) {
  // The largest text moves the button under what it does.
  const stacked = useTextSize().accessibility;
  return (
    <View style={[styles.attention, card(), stacked && styles.attentionStacked]}>
      <View style={[styles.attentionLead, stacked ? styles.stretch : styles.fill]}>
        <IconTile icon={icon} color={palette.warning} fill={wash('warning', 0.14)} />
        <View style={styles.attentionText}>{children}</View>
      </View>
      {action}
    </View>
  );
}

const styles = StyleSheet.create({
  fill: { flex: 1 },
  stretch: { alignSelf: 'stretch' },
  shrinks: { flexShrink: 1 },
  off: { opacity: 0.5 },
  section: { gap: 8 },
  sectionTitle: { paddingHorizontal: 4 },
  card: { paddingHorizontal: 16, paddingVertical: 4 },
  cardRow: { minHeight: 44, paddingVertical: 6, justifyContent: 'center' },
  switchRow: { flexDirection: 'row', alignItems: 'center', gap: 12 },
  track: { width: 51, height: 31, borderRadius: 15.5, padding: 2 },
  thumb: { width: 27, height: 27, borderRadius: 13.5 },
  picker: {
    flexDirection: 'row',
    flexWrap: 'wrap',
    alignItems: 'center',
    justifyContent: 'space-between',
    columnGap: 12,
    rowGap: 8,
  },
  pickerValue: { flexDirection: 'row', alignItems: 'center', gap: 8, minHeight: 34, paddingLeft: 14, paddingRight: 10 },
  linkRow: { flexDirection: 'row', alignItems: 'center', minHeight: 44, paddingVertical: 6, marginVertical: -6 },
  navRow: { flexDirection: 'row', alignItems: 'center', gap: 12, minHeight: 50 },
  navText: { flex: 1, gap: 2 },
  dot: { width: 8, height: 8, borderRadius: 4, backgroundColor: palette.warning },
  actionRow: { minHeight: 44, justifyContent: 'center', paddingVertical: 6, marginVertical: -6 },
  segments: {
    flexDirection: 'row',
    padding: 3,
    backgroundColor: palette.tile,
    borderRadius: corner.control,
    borderCurve: 'continuous',
  },
  segmentsStacked: { flexDirection: 'column' },
  segment: { minHeight: 36, alignItems: 'center', justifyContent: 'center' },
  segmentOn: { backgroundColor: palette.segment, borderRadius: corner.row, borderCurve: 'continuous' },
  iconTile: { alignItems: 'center', justifyContent: 'center', borderRadius: corner.control, borderCurve: 'continuous' },
  attention: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 12,
    paddingLeft: 14,
    paddingRight: 12,
    paddingVertical: 12,
  },
  attentionStacked: { flexDirection: 'column', alignItems: 'flex-start' },
  attentionLead: { flexDirection: 'row', alignItems: 'center', gap: 12 },
  attentionText: { flex: 1, gap: 2 },
});
