// Settings › About: version, licence, support and notices (`AboutView` in
// SettingsView.swift, `NoticesView` in TalkMateApp.swift).
import { useRef, useState } from 'react';
import { AccessibilityInfo, Alert, Pressable, StyleSheet, View } from 'react-native';

import { canCoverUndo, useBridge, useSnapshot } from '../../bridge';
import { useNav } from '../../nav';
import { palette, sans } from '../../theme';
import { canFollowPreview, createTapCounter, followPreview, leavePreview, updateChannel } from '../../updates';
import { LinkRow, LoadState, Screen, SettingsCard, Txt, Wordmark } from '../../ui';
import { Column, useChange } from './parts';
import type { SettingsRoutes } from './routes';
import { noticeTitle } from './words';

/** `LogoBars.shape`: short, tall, tallest, tall, short. */
const bars = [0.35, 0.7, 1, 0.7, 0.35];

const licenceTitle = 'Community Licence';

export function About() {
  const nav = useNav<SettingsRoutes>();
  const bridge = useBridge();
  const change = useChange();
  const about = useSnapshot('about.get');
  // Seven quick taps on the version ask for a tester's code and follow preview updates with it.
  // Seven more go back to production.
  const tapped = useRef(createTapCounter()).current;
  const [channel, setChannel] = useState(updateChannel);
  const [switched, setSwitched] = useState(false);
  if (!about.data) return <LoadState of={[about]} />;

  const show = (next: typeof channel) => {
    if (next === channel) return;
    setChannel(next);
    setSwitched(true);
    AccessibilityInfo.announceForAccessibility(channelLine(next));
  };
  const onVersionTap = async () => {
    if (!tapped()) return;
    if (channel === 'preview') return show(leavePreview());
    // Only TalkMate's own release can follow preview. In any other build nothing is asked or said.
    if (!canFollowPreview() || !(await canCoverUndo(bridge))) return;
    Alert.prompt(
      'Preview updates',
      'Enter your preview code.',
      [
        { text: 'Cancel', style: 'cancel' },
        { text: 'Turn on', onPress: (code?: string) => show(followPreview(code ?? '')) },
      ],
      'secure-text',
    );
  };
  const { version, policyURL } = about.data;
  return (
    <Screen>
      <Column gap={24} top={0}>
        <View style={styles.top} accessible accessibilityLabel={`TalkMate, ${version}`}>
          <View style={styles.logo}>
            <View style={styles.bars}>
              {bars.map((height, index) => (
                <View key={index} style={[styles.bar, { height: 32 * height }]} />
              ))}
            </View>
          </View>
          <Wordmark />
          {/* It looks and reads as plain text: the taps are for those who know. */}
          <Pressable accessible={false} onPress={onVersionTap} hitSlop={12}>
            <Txt font={sans('footnote')} color={palette.muted}>
              {version}
            </Txt>
          </Pressable>
        </View>
        {/* Preview stays said while it is asked for. Production is said only after going back to it. */}
        {channel === 'preview' || switched ? (
          <Txt font={sans('footnote')} color={palette.muted} align="center" accessibilityRole="text">
            {channelLine(channel)}
          </Txt>
        ) : null}
        <Txt font={sans('footnote')} color={palette.muted} align="center">
          Free for personal use and for work in organisations of any size.
        </Txt>
        <SettingsCard>
          <LinkRow title={licenceTitle} icon="chevron-right" onPress={() => nav.open('notice', { name: licenceTitle })} />
          <LinkRow
            title="Contact support"
            icon="open"
            onPress={() => change(bridge.call('app.openURL', { url: 'https://gettalkmate.com/support' }))}
          />
          <LinkRow
            title="Privacy policy"
            icon="open"
            onPress={() => change(bridge.call('app.openURL', { url: policyURL }))}
          />
          <LinkRow title="Acknowledgements" icon="chevron-right" onPress={() => nav.open('notices')} />
        </SettingsCard>
      </Column>
    </Screen>
  );
}

// The website checks the code, and the app is not told the answer. So preview is never said to be on.
const channelLine = (channel: ReturnType<typeof updateChannel>) =>
  channel === 'preview'
    ? 'Preview updates requested. A code that isn’t valid gets regular updates.'
    : 'Preview updates are off';

const credits =
  'TalkMate uses MiniDictate 01 by MiniDictate contributors (a fine-tune of S1-mini by Superwhisper), S1-mini by Superwhisper, Emberon-2 by Promethic Labs (a fine-tune of LFM2.5-350M by Liquid AI), Fluid Speech Pro by FluidVoice (built on NVIDIA Parakeet TDT 0.6B v3 and Moondream Parakeet Ultra), Cohere Transcribe 2 and Cohere Transcribe 2 Nano by Cohere Labs, FluidAudio, and llama.cpp.';

/** About › Acknowledgements: whose work TalkMate uses, and each notice that ships with it. */
export function Notices() {
  const nav = useNav<SettingsRoutes>();
  const about = useSnapshot('about.get');
  if (!about.data) return <LoadState of={[about]} />;
  return (
    <Screen>
      <Column gap={24}>
        <SettingsCard>
          <Txt style={styles.credits}>{credits}</Txt>
          {about.data.notices.map((name) => (
            <LinkRow
              key={name}
              title={noticeTitle(name)}
              icon="chevron-right"
              onPress={() => nav.open('notice', { name })}
            />
          ))}
        </SettingsCard>
      </Column>
    </Screen>
  );
}

/** One notice, whole, with text that can be selected. */
export function Notice({ name }: { name: string }) {
  const notice = useSnapshot('about.notice', { params: { name } });
  if (!notice.data) return <LoadState of={[notice]} />;
  return (
    <Screen>
      <Txt font={sans('footnote')} selectable style={styles.notice}>
        {notice.data.text}
      </Txt>
    </Screen>
  );
}

const styles = StyleSheet.create({
  top: { alignItems: 'center', gap: 6, paddingTop: 16 },
  logo: {
    width: 84,
    height: 84,
    marginBottom: 8,
    alignItems: 'center',
    justifyContent: 'center',
    backgroundColor: palette.ink,
    borderRadius: 20,
    borderCurve: 'continuous',
    borderWidth: 1,
    borderColor: palette.border,
  },
  // Five bars and the four gaps between them, each a ninth of the width.
  bars: { flexDirection: 'row', alignItems: 'center', width: 40, height: 32, gap: 40 / 9 },
  bar: { width: 40 / 9, borderRadius: 40 / 18, backgroundColor: palette.onInk },
  credits: { paddingVertical: 5 },
  notice: { paddingTop: 16, paddingBottom: 16 },
});
