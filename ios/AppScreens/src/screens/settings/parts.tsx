// Pieces the Settings pages share (`SettingsView.swift`).
import { useCallback } from 'react';
import { StyleSheet, View } from 'react-native';
import type { StyleProp, ViewStyle } from 'react-native';

import { useBridge } from '../../bridge';
import { corner, palette, sans } from '../../theme';
import { Icon, Txt } from '../../ui';
import { tell } from '../words/hooks';

/**
 * Runs a change the user asked for. The pages draw what the app says, so a change the app
 * refuses leaves its control where it was; this says that it did not happen.
 */
export function useChange() {
  const bridge = useBridge();
  return useCallback(
    (change: Promise<unknown>) => {
      change.catch(() => tell(bridge, 'That didn’t work', 'Try again.'));
    },
    [bridge],
  );
}

/**
 * A settings page's column: 8pt under the navigation bar and 24pt at the end, unless the page
 * says otherwise.
 */
export function Column({
  gap,
  top = 8,
  bottom = 24,
  children,
}: {
  gap: number;
  top?: number;
  bottom?: number;
  children: React.ReactNode;
}) {
  // `Screen` already leaves 24pt at the end.
  return <View style={{ gap, paddingTop: top, marginBottom: bottom - 24 }}>{children}</View>;
}

/** Says that something is set up. */
export function ReadyRow({ text }: { text: string }) {
  return (
    <View style={styles.ready}>
      <Icon name="checkmark-circle" size={20} color={palette.accent} />
      <Txt color={palette.accent} style={styles.fill}>
        {text}
      </Txt>
    </View>
  );
}

/** Small print that stands on the page, in line with the cards' text. */
export function Footnote({ text }: { text: string }) {
  return (
    <Txt font={sans('footnote')} color={palette.muted} style={styles.footnote}>
      {text}
    </Txt>
  );
}

/**
 * A card that is one of several choices: its line is heavier while it is the chosen one. The
 * line is drawn over the card, so choosing one moves nothing inside it.
 */
export function ChoiceCard({
  selected,
  style,
  children,
}: {
  selected: boolean;
  style?: StyleProp<ViewStyle>;
  children: React.ReactNode;
}) {
  return (
    <View style={[styles.choice, style]}>
      {children}
      <View pointerEvents="none" style={[styles.choiceLine, selected ? styles.chosen : styles.unchosen]} />
    </View>
  );
}

/** The radio at the start of a choice card. */
export function Radio({ selected }: { selected: boolean }) {
  return (
    <Icon
      name="radio-button"
      filled={selected}
      size={20}
      color={selected ? palette.accent : palette.accentMuted}
    />
  );
}

const styles = StyleSheet.create({
  fill: { flex: 1 },
  ready: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  footnote: { paddingHorizontal: 4 },
  choice: { alignSelf: 'stretch', backgroundColor: palette.raised, borderRadius: corner.card, borderCurve: 'continuous' },
  choiceLine: {
    position: 'absolute',
    top: 0,
    right: 0,
    bottom: 0,
    left: 0,
    borderRadius: corner.card,
    borderCurve: 'continuous',
  },
  chosen: { borderWidth: 1.5, borderColor: palette.accent },
  unchosen: { borderWidth: 1, borderColor: palette.border },
});
