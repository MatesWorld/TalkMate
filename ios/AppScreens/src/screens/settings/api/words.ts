// The words of Settings › Your AI that depend on a value (`APIKeysView.swift`).
import type { API } from '../../../../contract/bridge';

type Provider = API['providers'][number];
type Plan = NonNullable<API['chatgpt']>;

/** Where the user sees and limits what TalkMate uses of their ChatGPT plan. */
export const planUsagePage = 'https://chatgpt.com/settings/usage';

/** Only the active speech provider cleans when transcription includes cleanup. */
export function keyUse(choice: API['choice'], provider: Provider['id']): string {
  const speech = choice.speech === provider;
  const cleanup = choice.usesSmart || choice.usesRealtime ? speech : choice.cleanup === provider;
  if (choice.writing === provider) {
    if (speech && cleanup) return 'Speech, cleanup and writing';
    if (speech) return 'Speech and writing';
    return cleanup ? 'Cleanup and writing' : 'Writing';
  }
  if (speech && cleanup) return 'Used for speech and cleanup';
  if (speech) return 'Used for speech';
  return cleanup ? 'Used for cleanup' : 'Not in use';
}

/** What a ChatGPT plan that is not connected offers to do, or null for one that is. */
export function planAction(status: Plan['status']): { title: string; label: string } | null {
  if (status === 'connected') return null;
  return status === 'signInAgain'
    ? { title: 'Sign in again', label: 'Sign in to ChatGPT again' }
    : { title: 'Connect', label: 'Connect ChatGPT' };
}

/** The line under ChatGPT: who is connected, or what the connection waits for. */
export function planLine(plan: Pick<Plan, 'status' | 'signOut' | 'account'>): string | null {
  if (plan.signOut === 'ending') return 'Disconnecting…';
  if (plan.status === 'notConnected') return null;
  if (plan.status === 'signInAgain') return 'Sign in again to keep using your subscription';
  return plan.account ? `Connected as ${plan.account}` : 'Connected';
}

/**
 * Said when this device signed out but OpenAI did not confirm it. The user ends the connection
 * in ChatGPT's own settings, which `planUsagePage` opens.
 */
export const planSignOutNote = (device: string) =>
  `TalkMate signed out on this ${device}, but couldn’t confirm it with OpenAI. To be sure, disconnect TalkMate in ChatGPT’s settings.`;

/** What stands beside Manage usage, by the name OpenAI's guidelines use there. */
export const planUsageWords = (plan: Pick<Plan, 'limitReached'>) =>
  plan.limitReached ? 'Usage limit reached' : 'ChatGPT plan';
