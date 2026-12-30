// The words of Settings › API keys that depend on a value (`APIKeysView.swift`).
import type { API } from '../../../../contract/bridge';

type Provider = API['providers'][number];
type Plan = NonNullable<API['chatgpt']>;

/** Where the user sees and limits what TalkMate uses of their ChatGPT plan. */
export const planUsagePage = 'https://chatgpt.com/settings/usage';

/** What a saved key is used for now. Gemini Smart and GPT-Realtime-2.1 do both jobs, so no other key is in use. */
export function keyUse(choice: API['choice'], provider: Provider['id']): string {
  if (choice.usesSmart) return provider === 'gemini' ? 'Used for speech and cleanup' : 'Not in use';
  if (choice.usesRealtime) return provider === 'openai' ? 'Used for speech and cleanup' : 'Not in use';
  const uses = (['speech', 'cleanup'] as const).filter((kind) => choice[kind] === provider);
  return uses.length === 0 ? 'Not in use' : `Used for ${uses.join(' and ')}`;
}

/** The line under a provider's name: what its saved key does, or what a key would be for. */
export function keyLine(
  api: Pick<API, 'choice'> & { saved: readonly Provider['id'][] },
  provider: Pick<Provider, 'id' | 'transcribes'>,
): string {
  if (api.saved.includes(provider.id)) return `Key saved · ${keyUse(api.choice, provider.id)}`;
  return provider.transcribes ? 'Speech and cleanup' : 'Cleanup';
}

/** What a ChatGPT plan that is not connected offers to do, or null for one that is. */
export function planAction(status: Plan['status']): { title: string; label: string } | null {
  if (status === 'connected') return null;
  return status === 'signInAgain'
    ? { title: 'Sign in again', label: 'Sign in to ChatGPT again' }
    : { title: 'Connect', label: 'Connect ChatGPT' };
}

/** The line under ChatGPT: who is connected and whether the plan cleans up. Combined speech models clean up by themselves. */
export function planLine(api: {
  choice: Pick<API['choice'], 'usesSmart' | 'usesRealtime'>;
  chatgpt: Pick<Plan, 'status' | 'signOut' | 'account' | 'selected'>;
}): string {
  const plan = api.chatgpt;
  if (plan.signOut === 'ending') return 'Disconnecting…';
  if (plan.status === 'notConnected') return 'AI Text Cleanup with the plan you already have';
  if (plan.status === 'signInAgain') return 'Sign in again to keep using your plan';
  const who = plan.account ? `Connected as ${plan.account}` : 'Connected';
  return `${who} · ${plan.selected && !api.choice.usesSmart && !api.choice.usesRealtime ? 'Used for cleanup' : 'Not in use'}`;
}

/**
 * Said when this device signed out but OpenAI did not confirm it. The user ends the connection
 * in ChatGPT's own settings, which `planUsagePage` opens.
 */
export const planSignOutNote = (device: string) =>
  `TalkMate signed out on this ${device}, but couldn’t confirm it with OpenAI. To be sure, disconnect TalkMate in ChatGPT’s settings.`;

/** What stands beside Manage usage. */
export const planUsageWords = (plan: Pick<Plan, 'limitReached'>) =>
  plan.limitReached ? 'Usage limit reached' : 'Using ChatGPT plan';

/** Cost and privacy, a paragraph each. A build that offers the ChatGPT plan says what it sends and keeps. */
export function costAndPrivacy(device: string, plan: boolean): string[] {
  return [
    'Speech sends audio (and for OpenAI, your saved vocabulary as spelling hints; GPT-Realtime-2.1 also sends text around the cursor and your writing style to clean up in one step). Cleanup sends text. Each provider bills your API account and applies its own data policy.',
    'Retry and Re-transcribe can incur new charges. Automatic recovery of unfinished recordings uses no API credits.',
    `TalkMate keeps each key in this ${device}’s Keychain and sends it only to its provider.`,
    `If a request fails, this ${device} uses its own models. TalkMate never switches to another paid provider.`,
    ...(plan
      ? [
          'A connected ChatGPT plan is used for AI Text Cleanup only. It sends the text of a dictation, the text around the cursor, and your vocabulary, shortcuts and writing style to OpenAI under your ChatGPT account. Recordings are never sent to ChatGPT. Cleanup counts towards your plan’s usage, and OpenAI’s data policy applies.',
          `TalkMate keeps the ChatGPT sign-in in this ${device}’s Keychain and sends it only to OpenAI. Disconnecting removes it from this ${device} and asks OpenAI to end it. TalkMate then keeps only the IDs OpenAI gave this connection, to connect the same account again.`,
        ]
      : []),
  ];
}
