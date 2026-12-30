import { expect, test } from 'bun:test';

import type { API } from '../../../../contract/bridge';
import {
  costAndPrivacy,
  keyLine,
  keyUse,
  planAction,
  planLine,
  planSignOutNote,
  planUsagePage,
  planUsageWords,
} from './words';

const choice: API['choice'] = {
  speech: null,
  live: true,
  geminiMode: 'verbatim',
  openaiRealtime: false,
  cleanup: null,
  cleanupModels: {},
  usesSmart: false,
  usesRealtime: false,
};
const openai = { id: 'openai', name: 'OpenAI', transcribes: true, cleanupModels: [] } as const;
const claude = { id: 'claude', name: 'Claude', transcribes: false, cleanupModels: [] } as const;

test('says what a saved key is used for', () => {
  expect(keyUse(choice, 'openai')).toBe('Not in use');
  expect(keyUse({ ...choice, speech: 'openai' }, 'openai')).toBe('Used for speech');
  expect(keyUse({ ...choice, cleanup: 'openai' }, 'openai')).toBe('Used for cleanup');
  expect(keyUse({ ...choice, speech: 'openai', cleanup: 'openai' }, 'openai')).toBe('Used for speech and cleanup');
});

test('Gemini Smart does both jobs, whatever cleanup was set to', () => {
  const smart = { ...choice, speech: 'gemini', geminiMode: 'smart', cleanup: 'openai', usesSmart: true } as const;
  expect(keyUse(smart, 'gemini')).toBe('Used for speech and cleanup');
  expect(keyUse(smart, 'openai')).toBe('Not in use');
});

test('GPT-Realtime-2.1 does both jobs, whatever cleanup was set to', () => {
  const realtime = {
    ...choice,
    speech: 'openai',
    openaiRealtime: true,
    cleanup: 'claude',
    usesRealtime: true,
  } as const;
  expect(keyUse(realtime, 'openai')).toBe('Used for speech and cleanup');
  expect(keyUse(realtime, 'claude')).toBe('Not in use');
});

test('a provider without a key says what a key would be for', () => {
  expect(keyLine({ choice, saved: [] }, openai)).toBe('Speech and cleanup');
  expect(keyLine({ choice, saved: [] }, claude)).toBe('Cleanup');
  expect(keyLine({ choice: { ...choice, cleanup: 'claude' }, saved: ['claude'] }, claude)).toBe(
    'Key saved · Used for cleanup',
  );
});

const plan = { status: 'connected', signOut: null, account: 'sam@example.com', selected: true } as const;

test('says who the ChatGPT plan is connected as and whether it cleans up', () => {
  expect(planLine({ choice, chatgpt: plan })).toBe('Connected as sam@example.com · Used for cleanup');
  expect(planLine({ choice, chatgpt: { ...plan, selected: false } })).toBe('Connected as sam@example.com · Not in use');
  expect(planLine({ choice, chatgpt: { ...plan, account: null } })).toBe('Connected · Used for cleanup');
  // Gemini Smart and GPT-Realtime-2.1 clean up by themselves, whatever cleanup was set to.
  expect(planLine({ choice: { ...choice, usesSmart: true }, chatgpt: plan })).toBe(
    'Connected as sam@example.com · Not in use',
  );
  expect(planLine({ choice: { ...choice, usesRealtime: true }, chatgpt: plan })).toBe(
    'Connected as sam@example.com · Not in use',
  );
});

test('a plan that is not connected offers the way in, and names nobody', () => {
  const none = { status: 'notConnected', signOut: null, account: null, selected: false } as const;
  expect(planLine({ choice, chatgpt: none })).toBe('AI Text Cleanup with the plan you already have');
  expect(planAction('notConnected')).toEqual({ title: 'Connect', label: 'Connect ChatGPT' });
  // A sign-in that ended keeps the account, to sign in to again.
  expect(planLine({ choice, chatgpt: { ...plan, status: 'signInAgain' } })).toBe('Sign in again to keep using your plan');
  expect(planAction('signInAgain')).toEqual({ title: 'Sign in again', label: 'Sign in to ChatGPT again' });
  expect(planAction('connected')).toBeNull();
});

test('a disconnect says while it ends, and when OpenAI did not confirm it', () => {
  const out = { status: 'notConnected', account: null, selected: false } as const;
  expect(planLine({ choice, chatgpt: { ...out, signOut: 'ending' } })).toBe('Disconnecting…');
  // Signed out on this device either way, so the card offers the way back in.
  expect(planLine({ choice, chatgpt: { ...out, signOut: 'unconfirmed' } })).toBe(
    'AI Text Cleanup with the plan you already have',
  );
  const note = planSignOutNote('iPad');
  expect(note).toContain('signed out on this iPad');
  expect(note).toContain('couldn’t confirm it with OpenAI');
  expect(note).toContain('ChatGPT’s settings');
});

test('the usage line says when the limit is reached, and leads to ChatGPT’s own settings', () => {
  expect(planUsageWords({ limitReached: false })).toBe('Using ChatGPT plan');
  expect(planUsageWords({ limitReached: true })).toBe('Usage limit reached');
  expect(planUsagePage).toBe('https://chatgpt.com/settings/usage');
});

test('Cost and privacy speaks of ChatGPT only in a build that offers it', () => {
  const without = costAndPrivacy('iPhone', false);
  expect(without).toHaveLength(4);
  expect(without.join(' ')).not.toContain('ChatGPT');
  const offered = costAndPrivacy('iPad', true);
  expect(offered.slice(0, 4)).toEqual(costAndPrivacy('iPad', false));
  expect(offered).toHaveLength(6);
  expect(offered[4]).toContain('Recordings are never sent to ChatGPT');
  expect(offered[5]).toContain('this iPad’s Keychain');
  // Disconnect keeps no sign-in and no address, only what connects the same account again.
  expect(offered[5]).toContain('Disconnecting removes it from this iPad');
  expect(offered[5]).toContain('keeps only the IDs');
});
