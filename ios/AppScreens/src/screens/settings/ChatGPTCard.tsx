// ChatGPT in the cleanup model picker, and the line that leads to its usage (`ChatGPTCard` and
// `ChatGPTUsageRow` in ChatGPTView.swift). The user signs in on the app's own sheet, in Swift:
// these pages learn only whether the plan is connected, and its models.
import { StyleSheet, View } from 'react-native';

import type { ChatGPT } from '../../../contract/bridge';
import { useBridge } from '../../bridge';
import { palette, sans } from '../../theme';
import { CompactButtonFace, Divider, Icon, Press, SettingPicker, Txt } from '../../ui';
import { planAction, planUsagePage, planUsageWords } from './api/words';
import { ChoiceCard, Radio, useChange } from './parts';

/**
 * A radio, OpenAI's mark and the name, drawn like a provider card. Not connected, the whole card
 * opens Connect ChatGPT. Chosen, it holds the plan's model and the way to its usage.
 */
export function ChatGPTCard({ plan }: { plan: ChatGPT }) {
  const bridge = useBridge();
  const run = useChange();
  const action = planAction(plan.status);
  const selected = action === null && plan.selected;
  const name = (
    <View style={styles.name}>
      <Radio selected={selected} />
      <Icon name="openai" size={20} />
      <Txt font={sans('body', 'semibold')}>ChatGPT</Txt>
    </View>
  );
  return (
    <ChoiceCard selected={selected}>
      {action === null ? (
        <Press
          feel="plain"
          dim={0.6}
          onPress={() => run(bridge.call('api.change', { patch: { chatgpt: true } }))}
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
          onPress={() => run(bridge.call('api.connectChatGPT'))}
          // No sign-in starts while a disconnect is finishing.
          disabled={plan.signOut === 'ending'}
          accessibilityLabel={action.label}
          style={[styles.row, styles.wraps]}
        >
          {name}
          <CompactButtonFace title={action.title} quiet />
        </Press>
      )}
      {selected ? (
        <View style={styles.settings}>
          <Divider />
          {plan.models.length > 0 ? (
            <>
              <View style={styles.setting}>
                <SettingPicker
                  label="Model"
                  value={plan.model}
                  options={plan.models}
                  onChange={(id) => run(bridge.call('api.change', { patch: { chatgptModel: id } }))}
                />
              </View>
              <Divider />
            </>
          ) : null}
          <PlanUsage plan={plan} />
        </View>
      ) : null}
    </ChoiceCard>
  );
}

/** Says whose usage a cleanup counts towards, with the way to see and limit it at OpenAI. */
export function PlanUsage({ plan }: { plan: Pick<ChatGPT, 'limitReached'> }) {
  const bridge = useBridge();
  const run = useChange();
  return (
    // Large text moves the link under the words, where both stay whole.
    <View style={styles.usage}>
      <Txt font={sans('subheadline')} color={plan.limitReached ? palette.warning : palette.muted}>
        {planUsageWords(plan)}
      </Txt>
      <Press
        feel="plain"
        dim={0.6}
        onPress={() => run(bridge.call('app.openURL', { url: planUsagePage }))}
        accessibilityRole="link"
        style={styles.link}
      >
        <Txt font={sans('subheadline', 'medium')} color={palette.accent}>
          Manage usage
        </Txt>
        <Icon name="open" size={15} color={palette.accent} />
      </Press>
    </View>
  );
}

const styles = StyleSheet.create({
  name: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  // As tall with Connect as without.
  row: { flexDirection: 'row', alignItems: 'center', minHeight: 60, padding: 14 },
  wraps: { flexWrap: 'wrap', justifyContent: 'space-between', columnGap: 8, rowGap: 8 },
  settings: { paddingLeft: 42, paddingRight: 14 },
  setting: { minHeight: 56, paddingVertical: 6, justifyContent: 'center' },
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
