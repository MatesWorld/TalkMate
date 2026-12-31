// Settings › AI Text Cleanup: its switch and model, then Format and the writing styles, with a
// sample of what each style makes of one spoken sentence. Lite is never sent either, so with
// Lite in use both stay visible but off, under a way to change model.
import { StyleSheet, View } from 'react-native';

import type { CleanupStyle, SettingsPatch } from '../../../contract/bridge';
import { useBridge, useSnapshot } from '../../bridge';
import { useNav } from '../../nav';
import { card, palette, sans, serifItalic } from '../../theme';
import {
  AccentSwitch,
  CompactButton,
  Icon,
  LoadState,
  NavRow,
  Press,
  Screen,
  SegmentedChoice,
  SettingsCard,
  SettingsSection,
  Txt,
} from '../../ui';
import { ChoiceCard, Column, Radio, useChange } from './parts';
import { GeminiModePicker, OpenAISpeechModelPicker } from './ProviderCard';
import type { SettingsRoutes } from './routes';
import { formats, notDownloaded, styleSamples, styleTitles, styles as writingStyles } from './words';

const spoken = "um so i'm gonna be late can we move the meeting to thursday";

export function Cleanup() {
  const nav = useNav<SettingsRoutes>();
  const bridge = useBridge();
  const change = useChange();
  const settings = useSnapshot('settings.get', { changed: 'settings.changed' });
  const dictation = useSnapshot('dictation.get', { changed: 'dictation.changed' });
  const api = useSnapshot('api.get', { changed: 'api.changed' });
  if (!settings.data || !dictation.data || !api.data) return <LoadState of={[settings, dictation, api]} />;

  const set = (patch: SettingsPatch) => change(bridge.call('settings.set', { patch }));
  const chooseModel = () => nav.open('cleanupModel');
  const { data } = settings;
  const { prepared } = dictation.data;
  const { choice } = api.data;
  const usesSmart = choice.usesSmart;
  const usesRealtime = choice.usesRealtime;
  const combined = usesSmart || usesRealtime;
  const lite = !data.cleanupFollowsStyle;
  return (
    <Screen>
      <Column gap={22}>
        <SettingsCard>
          {choice.speech === 'gemini' ? (
            <GeminiModePicker
              mode={choice.geminiMode}
              onChange={(geminiMode) => change(bridge.call('api.change', { patch: { geminiMode } }))}
            />
          ) : null}
          {usesRealtime ? (
            <OpenAISpeechModelPicker
              label="Speech model"
              realtime={choice.openaiRealtime}
              onChange={(openaiRealtime) => change(bridge.call('api.change', { patch: { openaiRealtime } }))}
            />
          ) : null}
          {combined ? (
            <LockedRow label="Cleanup model" value={`Set by ${usesSmart ? 'Gemini Smart' : 'GPT-Realtime-2.1'}`} />
          ) : (
            <AccentSwitch label="AI Text Cleanup" value={data.cleanup} onChange={(cleanup) => set({ cleanup })} />
          )}
          {!combined && data.cleanup ? (
            <NavRow
              title="Model"
              value={data.cleanupTitle ?? notDownloaded}
              disabled={!prepared}
              onPress={chooseModel}
            />
          ) : null}
        </SettingsCard>
        {usesSmart ? null : (
          <>
            {usesRealtime || data.cleanup ? (
              <>
                {lite ? <LiteNotice disabled={!prepared} onChange={chooseModel} /> : null}
                <View style={[styles.writing, lite && styles.off]}>
                  <SettingsSection title="Format">
                    <SegmentedChoice
                      value={data.format}
                      options={formats}
                      disabled={lite}
                      onChange={(format) => set({ format })}
                    />
                  </SettingsSection>
                  <SettingsSection title="You say">
                    <Txt font={serifItalic('title3')} color={palette.secondary} style={styles.inset}>
                      “{spoken}”
                    </Txt>
                  </SettingsSection>
                  <SettingsSection title="You get">
                    <View style={styles.options}>
                      {writingStyles.map((style) => (
                        <StyleOption
                          key={style}
                          style={style}
                          selected={style === data.style}
                          disabled={lite}
                          onSelect={() => set({ style })}
                        />
                      ))}
                    </View>
                  </SettingsSection>
                </View>
              </>
            ) : null}
          </>
        )}
      </Column>
    </Screen>
  );
}

/** A setting the chosen speech model decides: a lock, and what set it. */
function LockedRow({ label, value }: { label: string; value: string }) {
  return (
    <View style={styles.locked} accessible accessibilityLabel={`${label}, ${value}`}>
      <Txt style={styles.lockedLabel}>{label}</Txt>
      <View style={styles.lockedValue}>
        <Icon name="lock-closed" size={15} color={palette.muted} />
        <Txt font={sans('subheadline')} color={palette.muted}>
          {value}
        </Txt>
      </View>
    </View>
  );
}

function LiteNotice({ disabled, onChange }: { disabled: boolean; onChange: () => void }) {
  return (
    <View style={[styles.notice, card()]}>
      <Icon name="info" size={20} />
      <View style={styles.noticeText}>
        <Txt font={sans('subheadline', 'semibold')}>Lite doesn't use writing styles</Txt>
        <CompactButton title="Change model" disabled={disabled} onPress={onChange} style={styles.noticeButton} />
      </View>
    </View>
  );
}

/** One writing style: a radio, its name, and its sample. Drawn like a model card. */
function StyleOption({
  style,
  selected,
  disabled,
  onSelect,
}: {
  style: CleanupStyle;
  selected: boolean;
  disabled: boolean;
  onSelect: () => void;
}) {
  return (
    <ChoiceCard selected={selected}>
      <Press
        feel="plain"
        dim={0.6}
        // The section is already faded as a whole.
        disabledDim={1}
        disabled={disabled}
        onPress={onSelect}
        accessibilityState={{ selected }}
        style={styles.option}
      >
        <View style={styles.optionName}>
          <Radio selected={selected} />
          <Txt font={sans('body', 'semibold')} style={styles.fill}>
            {styleTitles[style]}
          </Txt>
        </View>
        <Txt font={sans('subheadline')} color={palette.secondary} style={styles.sample}>
          {styleSamples[style]}
        </Txt>
      </Press>
    </ChoiceCard>
  );
}

const styles = StyleSheet.create({
  locked: {
    flexDirection: 'row',
    flexWrap: 'wrap',
    alignItems: 'center',
    alignContent: 'center',
    columnGap: 12,
    minHeight: 44,
  },
  lockedLabel: { flexGrow: 1 },
  lockedValue: { flexDirection: 'row', alignItems: 'center', gap: 6 },
  fill: { flex: 1 },
  inset: { paddingHorizontal: 4 },
  writing: { gap: 22 },
  off: { opacity: 0.45 },
  options: { gap: 10 },
  option: { gap: 6, padding: 14 },
  optionName: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  sample: { paddingLeft: 28 },
  notice: { flexDirection: 'row', alignItems: 'flex-start', gap: 12, padding: 16 },
  noticeText: { flex: 1, gap: 4, alignItems: 'flex-start' },
  noticeButton: { marginTop: 8 },
});
