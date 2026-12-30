// One provider in a model picker, and Gemini's Smart or Verbatim (`ProviderCard` and
// `GeminiModePicker` in APIKeysView.swift).
import { StyleSheet, View } from 'react-native';

import type { API, APIPatch, GeminiMode, ModelKind } from '../../../contract/bridge';
import { useBridge } from '../../bridge';
import { palette, sans } from '../../theme';
import { AccentSwitch, CompactButtonFace, Divider, Icon, Press, SettingPicker, Txt } from '../../ui';
import { ChoiceCard, Radio, useChange } from './parts';

type Provider = API['providers'][number];

const modes = [
  { id: 'smart', title: 'Smart' },
  { id: 'verbatim', title: 'Verbatim' },
] as const;

const openAISpeechModels = [
  { id: 'transcribe', title: 'GPT-Transcribe' },
  { id: 'realtime', title: 'GPT-Realtime-2.1' },
] as const;

export function GeminiModePicker({ mode, onChange }: { mode: GeminiMode; onChange: (mode: GeminiMode) => void }) {
  return <SettingPicker label="Transcription" value={mode} options={modes} onChange={onChange} />;
}

export function OpenAISpeechModelPicker({
  realtime,
  onChange,
}: {
  realtime: boolean;
  onChange: (realtime: boolean) => void;
}) {
  return (
    <SettingPicker
      label="Model"
      value={realtime ? 'realtime' : 'transcribe'}
      options={openAISpeechModels}
      onChange={(id) => onChange(id === 'realtime')}
    />
  );
}

/**
 * A radio, the provider's mark and its name, drawn like a model card. Without a key, the whole
 * card opens Add key. Chosen, it also holds what is set for this job: Live for speech, the
 * model for cleanup.
 */
export function ProviderCard({ provider, kind, api }: { provider: Provider; kind: ModelKind; api: API }) {
  const bridge = useBridge();
  const run = useChange();
  const change = (patch: APIPatch) => run(bridge.call('api.change', { patch }));
  const hasKey = api.saved.includes(provider.id);
  const selected = api.choice[kind] === provider.id;
  const name = (
    <View style={styles.name}>
      <Radio selected={selected} />
      <Icon name={provider.id} size={20} />
      <Txt font={sans('body', 'semibold')}>{provider.name}</Txt>
    </View>
  );
  return (
    <ChoiceCard selected={selected}>
      {hasKey ? (
        <Press
          feel="plain"
          dim={0.6}
          onPress={() => change({ [kind]: provider.id })}
          accessibilityState={{ selected }}
          style={styles.row}
        >
          {name}
        </Press>
      ) : (
        // Large text moves the button under the name, where both stay whole.
        <Press
          feel="plain"
          dim={0.6}
          onPress={() => run(bridge.call('api.addKey', { provider: provider.id, use: kind }))}
          accessibilityLabel={`Add ${provider.name} key`}
          style={[styles.row, styles.wraps]}
        >
          {name}
          <CompactButtonFace title="Add key" quiet />
        </Press>
      )}
      {selected ? (
        <View style={styles.settings}>
          <Divider />
          <View style={styles.setting}>
            {kind === 'speech' ? (
              <View style={styles.speech}>
                {provider.id === 'openai' ? (
                  <>
                    <OpenAISpeechModelPicker
                      realtime={api.choice.openaiRealtime}
                      onChange={(openaiRealtime) => change({ openaiRealtime })}
                    />
                    {api.choice.openaiRealtime ? (
                      <Txt font={sans('footnote')} color={palette.muted}>
                        GPT-Realtime-2.1 streams speech and cleans it up in one step using your writing style and
                        vocabulary.
                      </Txt>
                    ) : (
                      <>
                        <Divider />
                        <AccentSwitch
                          label={<Txt font={sans('subheadline', 'medium')}>Live</Txt>}
                          accessibilityLabel="Live"
                          value={api.choice.live}
                          onChange={(live) => change({ live })}
                        />
                      </>
                    )}
                  </>
                ) : (
                  <>
                    <AccentSwitch
                      label={<Txt font={sans('subheadline', 'medium')}>Live</Txt>}
                      accessibilityLabel="Live"
                      value={api.choice.live}
                      onChange={(live) => change({ live })}
                    />
                    {provider.id === 'gemini' ? (
                      <>
                        <Divider />
                        <GeminiModePicker
                          mode={api.choice.geminiMode}
                          onChange={(geminiMode) => change({ geminiMode })}
                        />
                        <Txt font={sans('footnote')} color={palette.muted}>
                          Smart lets Gemini clean up speech and follow spoken edits. Verbatim keeps your wording and
                          lets you choose AI Text Cleanup.
                        </Txt>
                      </>
                    ) : null}
                  </>
                )}
              </View>
            ) : (
              <SettingPicker
                label="Model"
                value={api.choice.cleanupModels[provider.id] ?? ''}
                options={provider.cleanupModels}
                onChange={(id) => change({ cleanupModel: { provider: provider.id, id } })}
              />
            )}
          </View>
        </View>
      ) : null}
    </ChoiceCard>
  );
}

const styles = StyleSheet.create({
  name: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  // As tall with Add key as without.
  row: { flexDirection: 'row', alignItems: 'center', minHeight: 60, padding: 14 },
  wraps: { flexWrap: 'wrap', justifyContent: 'space-between', columnGap: 8, rowGap: 8 },
  settings: { paddingLeft: 42, paddingRight: 14 },
  setting: { minHeight: 56, paddingVertical: 6, justifyContent: 'center' },
  speech: { gap: 8 },
});
