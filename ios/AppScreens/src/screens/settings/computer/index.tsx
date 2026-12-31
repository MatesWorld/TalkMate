// Model settings for a computer already connected in Devices.
import { useRef } from 'react';
import { StyleSheet, View } from 'react-native';

import type { ComputerModel, ComputerPicker } from '../../../../contract/bridge';
import { useBridge, useSnapshot } from '../../../bridge';
import { useNav } from '../../../nav';
import { palette, sans, useTextSize } from '../../../theme';
import { CompactButton, LinkRow, LoadState, Screen, SettingPicker, SettingsCard, Txt } from '../../../ui';
import { confirm, LabeledRow, useWhenActive } from '../shared';
import { Column, Footnote, useChange } from '../parts';
import type { SettingsRoutes } from '../routes';
import { computerStatus, modelAction, modelState, pickerOptions, showsShared } from './words';

export function Computer() {
  const nav = useNav<SettingsRoutes>();
  const bridge = useBridge();
  const computer = useSnapshot('computer.get', { changed: 'computer.changed' });
  const change = useChange();

  // The computer can disconnect this device, and come and go, while TalkMate is in the background.
  useWhenActive(() => void bridge.call('computer.check').catch(() => {}));

  if (!computer.data) return <LoadState of={[computer]} />;
  const name = computer.data.computer?.name;
  if (!name)
    return (
      <Screen>
        <Footnote text="Device removed" />
      </Screen>
    );
  const { shared, busy } = computer.data;
  const status = computerStatus(computer.data);
  return (
    <Screen>
      <Column gap={16}>
        <SettingsCard>
          <LabeledRow label={name} value={status} />
        </SettingsCard>
        {showsShared(shared) ? (
          <>
            <SettingsCard title={`On ${name}`}>
              <Choice
                label="Speech"
                picker={shared.speech}
                disabled={busy}
                onChoose={(id) => change(bridge.call('computer.chooseSpeech', { id }))}
              />
              {/* Smart cleans up the words too. */}
              {shared.cleanup ? (
                <Choice
                  label="Cleanup"
                  picker={shared.cleanup}
                  disabled={busy}
                  onChoose={(id) => change(bridge.call('computer.chooseCleanup', { id }))}
                />
              ) : null}
              <View pointerEvents={busy ? 'none' : 'auto'} style={busy ? styles.off : null}>
                <LinkRow title="Models" icon="chevron-right" onPress={() => nav.open('models')} />
              </View>
            </SettingsCard>
            {computer.data.problem ? <Problem text={computer.data.problem} /> : null}
          </>
        ) : null}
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
  const large = useTextSize().accessibility;
  // The page keeps the name it opened with if the computer is forgotten elsewhere meanwhile.
  const known = useRef('');
  if (computer.data?.computer) known.current = computer.data.computer.name;
  const name = known.current;

  if (!computer.data) return <LoadState of={[computer]} />;
  const { shared, busy, problem } = computer.data;

  const remove = async (model: ComputerModel) => {
    const yes = await confirm(bridge, {
      title: `Remove ${model.name} from ${name}?`,
      message: `Every device that uses ${name} loses this model.`,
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
            <View key={model.id} style={[styles.model, large && styles.modelLarge]}>
              <View style={large ? styles.nameLarge : styles.name}>
                <Txt>{model.name}</Txt>
                <Txt font={sans('footnote')} color={palette.muted}>
                  {modelState(model)}
                </Txt>
              </View>
              {action === 'stop' ? (
                <CompactButton
                  title="Stop"
                  quiet
                  accessibilityLabel={`Stop downloading ${model.name}`}
                  disabled={busy}
                  onPress={() => void remove(model)}
                />
              ) : action === 'download' ? (
                <CompactButton
                  title="Download"
                  quiet
                  accessibilityLabel={`Download ${model.name} to ${name}`}
                  disabled={busy}
                  onPress={() => change(bridge.call('computer.downloadModel', { id: model.id }))}
                />
              ) : action === 'remove' ? (
                <CompactButton
                  title="Remove"
                  quiet
                  destructive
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
        {problem ? <Problem text={problem} /> : null}
      </Column>
    </Screen>
  );
}

const styles = StyleSheet.create({
  off: { opacity: 0.5 },
  problem: { paddingHorizontal: 4 },
  model: { flexDirection: 'row', alignItems: 'center', gap: 12, minHeight: 50, paddingVertical: 6 },
  // Accessibility text sizes put the button under the words.
  modelLarge: { flexDirection: 'column', alignItems: 'flex-start' },
  nameLarge: { alignSelf: 'stretch', gap: 2 },
  name: { flex: 1, gap: 2 },
});
