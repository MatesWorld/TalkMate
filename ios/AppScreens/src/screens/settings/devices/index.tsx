// Settings › Devices: the computers this device syncs with directly, with no account and no
// cloud, and what it shares with them (`DevicesView.swift`). A computer is paired by scanning
// the code its Settings › Devices shows; the camera and the code stay in Swift, and this page
// learns only how the pairing went.
import { useState } from 'react';
import { AccessibilityInfo, ActivityIndicator, StyleSheet, View } from 'react-native';

import type { Devices as DevicesValue } from '../../../../contract/bridge';
import { useBridge, useSnapshot } from '../../../bridge';
import { corner, palette, sans, useTextSize } from '../../../theme';
import {
  AccentSwitch,
  Eyebrow,
  Icon,
  LoadState,
  Press,
  PrimaryButton,
  Screen,
  SettingsCard,
  SmallSecondaryButton,
  Txt,
} from '../../../ui';
import { confirm, useDevice, useWhenActive } from '../shared';
import { Column, Footnote, useChange } from '../parts';
import { deviceKinds, pairingProblem, statusLine } from './words';

type Computer = DevicesValue['computers'][number];

export function Devices() {
  const bridge = useBridge();
  const devices = useSnapshot('devices.get', { changed: 'devices.changed' });
  const { hello, device, canScan } = useDevice();
  const change = useChange();
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);

  // Sync also runs by itself, so one that could not be asked for is simply not asked for.
  useWhenActive(() => void bridge.call('devices.syncNow').catch(() => {}));

  if (!devices.data || !hello.data) return <LoadState of={[devices, hello]} />;
  const { computers, kinds } = devices.data;

  const scan = () => {
    setProblem(null);
    setBusy(true);
    const pairing = bridge.call('devices.pair');
    change(pairing);
    pairing
      .then(
        (answer) => {
          const message = pairingProblem(answer, device);
          setProblem(message);
          if (message) AccessibilityInfo.announceForAccessibility(message);
        },
        () => {},
      )
      .finally(() => setBusy(false));
  };

  const remove = async (computer: Computer) => {
    const yes = await confirm(bridge, {
      title: `Remove ${computer.name}?`,
      message: 'Everything stays on both devices. To sync again, pair them with a new code.',
      action: 'Remove',
    });
    if (yes) change(bridge.call('devices.remove', { id: computer.id }));
  };

  /** How a pairing goes, under the button that started it. */
  const pairing = (
    <>
      {busy ? <ActivityIndicator /> : null}
      {problem ? (
        <View style={styles.problem}>
          <Icon name="warning" size={16} color={palette.error} style={styles.warning} />
          <Txt font={sans('footnote')} color={palette.error} style={styles.fill}>
            {problem}
          </Txt>
        </View>
      ) : null}
    </>
  );
  const now = new Date();

  return (
    <Screen>
      <Column gap={16}>
        {computers.length === 0 ? (
          // With no computer paired: how to show a code there, then the button that scans it.
          <>
            <Footnote text="On your computer, open TalkMate Settings › Devices, turn on Network access, click Add device, then Show a code." />
            <View style={styles.group}>
              {canScan ? (
                <PrimaryButton title="Scan QR code" wide disabled={busy} onPress={scan} />
              ) : (
                <Footnote text="This device does not support QR scanning." />
              )}
              {pairing}
            </View>
          </>
        ) : (
          <View style={styles.group}>
            {/* Large text puts the button under the heading, where both stay whole. */}
            <View style={styles.heading}>
              <View style={styles.eyebrow}>
                <Eyebrow text="Synced computers" header />
              </View>
              {canScan ? (
                // `SmallSecondaryButton`, with the plus before its words.
                <Press
                  feel="plain"
                  disabledDim={0.5}
                  disabled={busy}
                  hitSlop={{ top: 5, bottom: 5 }}
                  onPress={scan}
                  accessibilityLabel="Add computer"
                  style={styles.add}
                >
                  <Icon name="add" size={16} />
                  <Txt font={sans('subheadline', 'medium')} style={styles.addWords}>
                    Add computer
                  </Txt>
                </Press>
              ) : null}
            </View>
            {pairing}
            <SettingsCard>
              {computers.map((computer) => (
                <ComputerRow
                  key={computer.id}
                  name={computer.name}
                  status={statusLine(computer, now)}
                  disabled={busy}
                  onRemove={() => void remove(computer)}
                />
              ))}
            </SettingsCard>
          </View>
        )}
        <SettingsCard title="What to sync">
          {deviceKinds.map((entry) => (
            <AccentSwitch
              key={entry.kind}
              label={entry.title}
              value={kinds.includes(entry.kind)}
              disabled={busy}
              onChange={(on) => change(bridge.call('devices.setKind', { kind: entry.kind, on }))}
            />
          ))}
        </SettingsCard>
      </Column>
    </Screen>
  );
}

/** A paired computer: its name and status, then Remove. Accessibility text sizes stack the two. */
function ComputerRow({
  name,
  status,
  disabled,
  onRemove,
}: {
  name: string;
  status: string;
  disabled: boolean;
  onRemove: () => void;
}) {
  const stacked = useTextSize().accessibility;
  return (
    <View style={[styles.computer, stacked && styles.stacked]}>
      <View style={[styles.who, stacked ? styles.stretch : styles.fill]} accessible>
        <Txt font={sans('body', 'medium')} lines={1}>
          {name}
        </Txt>
        <Txt font={sans('footnote')} color={palette.muted}>
          {status}
        </Txt>
      </View>
      <SmallSecondaryButton
        title="Remove"
        accessibilityLabel={`Remove ${name}`}
        disabled={disabled}
        onPress={onRemove}
      />
    </View>
  );
}

const styles = StyleSheet.create({
  fill: { flex: 1 },
  stretch: { alignSelf: 'stretch' },
  group: { gap: 8 },
  heading: {
    flexDirection: 'row',
    flexWrap: 'wrap',
    alignItems: 'center',
    justifyContent: 'space-between',
    columnGap: 12,
    rowGap: 8,
  },
  eyebrow: { paddingLeft: 4, maxWidth: '100%' },
  add: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 6,
    maxWidth: '100%',
    minHeight: 34,
    paddingHorizontal: 14,
    backgroundColor: palette.canvas,
    borderWidth: 1,
    borderColor: palette.borderStrong,
    borderRadius: corner.control,
    borderCurve: 'continuous',
  },
  addWords: { flexShrink: 1 },
  problem: { flexDirection: 'row', alignItems: 'flex-start', gap: 6, paddingHorizontal: 4 },
  warning: { marginTop: 1 },
  computer: { flexDirection: 'row', alignItems: 'center', gap: 12, paddingVertical: 3 },
  stacked: { flexDirection: 'column', alignItems: 'flex-start', gap: 8 },
  who: { gap: 2 },
});
