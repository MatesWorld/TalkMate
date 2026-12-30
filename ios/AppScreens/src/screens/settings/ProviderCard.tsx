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
  return (
    <ProviderChoice
      icon={provider.id}
      name={provider.name}
      selected={selected}
      action={hasKey ? null : { title: 'Add key', label: `Add ${provider.name} key` }}
      onPress={() =>
        hasKey
          ? change({ [kind]: provider.id })
          : run(bridge.call('api.addKey', { provider: provider.id, use: kind }))
      }
    >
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
                  GPT-Realtime-2.1 streams speech and cleans it up in one step using your writing style and vocabulary.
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
                  <GeminiModePicker mode={api.choice.geminiMode} onChange={(geminiMode) => change({ geminiMode })} />
                  <Txt font={sans('footnote')} color={palette.muted}>
                    Smart lets Gemini clean up speech and follow spoken edits. Verbatim keeps your wording and lets
                    you choose AI Text Cleanup.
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
    </ProviderChoice>
  );
}

export function ProviderChoice({
  icon,
  name,
  selected,
  action,
  disabled,
  onPress,
  children,
  footer,
}: {
  icon: Provider['id'];
  name: string;
  selected: boolean;
  action: { title: string; label: string } | null;
  disabled?: boolean;
  onPress: () => void;
  children: React.ReactNode;
  footer?: React.ReactNode;
}) {
  return (
    <ChoiceCard selected={selected}>
      <Press
        feel="plain"
        dim={0.6}
        onPress={onPress}
        disabled={disabled}
        accessibilityLabel={action?.label}
        accessibilityState={action ? undefined : { selected }}
        style={[styles.row, action && styles.wraps]}
      >
        <View style={styles.name}>
          <Radio selected={selected} />
          <Icon name={icon} size={20} />
          <Txt font={sans('body', 'semibold')}>{name}</Txt>
        </View>
        {action ? <CompactButtonFace title={action.title} quiet /> : null}
      </Press>
      {selected ? (
        <View style={styles.settings}>
          <Divider />
          {children ? <View style={styles.setting}>{children}</View> : null}
          {children && footer ? <Divider /> : null}
          {footer}
        </View>
      ) : null}
    </ChoiceCard>
  );
}

const styles = StyleSheet.create({
  name: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  // Large text moves the button below the name.
  row: { flexDirection: 'row', alignItems: 'center', minHeight: 60, padding: 14 },
  wraps: { flexWrap: 'wrap', justifyContent: 'space-between', columnGap: 8, rowGap: 8 },
  settings: { paddingLeft: 42, paddingRight: 14 },
  setting: { minHeight: 56, paddingVertical: 6, justifyContent: 'center' },
  speech: { gap: 8 },
});
