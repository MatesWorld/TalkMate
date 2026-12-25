// Settings: a short overview, where each row says what is set now and opens the page that
// changes it. While setup is unfinished, a banner on top opens what is left.
import { StyleSheet, View } from 'react-native';

import { useSnapshot } from '../../bridge';
import { useNav } from '../../nav';
import { card, corner, palette, sans, wash } from '../../theme';
import { Icon, LoadState, NavRow, PageTitle, Press, Screen, SettingsCard, Txt } from '../../ui';
import type { SettingsRoutes } from './routes';
import { cleanupSummary, computerSummary, devicesSummary, savedKeysSummary, stepsLeftText } from './words';

export function Overview() {
  const nav = useNav<SettingsRoutes>();
  const settings = useSnapshot('settings.get', { changed: 'settings.changed' });
  const dictation = useSnapshot('dictation.get', { changed: 'dictation.changed' });
  const about = useSnapshot('about.get');
  if (!settings.data || !dictation.data) return <LoadState of={[settings, dictation]} />;

  const { stepsLeft } = settings.data;
  const keyboardReady = dictation.data.keyboardSetUp;
  return (
    <Screen gap={22}>
      {/* 16pt to the first card, as on the other pages. */}
      <View style={styles.title}>
        <PageTitle title="Settings" />
      </View>
      {stepsLeft > 0 ? <FinishSetupBanner stepsLeft={stepsLeft} onPress={() => nav.open('setup')} /> : null}
      <SettingsCard>
        <NavRow icon="mic" title="Dictation" value={settings.data.speechTitle} onPress={() => nav.open('dictation')} />
        <NavRow
          icon="sparkle"
          title="AI Text Cleanup"
          value={cleanupSummary(settings.data)}
          onPress={() => nav.open('cleanup')}
        />
        <NavRow
          icon="keyboard"
          title="Keyboard"
          value={keyboardReady ? 'Ready' : 'Not set up'}
          warning={!keyboardReady}
          onPress={() => nav.open('keyboard')}
        />
      </SettingsCard>
      <SettingsCard>
        <NavRow
          icon="laptop"
          title="Computer"
          value={computerSummary(settings.data.computer)}
          onPress={() => nav.open('computer')}
        />
        <NavRow
          icon="devices"
          title="Devices"
          value={devicesSummary(settings.data.devices)}
          onPress={() => nav.open('devices')}
        />
        <NavRow
          icon="lock-closed"
          title="API keys"
          value={savedKeysSummary(settings.data.savedKeys)}
          onPress={() => nav.open('apiKeys')}
        />
        <NavRow
          icon="histogram"
          title="Usage"
          value="Cloud transcription and cleanup"
          onPress={() => nav.open('usage')}
        />
        {/* The version is not among the surface's first values: its line keeps its place until it arrives. */}
        <NavRow
          icon="info"
          title="About"
          value={about.data ? `Version ${about.data.version}` : ' '}
          onPress={() => nav.open('about')}
        />
      </SettingsCard>
    </Screen>
  );
}

/** Opens Finish setup, and says how much of it is left. */
function FinishSetupBanner({ stepsLeft, onPress }: { stepsLeft: number; onPress: () => void }) {
  const quiet = wash('onInk', 0.72);
  return (
    <Press feel="plain" dim={0.6} onPress={onPress} style={[styles.banner, card(corner.banner, palette.ink)]}>
      <View style={styles.text}>
        <Txt font={sans('subheadline', 'medium')} color={palette.onInk}>
          Finish setup
        </Txt>
        <Txt font={sans('footnote')} color={quiet}>
          {stepsLeftText(stepsLeft)}
        </Txt>
      </View>
      <Icon name="chevron-right" size={15} color={quiet} />
    </Press>
  );
}

const styles = StyleSheet.create({
  title: { marginBottom: -6 },
  text: { flex: 1, gap: 2 },
  banner: { flexDirection: 'row', alignItems: 'center', gap: 12, paddingHorizontal: 16, paddingVertical: 12 },
});
