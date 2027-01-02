import { useEffect, useState } from 'react';
import { AccessibilityInfo, ActivityIndicator, AppState, StyleSheet, TextInput, View } from 'react-native';

import { useBridge, useSnapshot } from '../../../bridge';
import { useNav } from '../../../nav';
import { palette, sans } from '../../../theme';
import {
  AccentSwitch,
  ActionRow,
  LoadState,
  NavRow,
  PrimaryButton,
  Screen,
  SettingsCard,
  SmallSecondaryButton,
  useToast,
} from '../../../ui';
import { confirm, useDevice, useWhenActive } from '../shared';
import { Column, Footnote, useChange } from '../parts';
import type { SettingsRoutes } from '../routes';
import { deviceKinds, pairingProblem, statusLine } from './words';

export function Devices() {
  const bridge = useBridge();
  const nav = useNav<SettingsRoutes>();
  const toast = useToast();
  const devices = useSnapshot('devices.get', { changed: 'devices.changed' });
  const { hello, device, canScan } = useDevice();
  const [adding, setAdding] = useState(false);
  const [busy, setBusy] = useState(false);
  const [digits, setDigits] = useState('');
  const [problem, setProblem] = useState<string | null>(null);
  useWhenActive(() => void bridge.call('devices.syncNow').catch(() => {}));

  if (!devices.data || !hello.data) return <LoadState of={[devices, hello]} />;
  const { computers } = devices.data;
  const showCode = adding || !computers.length;
  const pair = async (code?: string) => {
    if (busy) return;
    setBusy(true);
    setProblem(null);
    try {
      const answer = await bridge.call('devices.pair', code ? { digits: code } : {});
      const message = pairingProblem(answer, device);
      setProblem(message);
      if (message) AccessibilityInfo.announceForAccessibility(message);
      if (answer.outcome === 'paired' || answer.outcome === 'syncOnly') setAdding(false);
      if (answer.outcome === 'paired') toast(`Paired with ${answer.name ?? 'your computer'}`);
      if (answer.outcome !== 'cancelled') setDigits('');
    } catch {
      setProblem('Couldn’t connect. Try again.');
    } finally {
      setBusy(false);
    }
  };
  const paste = async () => {
    setProblem(null);
    try {
      const { text } = await bridge.call('devices.paste');
      setDigits(text);
      if (!text) setProblem('Copy the six digits on your computer first.');
    } catch {
      setProblem('Enter the six digits instead.');
    }
  };
  return (
    <Screen>
      <Column gap={16}>
        {!!computers.length && (
          <SettingsCard>
            {computers.map((computer) => (
              <NavRow
                key={computer.id}
                icon="laptop"
                title={computer.name}
                value={statusLine(computer, new Date())}
                onPress={() => nav.open('device', { id: computer.id, name: computer.name })}
              />
            ))}
          </SettingsCard>
        )}
        {showCode ? (
          <>
            <Footnote text="On your computer, open Settings › Devices. Turn on Network access and select Add device." />
            {canScan && <PrimaryButton title="Scan QR code" wide disabled={busy} onPress={() => void pair()} />}
            <SettingsCard>
              <View style={styles.code}>
                <TextInput
                  accessibilityLabel="Pairing code"
                  placeholder="Enter code"
                  placeholderTextColor={palette.muted}
                  value={digits}
                  editable={!busy}
                  keyboardType="number-pad"
                  autoCorrect={false}
                  onChangeText={(text) => {
                    setProblem(null);
                    setDigits(text.replace(/[^0-9]/g, '').slice(0, 6));
                  }}
                  style={styles.input}
                />
                <SmallSecondaryButton
                  title={digits.length === 6 ? 'Connect' : 'Paste code'}
                  disabled={busy}
                  onPress={() => void (digits.length === 6 ? pair(digits) : paste())}
                />
              </View>
            </SettingsCard>
          </>
        ) : null}
        {busy && <ActivityIndicator />}
        {problem && <Footnote text={problem} error />}
        {!!computers.length && (
          <SettingsCard>
            <ActionRow
              title={adding ? 'Cancel' : 'Add device'}
              disabled={busy}
              onPress={() => {
                setAdding(!adding);
                setDigits('');
                setProblem(null);
              }}
            />
          </SettingsCard>
        )}
      </Column>
    </Screen>
  );
}

export function DeviceDetails({ id }: SettingsRoutes['device']) {
  const nav = useNav<SettingsRoutes>();
  const bridge = useBridge();
  const devices = useSnapshot('devices.get', { changed: 'devices.changed' });
  const change = useChange();
  useWhenActive(() => void bridge.call('devices.syncNow').catch(() => {}));
  useEffect(() => {
    if (!nav.isFront || !id) return;
    let pending = false;
    const timer = setInterval(() => {
      if (pending || AppState.currentState !== 'active') return;
      pending = true;
      void bridge
        .call('devices.refresh', { id })
        .catch(() => {})
        .finally(() => {
          pending = false;
        });
    }, 5000);
    return () => clearInterval(timer);
  }, [bridge, id, nav.isFront]);
  if (!devices.data) return <LoadState of={[devices]} />;
  const computer =
    devices.data.computers.find((item) => item.id === id) ?? (!id ? devices.data.computers[0] : undefined);
  if (!computer)
    return (
      <Screen>
        <Footnote text="Device removed" />
      </Screen>
    );
  const remove = async () => {
    if (
      !(await confirm(bridge, {
        title: 'Remove ' + computer.name + '?',
        message: 'Both devices keep their data.',
        action: 'Remove',
      }))
    )
      return;
    const work = bridge.call('devices.remove', { id: computer.id });
    change(work);
    await work.then(
      () => nav.close(),
      () => {},
    );
  };
  const removed = computer.state === 'removed';
  return (
    <Screen>
      <Column gap={16}>
        {computer.transcription !== null && (
          <SettingsCard>
            <AccentSwitch
              label="Use for transcription"
              disabled={removed}
              value={computer.transcription}
              onChange={(on) => change(bridge.call('devices.setKind', { id: computer.id, kind: 'transcription', on }))}
            />
            {computer.transcription && !removed && (
              <NavRow icon="laptop" title="Computer settings" onPress={() => nav.open('computer')} />
            )}
          </SettingsCard>
        )}
        {computer.state !== 'notSyncing' && (
          <SettingsCard>
            {deviceKinds.map(({ kind, title }) => (
              <AccentSwitch
                key={kind}
                label={title}
                disabled={removed}
                value={computer.kinds.includes(kind)}
                onChange={(on) => change(bridge.call('devices.setKind', { id: computer.id, kind, on }))}
              />
            ))}
          </SettingsCard>
        )}
        <SettingsCard>
          <ActionRow title="Remove device" color={palette.error} onPress={() => void remove()} />
        </SettingsCard>
      </Column>
    </Screen>
  );
}

const styles = StyleSheet.create({
  code: { flexDirection: 'row', alignItems: 'center', gap: 12, minHeight: 46 },
  input: {
    flex: 1,
    minHeight: 44,
    fontSize: sans().size,
    fontFamily: sans().family,
    color: palette.text,
    fontVariant: ['tabular-nums'],
  },
});
