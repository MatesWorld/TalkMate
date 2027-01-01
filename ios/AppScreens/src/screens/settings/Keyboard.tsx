// Settings › Keyboard: whether it is set up, with the steps when it isn't, then its switches
// in Apple's order, grouped, and Labs.
import { StyleSheet, View } from 'react-native';

import type { Keyboard as KeyboardState, WholeLine } from '../../../contract/bridge';
import { useBridge, useSnapshot } from '../../bridge';
import { palette, sans } from '../../theme';
import {
  AccentSwitch,
  ActionRow,
  CompactButton,
  LinkRow,
  LoadState,
  NavRow,
  ProgressBar,
  Screen,
  SegmentedChoice,
  SettingsCard,
  Txt,
} from '../../ui';
import { Column, ReadyRow, useChange } from './parts';
import { useDevice } from './shared';
import { KeyboardSetupSteps } from './Setup';
import { keyboardGroupTitles, removeModelTitle, wholeLineShowsModel, wholeLineStatus } from './words';

export function Keyboard() {
  const bridge = useBridge();
  const change = useChange();
  const { device } = useDevice();
  const keyboard = useSnapshot('keyboard.get', { changed: 'keyboard.changed' });
  if (!keyboard.data) return <LoadState of={[keyboard]} />;
  const { data } = keyboard;
  return (
    <Screen>
      <Column gap={24}>
        {data.setUp ? (
          <SettingsCard>
            <ReadyRow text="The TalkMate keyboard is ready" />
            {/* TalkMate's own page in Settings, where its keyboard and Full Access are turned on. */}
            <LinkRow
              title="Open Settings"
              icon="open"
              onPress={() => change(bridge.call('app.openSystemSettings'))}
            />
          </SettingsCard>
        ) : (
          <KeyboardSetupSteps />
        )}
        {data.setUp ? (
          <SettingsCard>
            <NavRow
              icon="clipboard"
              title="Paste without asking"
              onPress={() => change(bridge.call('keyboard.openPasteGuide'))}
            />
          </SettingsCard>
        ) : null}
        {data.groups.map((group) => {
          const haptics = group.id === 'feedback' && group.settings.some((setting) => setting.id === 'haptics' && setting.on);
          return (
            <SettingsCard key={group.id} title={keyboardGroupTitles[group.id]}>
              {group.settings.map((setting) => (
                <AccentSwitch
                  key={setting.id}
                  label={setting.title}
                  value={setting.on}
                  onChange={(on) => change(bridge.call('keyboard.set', { id: setting.id, on }))}
                />
              ))}
              {haptics ? (
                <View style={styles.block}>
                  <Txt>Strength</Txt>
                  {/* The app plays one tick at the strength chosen. */}
                  <SegmentedChoice
                    value={data.hapticStrength}
                    options={data.hapticStrengthOptions}
                    onChange={(id) => change(bridge.call('keyboard.setHapticStrength', { id }))}
                  />
                </View>
              ) : null}
            </SettingsCard>
          );
        })}
        <SettingsCard title="Labs">
          {adaptiveTouchRows(data.adaptiveTouch, {
            set: (on) => change(bridge.call('keyboard.setAdaptiveTouch', { on })),
            reset: () => change(bridge.call('keyboard.resetAdaptiveTouch')),
          })}
          {wholeLineRows(data.wholeLine, device, (action) => change(bridge.call('keyboard.wholeLine', { action })))}
        </SettingsCard>
      </Column>
    </Screen>
  );
}

// The two below give rows to the card, which rules a line between each: so they are lists of
// rows, not components.

/** Adaptive touch's switch, and below it while on, what the keyboard has learned and its reset. */
function adaptiveTouchRows(
  touch: KeyboardState['adaptiveTouch'],
  on: { set: (on: boolean) => void; reset: () => void },
) {
  return [
    <AccentSwitch key="touch" label="Adaptive touch" value={touch.on} onChange={on.set} />,
    touch.on ? (
      <View key="status" style={styles.labeled} accessible>
        <Txt style={styles.fill}>Status</Txt>
        <Txt color={palette.secondary} style={styles.shrinks}>
          {touch.status}
        </Txt>
      </View>
    ) : null,
    touch.on ? <ActionRow key="reset" title="Reset touch learning" onPress={on.reset} /> : null,
  ];
}

type WholeLineAction = 'on' | 'off' | 'download' | 'cancel' | 'retry' | 'remove';

/** Smart context autocorrect's switch, and its model's download under it. */
function wholeLineRows(line: WholeLine, device: string, act: (action: WholeLineAction) => void) {
  const title = 'Smart context autocorrect';
  if (line.state === 'unsupported') {
    return [
      <View key="line" style={styles.unsupported}>
        <AccentSwitch label={title} value={false} disabled onChange={() => {}} />
        <Txt font={sans('footnote')} color={palette.muted}>
          {`Needs an ${device} with 6 GB of memory`}
        </Txt>
      </View>,
    ];
  }
  return [
    <AccentSwitch key="line" label={title} value={line.on} onChange={(on) => act(on ? 'on' : 'off')} />,
    wholeLineShowsModel(line) ? (
      <View key="model" style={styles.block}>
        <Txt font={sans('footnote')} color={palette.muted}>
          {wholeLineStatus(line)}
        </Txt>
        {line.state === 'downloading' ? <ProgressBar value={line.progress ?? 0} label={title} /> : null}
        <View style={styles.action}>
          {line.state === 'downloading' ? (
            <CompactButton title="Cancel" quiet onPress={() => act('cancel')} />
          ) : line.state === 'failed' ? (
            <CompactButton title="Try again" onPress={() => act('retry')} />
          ) : line.state === 'ready' ? (
            <ActionRow title={removeModelTitle(line)} color={palette.error} onPress={() => act('remove')} />
          ) : line.state === 'notDownloaded' ? (
            <CompactButton title="Download" onPress={() => act('download')} />
          ) : null}
        </View>
      </View>
    ) : null,
  ];
}

const styles = StyleSheet.create({
  fill: { flex: 1 },
  shrinks: { flexShrink: 1 },
  block: { gap: 8, paddingVertical: 4 },
  labeled: { flexDirection: 'row', alignItems: 'center', gap: 12 },
  unsupported: { gap: 4 },
  action: { alignItems: 'flex-start' },
});
