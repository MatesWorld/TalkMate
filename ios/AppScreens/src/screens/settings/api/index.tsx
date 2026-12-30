// Settings › API keys: adds and removes the user's own keys for OpenAI, Gemini and Claude, and
// says what uses each (`APIKeysView.swift`). A key is typed, pasted and checked on the app's own
// page, in Swift: these pages learn only that a provider has one. A build that offers it also
// connects and disconnects the user's ChatGPT plan here, signed in to on a Swift sheet.
import { StyleSheet, View } from 'react-native';

import type { API } from '../../../../contract/bridge';
import { useBridge, useSnapshot } from '../../../bridge';
import { useNav } from '../../../nav';
import { corner, palette, sans } from '../../../theme';
import { CompactButton, Icon, LinkRow, LoadState, Press, Screen, SettingsCard, Txt } from '../../../ui';
import { PlanUsage } from '../ChatGPTCard';
import { confirm, useDevice } from '../shared';
import { Column, Footnote, useChange } from '../parts';
import type { SettingsRoutes } from '../routes';
import { costAndPrivacy, keyLine, planAction, planLine, planSignOutNote, planUsagePage } from './words';

// One provider in a model picker, and Gemini's Smart or Verbatim.
export { GeminiModePicker, ProviderCard } from '../ProviderCard';

type Provider = API['providers'][number];

export function APIKeys() {
  const nav = useNav<SettingsRoutes>();
  const bridge = useBridge();
  const api = useSnapshot('api.get', { changed: 'api.changed' });
  const { hello, device } = useDevice();
  const change = useChange();

  if (!api.data || !hello.data) return <LoadState of={[api, hello]} />;
  const { saved, computer, lastFailure, providers, chatgpt } = api.data;
  const connect = chatgpt ? planAction(chatgpt.status) : null;

  const disconnect = async () => {
    const yes = await confirm(bridge, {
      title: 'Disconnect ChatGPT?',
      message: `AI Text Cleanup goes back to this ${device}’s own model. Your dictations, notes, keys and sync stay as they are.`,
      action: 'Disconnect',
    });
    if (yes) change(bridge.call('api.disconnectChatGPT'));
  };

  const remove = async (provider: Provider) => {
    const yes = await confirm(bridge, {
      title: `Remove the ${provider.name} key?`,
      message: `Anything that used it goes back to this ${device}’s own models.`,
      action: 'Remove key',
    });
    if (yes) change(bridge.call('api.removeKey', { provider: provider.id }));
  };

  return (
    <Screen>
      <Column gap={16}>
        <Footnote text="Choose what uses a saved key in Speech model and in AI Text Cleanup." />
        {chatgpt ? (
          <View style={styles.plan}>
            <SettingsCard title="ChatGPT plan">
              <View style={styles.key}>
                <View style={styles.name}>
                  <Txt>ChatGPT</Txt>
                  <Txt font={sans('footnote')} color={palette.muted}>
                    {planLine({ choice: api.data.choice, chatgpt })}
                  </Txt>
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
              {chatgpt.status === 'connected' ? <PlanUsage plan={chatgpt} /> : null}
            </SettingsCard>
            {chatgpt.status === 'signInAgain' ? (
              <Press feel="plain" dim={0.6} onPress={() => void disconnect()} style={styles.forget}>
                <Txt font={sans('footnote', 'medium')} color={palette.error}>
                  Disconnect ChatGPT
                </Txt>
              </Press>
            ) : null}
            {chatgpt.lastFailure && !chatgpt.limitReached ? (
              <Footnote text={`Last request: ${chatgpt.lastFailure}`} />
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
        <SettingsCard title="Keys">
          {providers.map((provider) => (
            <View key={provider.id} style={styles.key}>
              <View style={styles.name}>
                <Txt>{provider.name}</Txt>
                <Txt font={sans('footnote')} color={palette.muted}>
                  {keyLine(api.data!, provider)}
                </Txt>
              </View>
              {saved.includes(provider.id) ? (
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
          ))}
        </SettingsCard>
        {computer ? (
          <Footnote
            text={`While Use computer is on and ${computer} answers, it chooses the models. Your keys are used only when it does not.`}
          />
        ) : null}
        {lastFailure ? <Footnote text={`Last request: ${lastFailure}`} /> : null}
        <SettingsCard>
          <LinkRow title="Cost and privacy" icon="chevron-right" onPress={() => nav.open('cost')} />
        </SettingsCard>
      </Column>
    </Screen>
  );
}

/**
 * Settings › API keys › Cost and privacy: what a key costs, what it sends and where it is kept,
 * and the same for the ChatGPT plan in a build that offers it.
 */
export function CostAndPrivacy() {
  const { hello, device } = useDevice();
  const api = useSnapshot('api.get', { changed: 'api.changed' });
  if (!hello.data || !api.data) return <LoadState of={[hello, api]} />;
  const paragraphs = costAndPrivacy(device, api.data.chatgpt !== null);
  return (
    <Screen>
      <Column gap={16}>
        {paragraphs.map((paragraph) => (
          <Txt key={paragraph} font={sans('subheadline')} color={palette.secondary} style={styles.paragraph}>
            {paragraph}
          </Txt>
        ))}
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
  key: { flexDirection: 'row', alignItems: 'center', gap: 12 },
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
  // The page's own 20pt margin, where `Screen` leaves 16.
  paragraph: { paddingHorizontal: 4 },
});
