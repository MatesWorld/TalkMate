// Settings › Computer: connects this device to a computer of the user's, names the Connected
// Computer, says whether it answers now, turns Use computer on or off, and forgets it. While
// it answers, the page also shows and changes the computer's own Speech, Cleanup and models,
// which every device that uses it shares (`ComputerView.swift`). A Pairing Code is scanned or
// pasted in Swift: these pages learn only how the pairing went.
import { useEffect, useRef, useState } from 'react';
import { ActivityIndicator, StyleSheet, View } from 'react-native';

import type { ComputerModel, ComputerPicker } from '../../../../contract/bridge';
import { useBridge, useSnapshot } from '../../../bridge';
import { useNav } from '../../../nav';
import { palette, sans } from '../../../theme';
import {
  AccentSwitch,
  ActionRow,
  CompactButton,
  LinkRow,
  LoadState,
  PrimaryButton,
  Screen,
  SettingPicker,
  SettingsCard,
  Txt,
} from '../../../ui';
import { confirm, LabeledRow, useDevice, useWhenActive } from '../shared';
import { Column, Footnote, useChange } from '../parts';
import type { SettingsRoutes } from '../routes';
import { computerStatus, modelAction, modelState, pairingProblem, pickerOptions, showsShared, useNote } from './words';

export function Computer() {
  const nav = useNav<SettingsRoutes>();
  const bridge = useBridge();
  const computer = useSnapshot('computer.get', { changed: 'computer.changed' });
  const { hello, device, canScan } = useDevice();
  const change = useChange();
  /** A pairing or a forgetting started here is under way. */
  const [working, setWorking] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);

  // The computer can disconnect this device, and come and go, while TalkMate is in the background.
  useWhenActive(() => void bridge.call('computer.check').catch(() => {}));

  // Connected elsewhere, such as from a code opened with the Camera app: the last try's problem is over.
  const name = computer.data?.computer?.name ?? null;
  useEffect(() => {
    if (name !== null) setProblem(null);
  }, [name]);

  if (!computer.data || !hello.data) return <LoadState of={[computer, hello]} />;
  const { inUse, shared, busy } = computer.data;
  const status = computerStatus(computer.data);

  const pair = (from: 'scan' | 'paste') => {
    setProblem(null);
    setWorking(true);
    const pairing = bridge.call('computer.pair', { from });
    change(pairing);
    pairing
      .then(
        (answer) => setProblem(pairingProblem(answer, device)),
        () => {},
      )
      .finally(() => setWorking(false));
  };

  const forget = () => {
    setWorking(true);
    const forgetting = bridge.call('computer.disconnect');
    change(forgetting);
    forgetting.catch(() => {}).finally(() => setWorking(false));
  };

  return (
    <Screen>
      <Column gap={16}>
        {name !== null ? (
          <>
            <SettingsCard>
              <LabeledRow label={name} value={status} />
              <AccentSwitch
                label="Use computer"
                value={inUse}
                disabled={working}
                onChange={(on) => change(bridge.call('computer.setInUse', { on }))}
              />
            </SettingsCard>
            <Footnote text={useNote(inUse, device)} />
            {showsShared(computer.data) && shared ? (
              <>
                <SettingsCard title={`On ${name}`}>
                  <Choice
                    label="Speech"
                    picker={shared.speech}
                    disabled={working || busy}
                    onChoose={(id) => change(bridge.call('computer.chooseSpeech', { id }))}
                  />
                  {/* Smart cleans up the words too. */}
                  {shared.cleanup ? (
                    <Choice
                      label="Cleanup"
                      picker={shared.cleanup}
                      disabled={working || busy}
                      onChoose={(id) => change(bridge.call('computer.chooseCleanup', { id }))}
                    />
                  ) : null}
                  <View pointerEvents={working || busy ? 'none' : 'auto'} style={working || busy ? styles.off : null}>
                    <LinkRow title="Models" icon="chevron-right" onPress={() => nav.open('models')} />
                  </View>
                </SettingsCard>
                <Footnote
                  text={`These are ${name}’s own settings. A change here changes them for every device that uses it, and for the computer itself.`}
                />
                {computer.data.problem ? <Problem text={computer.data.problem} /> : null}
              </>
            ) : null}
            <SettingsCard>
              <ActionRow title="Forget computer" color={palette.error} disabled={working} onPress={forget} />
            </SettingsCard>
            <Footnote text="If you forget this computer, you’ll need a new code to pair it again." />
          </>
        ) : (
          <>
            {canScan ? (
              <PrimaryButton title="Scan QR code" wide disabled={working} onPress={() => pair('scan')} />
            ) : null}
            <SettingsCard>
              <ActionRow title="Paste code" disabled={working} onPress={() => pair('paste')} />
            </SettingsCard>
          </>
        )}
        {working ? <ActivityIndicator /> : null}
        {problem ? <Footnote text={problem} /> : null}
      </Column>
    </Screen>
  );
}

