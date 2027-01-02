// Settings › Your AI: adds and removes the user's own keys for OpenAI, Gemini and Claude, and
// says what uses each (`APIKeysView.swift`). A key is typed, pasted and checked on the app's own
// page, in Swift: these pages learn only that a provider has one. A build that offers it also
// connects and disconnects the user's ChatGPT plan here, signed in to on a Swift sheet.
import { StyleSheet, View } from 'react-native';

import type { API } from '../../../../contract/bridge';
import { useBridge, useSnapshot } from '../../../bridge';
import { corner, palette, sans, useTextSize } from '../../../theme';
import { CompactButton, Icon, LoadState, Press, Screen, SettingsCard, Txt } from '../../../ui';
import { PlanUsage } from '../ChatGPTCard';
import { confirm, useDevice } from '../shared';
import { Column, Footnote, useChange } from '../parts';
import { keyUse, planAction, planLine, planSignOutNote, planUsagePage } from './words';

type Provider = API['providers'][number];

export function APIKeys() {
  const bridge = useBridge();
  const api = useSnapshot('api.get', { changed: 'api.changed' });
  const { hello, device } = useDevice();
  const change = useChange();
  const large = useTextSize().accessibility;

  if (!api.data || !hello.data) return <LoadState of={[api, hello]} />;
  const { choice, saved, lastFailure, providers, chatgpt } = api.data;
  const connect = chatgpt ? planAction(chatgpt.status) : null;
  const plan = chatgpt ? planLine(chatgpt) : null;

  const disconnect = async () => {
    const yes = await confirm(bridge, { title: 'Disconnect ChatGPT?', action: 'Disconnect' });
    if (yes) change(bridge.call('api.disconnectChatGPT'));
  };

  const remove = async (provider: Provider) => {
    const yes = await confirm(bridge, { title: `Remove the ${provider.name} key?`, action: 'Remove key' });
    if (yes) change(bridge.call('api.removeKey', { provider: provider.id }));
  };

  return (
    <Screen>
      <Column gap={16}>
        {chatgpt ? (
          <View style={styles.plan}>
            <SettingsCard title="ChatGPT subscription">
              <View style={[styles.key, large && styles.keyLarge]}>
                <View style={large ? styles.nameLarge : styles.name}>
                  <Txt>ChatGPT</Txt>
                  {plan ? (
                    <Txt font={sans('footnote')} color={palette.muted}>
                      {plan}
                    </Txt>
                  ) : null}
                </View>
                {/* No sign-in starts while a disconnect is finishing. */}
                {chatgpt.signOut === 'ending' ? null : connect ? (
                  <CompactButton
                    title={connect.title}
                    quiet
                    accessibilityLabel={connect.label}
                    onPress={() => change(bridge.call('api.connectChatGPT'))}
                  />
                ) : (
                  <Press
                    feel="plain"
                    dim={0.8}
                    hitSlop={{ top: 6, bottom: 6 }}
                    onPress={() => void disconnect()}
                    accessibilityLabel="Disconnect ChatGPT"
                    style={styles.remove}
                  >
                    <Txt font={sans('footnote', 'medium')} color={palette.error}>
                      Disconnect
                    </Txt>
                  </Press>
                )}
              </View>
              {chatgpt.status === 'connected' ? <PlanUsage plan={chatgpt} bare /> : null}
            </SettingsCard>
            {chatgpt.status === 'signInAgain' ? (
              <Press feel="plain" dim={0.6} onPress={() => void disconnect()} style={styles.forget}>
                <Txt font={sans('footnote', 'medium')} color={palette.error}>
                  Disconnect ChatGPT
                </Txt>
              </Press>
            ) : null}
            {chatgpt.lastFailure && !chatgpt.limitReached ? (
              <Footnote text={`Last request: ${chatgpt.lastFailure}`} error />
            ) : null}
            {chatgpt.signOut === 'unconfirmed' ? (
              <View>
                <Footnote text={planSignOutNote(device)} />
                <View style={styles.actions}>
                  <Press
                    feel="plain"
                    dim={0.6}
                    onPress={() => change(bridge.call('app.openURL', { url: planUsagePage }))}
                    accessibilityRole="link"
                    style={styles.action}
                  >
                    <Txt font={sans('footnote', 'medium')} color={palette.accent}>
                      Open ChatGPT settings
                    </Txt>
                    <Icon name="open" size={13} color={palette.accent} />
                  </Press>
                  <Press
                    feel="plain"
                    dim={0.6}
                    onPress={() => change(bridge.call('api.dismissChatGPTSignOut'))}
                    style={styles.action}
                  >
                    <Txt font={sans('footnote', 'medium')} color={palette.muted}>
                      Dismiss
                    </Txt>
                  </Press>
                </View>
              </View>
            ) : null}
          </View>
        ) : null}
        <SettingsCard title="API keys">
          {providers.map((provider) => {
            const use = saved.includes(provider.id) ? keyUse(choice, provider.id) : null;
            return (
              <View key={provider.id} style={[styles.key, large && styles.keyLarge]}>
                <View style={large ? styles.nameLarge : styles.name}>
                  <Txt>{provider.name}</Txt>
                  {use ? (
                    <Txt font={sans('footnote')} color={palette.muted}>
                      {use}
                    </Txt>
                  ) : null}
                </View>
                {use ? (
                  // A finger-sized target that leaves the card's height alone.
                  <Press
                    feel="plain"
                    dim={0.8}
                    hitSlop={{ top: 6, bottom: 6 }}
                    onPress={() => void remove(provider)}
                    accessibilityLabel={`Remove ${provider.name} key`}
                    style={styles.remove}
                  >
                    <Txt font={sans('footnote', 'medium')} color={palette.error}>
                      Remove
                    </Txt>
                  </Press>
                ) : (
                  <CompactButton
                    title="Add"
                    quiet
                    accessibilityLabel={`Add ${provider.name} key`}
                    onPress={() => change(bridge.call('api.addKey', { provider: provider.id, use: null }))}
                  />
                )}
              </View>
            );
          })}
        </SettingsCard>
        {lastFailure ? <Footnote text={`Last request: ${lastFailure}`} error /> : null}
      </Column>
    </Screen>
  );
}

const styles = StyleSheet.create({
  plan: { gap: 8 },
  // A finger-sized line under the card, in line with the cards' text.
  forget: { alignSelf: 'flex-start', minHeight: 44, paddingHorizontal: 4, justifyContent: 'center' },
  // What an unconfirmed disconnect offers, each a finger-sized line under its words.
  actions: { flexDirection: 'row', flexWrap: 'wrap', columnGap: 20, paddingHorizontal: 4 },
  action: { flexDirection: 'row', alignItems: 'center', gap: 6, minHeight: 44 },
  key: { flexDirection: 'row', alignItems: 'center', gap: 12, minHeight: 50, paddingVertical: 6 },
  // Accessibility text sizes put the button under the words.
  keyLarge: { flexDirection: 'column', alignItems: 'flex-start' },
  nameLarge: { alignSelf: 'stretch', gap: 2 },
  name: { flex: 1, gap: 2 },
  // `CompactButton`'s quiet face, with its word in red.
  remove: {
    flexShrink: 0,
    minHeight: 32,
    paddingHorizontal: 14,
    justifyContent: 'center',
    backgroundColor: palette.tile,
    borderRadius: corner.control,
    borderCurve: 'continuous',
  },
});
