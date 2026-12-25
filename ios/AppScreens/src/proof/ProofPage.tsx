// Milestone 0's throwaway page, shown only by a DEBUG launch argument. It proves the pieces a
// real screen needs: a bridge round trip, the app's own font, an icon, a bundled picture, a
// native menu, and that an update replaces what is drawn here. It is deleted when the first
// real screen lands.
import { Button, Host, Menu } from '@expo/ui/swift-ui';
import * as Updates from 'expo-updates';
import { useEffect, useState } from 'react';
import { Image, StyleSheet, Text, View } from 'react-native';
import Svg, { Path } from 'react-native-svg';

import { bridge } from '../bridge';
import { icons } from '../theme/icons';
import { corner, inter, palette } from '../theme/tokens';

/** Set when Scripts/prove-screens.sh exports an update, so each bundle says which one it is. */
const label = process.env.EXPO_PUBLIC_PROOF_LABEL ?? 'embedded';
const started = Date.now();

export function ProofPage() {
  const [version, setVersion] = useState<string | null>(null);
  const [choice, setChoice] = useState('Nothing chosen');

  useEffect(() => {
    let alive = true;
    bridge
      .call('app.hello')
      .then((hello) => {
        if (alive) setVersion(`${hello.appVersion} (${hello.build})`);
      })
      .catch((error: Error) => {
        void bridge.call('app.jsError', { surface: 'proof', message: `app.hello: ${error.message}`, fatal: false });
      });
    void bridge.call('proof.report', {
      label,
      updateId: Updates.updateId,
      embedded: Updates.isEmbeddedLaunch,
      updatesOn: Updates.isEnabled,
      runtime: Updates.runtimeVersion,
    });
    return () => {
      alive = false;
    };
  }, []);

  // Ready once the version from the app is on screen.
  useEffect(() => {
    if (version) void bridge.call('app.ready', { surface: 'proof', ms: Date.now() - started });
  }, [version]);

  return (
    <View style={styles.page}>
      <View style={styles.row}>
        <Svg width={28} height={28} viewBox="0 0 20 20" accessibilityElementsHidden>
          <Path d={icons.bolt} fill={palette.accent} />
        </Svg>
        <Text accessibilityRole="header" dynamicTypeRamp="title1" style={styles.heading}>
          Screens proof
        </Text>
      </View>
      <Text dynamicTypeRamp="body" style={styles.body}>
        TalkMate {version ?? '…'}
      </Text>
      <Text dynamicTypeRamp="footnote" style={styles.note}>
        Bundle: {label}
      </Text>
      <Image source={require('../../assets/proof.jpg')} style={styles.picture} accessibilityIgnoresInvertColors />
      <Host matchContents style={styles.menu}>
        <Menu label="Choose" systemImage="ellipsis.circle">
          <Button label="First" onPress={() => setChoice('First chosen')} />
          <Button label="Second" onPress={() => setChoice('Second chosen')} />
        </Menu>
      </Host>
      <Text dynamicTypeRamp="footnote" style={styles.note}>
        {choice}
      </Text>
    </View>
  );
}

const styles = StyleSheet.create({
  page: { flex: 1, backgroundColor: palette.canvas, paddingHorizontal: 20, paddingTop: 80, gap: 12 },
  row: { flexDirection: 'row', alignItems: 'center', gap: 10 },
  heading: { fontFamily: inter.semibold, fontSize: 28, color: palette.text },
  body: { fontFamily: inter.regular, fontSize: 17, color: palette.text },
  note: { fontFamily: inter.medium, fontSize: 13, color: palette.muted },
  picture: { width: '100%', height: 160, borderRadius: corner.card },
  menu: { alignSelf: 'flex-start' },
});
