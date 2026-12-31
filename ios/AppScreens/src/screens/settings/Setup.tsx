// Finish setup, and the steps that turn on the keyboard (`FinishSetupView`,
// `KeyboardSetupView` and `KeyboardSetupSteps` in SettingsView.swift).
import { StyleSheet, View } from 'react-native';

import type { Dictation } from '../../../contract/bridge';
import { useBridge, useSnapshot } from '../../bridge';
import { useNav } from '../../nav';
import { palette, sans } from '../../theme';
import {
  AttentionCard,
  CompactButton,
  LoadState,
  PrimaryButton,
  ProgressBar,
  Screen,
  Sheet,
  SettingsCard,
  Txt,
} from '../../ui';
import { Column, ReadyRow, useChange } from './parts';
import type { SettingsRoutes } from './routes';
import { downloadProblem } from './words';

/** Settings › Finish setup: a card for each thing TalkMate still needs, gone once it is done. */
export function FinishSetup() {
  const nav = useNav<SettingsRoutes>();
  const dictation = useSnapshot('dictation.get', { changed: 'dictation.changed' });
  if (!dictation.data) return <LoadState of={[dictation]} />;
  const { needsModels, keyboardSetUp } = dictation.data;
  return (
    <Screen>
      <Column gap={10}>
        {needsModels ? <ModelDownloadCard dictation={dictation.data} /> : null}
        {keyboardSetUp ? null : (
          <AttentionCard icon="keyboard" action={<CompactButton title="Set up" onPress={() => nav.open('keyboard')} />}>
            <Txt font={sans('subheadline', 'semibold')}>Finish keyboard setup</Txt>
          </AttentionCard>
        )}
        {!needsModels && keyboardSetUp ? (
          <SettingsCard>
            <ReadyRow text="TalkMate is ready" />
          </SettingsCard>
        ) : null}
      </Column>
    </Screen>
  );
}

/** Speech and cleanup models to download, the download's progress, or why it failed. */
function ModelDownloadCard({ dictation }: { dictation: Dictation }) {
  const bridge = useBridge();
  const change = useChange();
  const { progress, downloadSize } = dictation;
  const problem = downloadProblem(dictation);
  return (
    <AttentionCard
      icon="arrow-download"
      action={
        progress !== null ? (
          <CompactButton title="Cancel" quiet onPress={() => change(bridge.call('dictation.cancelDownload'))} />
        ) : (
          <CompactButton title="Download" onPress={() => change(bridge.call('dictation.downloadModels'))} />
        )
      }
    >
      {progress !== null ? (
        <>
          <Txt font={sans('subheadline', 'semibold')}>Downloading models</Txt>
          <View style={styles.progress}>
            <ProgressBar value={progress} label="Downloading models" />
          </View>
        </>
      ) : (
        <>
          <Txt font={sans('subheadline', 'semibold')}>Download models</Txt>
          {downloadSize ? (
            <Txt font={sans('footnote')} color={palette.muted}>
              {downloadSize}
            </Txt>
          ) : null}
        </>
      )}
      {/* Download and installation errors. */}
      {problem ? (
        <Txt font={sans('footnote')} color={palette.error}>
          {problem}
        </Txt>
      ) : null}
    </AttentionCard>
  );
}

/** How to add the keyboard and allow Full Access. Home opens it as a sheet, on the sheet's own background. */
export function KeyboardSetup({ inSheet = false }: { inSheet?: boolean }) {
  const Body = inSheet ? Sheet : Screen;
  const keyboard = useSnapshot('keyboard.get', { changed: 'keyboard.changed' });
  if (!keyboard.data) return <LoadState of={[keyboard]} />;
  return (
    <Body>
      <Column gap={16} top={inSheet ? 0 : 8}>
        {keyboard.data.setUp ? (
          <SettingsCard>
            <ReadyRow text="The TalkMate keyboard is ready" />
          </SettingsCard>
        ) : null}
        <KeyboardSetupSteps />
      </Column>
    </Body>
  );
}

/** The three steps iOS asks for, only possible in Settings, and the button that opens it there. */
export function KeyboardSetupSteps() {
  const bridge = useBridge();
  const change = useChange();
  return (
    <View style={styles.steps}>
      {/* "Open Settings" goes to TalkMate's own page in Settings, where its keyboard is turned on. */}
      <SettingsCard>
        <Step number={1} text="Tap Open Settings" />
        <Step number={2} text="Tap Keyboards" />
        <Step number={3} text="Turn on TalkMate and Allow Full Access" />
      </SettingsCard>
      <PrimaryButton title="Open Settings" wide onPress={() => change(bridge.call('app.openSystemSettings'))} />
    </View>
  );
}

function Step({ number, text }: { number: number; text: string }) {
  return (
    <View style={styles.step}>
      <View style={styles.number}>
        <Txt font={sans('footnote', 'bold')} color={palette.accent} tabular>
          {number}
        </Txt>
      </View>
      <Txt style={styles.fill}>{text}</Txt>
    </View>
  );
}

const styles = StyleSheet.create({
  fill: { flex: 1 },
  progress: { paddingTop: 6 },
  steps: { gap: 16 },
  number: { minWidth: 10 },
  step: { flexDirection: 'row', alignItems: 'baseline', gap: 12 },
});