/** One of the computer's own settings, as a picker. Choosing what is chosen asks nothing. */
function Choice({
  label,
  picker,
  disabled,
  onChoose,
}: {
  label: string;
  picker: ComputerPicker;
  disabled: boolean;
  onChoose: (id: string) => void;
}) {
  return (
    <SettingPicker
      label={label}
      value={picker.chosen}
      options={pickerOptions(picker)}
      disabled={disabled}
      onChange={(id) => {
        if (id !== picker.chosen) onChoose(id);
      }}
    />
  );
}

/** Why the computer did not make the last change, in the app's words. */
function Problem({ text }: { text: string }) {
  return (
    <Txt font={sans('footnote')} color={palette.error} style={styles.problem}>
      {text}
    </Txt>
  );
}

/**
 * The computer's speech and cleanup models that TalkMate lists: download one, stop a download,
 * or remove one not in use, after a confirmation, since every device that uses the computer
 * loses it.
 */
export function ComputerModels() {
  const bridge = useBridge();
  const computer = useSnapshot('computer.get', { changed: 'computer.changed' });
  const change = useChange();
  // The page keeps the name it opened with if the computer is forgotten elsewhere meanwhile.
  const known = useRef('');
  if (computer.data?.computer) known.current = computer.data.computer.name;
  const name = known.current;

  if (!computer.data) return <LoadState of={[computer]} />;
  const { shared, busy, problem } = computer.data;

  const remove = async (model: ComputerModel) => {
    const yes = await confirm(bridge, {
      title: `Remove ${model.name} from ${name}?`,
      message: `Every device that uses ${name} loses this model. You can download it again later.`,
      action: model.downloading !== null ? 'Stop download' : 'Remove',
    });
    if (yes) change(bridge.call('computer.removeModel', { id: model.id }));
  };

  const section = (title: string, models: readonly ComputerModel[]) =>
    models.length > 0 ? (
      <SettingsCard title={title}>
        {models.map((model) => {
          const action = modelAction(model);
          return (
            <View key={model.id} style={styles.model}>
              <View style={styles.name}>
                <Txt>{model.name}</Txt>
                <Txt font={sans('footnote')} color={palette.muted}>
                  {modelState(model)}
                </Txt>
              </View>
              {action === 'stop' ? (
                <CompactButton
                  title="Stop"
                  accessibilityLabel={`Stop downloading ${model.name}`}
                  disabled={busy}
                  onPress={() => void remove(model)}
                />
              ) : action === 'download' ? (
                <CompactButton
                  title="Download"
                  accessibilityLabel={`Download ${model.name} to ${name}`}
                  disabled={busy}
                  onPress={() => change(bridge.call('computer.downloadModel', { id: model.id }))}
                />
              ) : action === 'remove' ? (
                <CompactButton
                  title="Remove"
                  accessibilityLabel={`Remove ${model.name} from ${name}`}
                  disabled={busy}
                  onPress={() => void remove(model)}
                />
              ) : null}
            </View>
          );
        })}
      </SettingsCard>
    ) : null;

  return (
    <Screen>
      <Column gap={16}>
        {shared ? section('Speech', shared.speechModels) : null}
        {shared ? section('Cleanup', shared.cleanupModels) : null}
        <Footnote text={`Models download to ${name} and run there, for every device that uses it.`} />
        {problem ? <Problem text={problem} /> : null}
      </Column>
    </Screen>
  );
}

const styles = StyleSheet.create({
  off: { opacity: 0.5 },
  problem: { paddingHorizontal: 4 },
  model: { flexDirection: 'row', alignItems: 'center', gap: 12 },
  name: { flex: 1, gap: 2 },
});
