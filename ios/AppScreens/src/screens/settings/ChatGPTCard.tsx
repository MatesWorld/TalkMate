// ChatGPT in the cleanup model picker, and the line that leads to its usage (`ChatGPTCard` and
// `ChatGPTUsageRow` in ChatGPTView.swift). The user signs in on the app's own sheet, in Swift:
// these pages learn only whether the plan is connected, and its models.
import { StyleSheet, View } from 'react-native';

import type { ChatGPT } from '../../../contract/bridge';
import { useBridge } from '../../bridge';
import { palette, sans } from '../../theme';
import { Icon, LinkRow, Press, SettingPicker, Txt } from '../../ui';
import { planAction, planUsagePage, planUsageWords } from './api/words';
import { useChange } from './parts';
import { ProviderChoice } from './ProviderCard';

/**
 * A radio, OpenAI's mark and the name, drawn like a provider card. Not connected, the whole card
 * opens Connect ChatGPT. Chosen, it holds the plan's model and the way to its usage.
 */
export function ChatGPTCard({ plan }: { plan: ChatGPT }) {
  const bridge = useBridge();
  const run = useChange();
  const action = planAction(plan.status);
  const selected = action === null && plan.selected;
  return (
    <ProviderChoice
      icon="openai"
      name="ChatGPT"
      selected={selected}
      action={action}
      disabled={action ? plan.signOut === 'ending' : undefined}
      onPress={() =>
        action ? run(bridge.call('api.connectChatGPT')) : run(bridge.call('api.change', { patch: { chatgpt: true } }))
      }
      footer={<PlanUsage plan={plan} />}
    >
      {plan.models.length > 0 ? (
        <SettingPicker
          label="Model"
          value={plan.model}
          options={plan.models}
          onChange={(id) => run(bridge.call('api.change', { patch: { chatgptModel: id } }))}
        />
      ) : null}
    </ProviderChoice>
  );
}

/**
 * Says whose usage a cleanup counts towards, with the way to see and limit it at OpenAI. Under a
 * card that already names the plan, `bare` leaves only the way there until the limit is reached.
 */
export function PlanUsage({ plan, bare = false }: { plan: Pick<ChatGPT, 'limitReached'>; bare?: boolean }) {
  const bridge = useBridge();
  const run = useChange();
  const manage = () => run(bridge.call('app.openURL', { url: planUsagePage }));
  if (bare && !plan.limitReached) return <LinkRow title="Manage usage" icon="open" onPress={manage} />;
  return (
    // Large text moves the link under the words, where both stay whole.
    <View style={styles.usage}>
      <Txt font={sans('subheadline')} color={plan.limitReached ? palette.warning : palette.muted}>
        {planUsageWords(plan)}
      </Txt>
      <Press feel="plain" dim={0.6} onPress={manage} accessibilityRole="link" style={styles.link}>
        <Txt font={sans('subheadline', 'medium')} color={palette.accent}>
          Manage usage
        </Txt>
        <Icon name="open" size={15} color={palette.accent} />
      </Press>
    </View>
  );
}

const styles = StyleSheet.create({
  usage: {
    flexDirection: 'row',
    flexWrap: 'wrap',
    alignItems: 'center',
    justifyContent: 'space-between',
    columnGap: 12,
    minHeight: 44,
  },
  link: { flexDirection: 'row', alignItems: 'center', gap: 6, minHeight: 44 },
});
