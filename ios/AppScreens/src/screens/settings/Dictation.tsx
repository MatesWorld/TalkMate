// Settings › Dictation: what listens, what transcribes, how the text goes in, and how long
// recordings are kept.
import type { SettingsPatch } from '../../../contract/bridge';
import { useBridge, useSnapshot } from '../../bridge';
import { useNav } from '../../nav';
import {
  AccentSwitch,
  LoadState,
  NavRow,
  Screen,
  SegmentedChoice,
  SettingPicker,
  SettingsCard,
  SettingsSection,
} from '../../ui';
import { Column, useChange } from './parts';
import type { SettingsRoutes } from './routes';

export function Dictation() {
  const nav = useNav<SettingsRoutes>();
  const bridge = useBridge();
  const change = useChange();
  const settings = useSnapshot('settings.get', { changed: 'settings.changed' });
  const dictation = useSnapshot('dictation.get', { changed: 'dictation.changed' });
  if (!settings.data || !dictation.data) return <LoadState of={[settings, dictation]} />;
  const set = (patch: SettingsPatch) => change(bridge.call('settings.set', { patch }));
  const { data } = settings;
  return (
    <Screen>
      <Column gap={22}>
        <SettingsCard>
          <SettingPicker
            label="Microphone"
            value={data.microphone}
            options={data.microphoneOptions}
            onChange={(microphone) => set({ microphone })}
          />
          <NavRow
            title="Speech model"
            value={data.speechTitle}
            disabled={!dictation.data.prepared}
            onPress={() => nav.open('speechModel')}
          />
        </SettingsCard>
        <SettingsCard>
          <AccentSwitch
            label="Live transcription"
            value={data.liveTranscription}
            onChange={(liveTranscription) => set({ liveTranscription })}
          />
          <AccentSwitch label="End with full stop" value={data.fullStop} onChange={(fullStop) => set({ fullStop })} />
          <AccentSwitch
            label="Spoken formatting"
            value={data.spokenFormatting}
            onChange={(spokenFormatting) => set({ spokenFormatting })}
          />
          <AccentSwitch label="Auto-send" value={data.autoSend} onChange={(autoSend) => set({ autoSend })} />
        </SettingsCard>
        <SettingsSection title="Keep recordings">
          {/* A shorter time takes effect at once, as on the desktop. */}
          <SegmentedChoice
            value={data.keepRecordings}
            options={data.keepRecordingsOptions}
            onChange={(keepRecordings) => set({ keepRecordings })}
          />
        </SettingsSection>
      </Column>
    </Screen>
  );
}
