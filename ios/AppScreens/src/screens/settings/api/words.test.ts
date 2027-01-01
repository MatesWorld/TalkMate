import { expect, test } from 'bun:test';

import type { API } from '../../../../contract/bridge';
import { keyUse, planAction, planLine, planSignOutNote, planUsagePage, planUsageWords } from './words';

const choice: API['choice'] = {
  speech: null,
  live: true,
  geminiMode: 'verbatim',
  openaiRealtime: false,
  cleanup: null,
  cleanupModels: {},
  usesSmart: false,
  usesRealtime: false,
  writing: null,
};

test('says what a saved key is used for', () => {
  expect(keyUse(choice, 'openai')).toBe('Not in use');
  expect(keyUse({ ...choice, speech: 'openai' }, 'openai')).toBe('Used for speech');
  expect(keyUse({ ...choice, cleanup: 'openai' }, 'openai')).toBe('Used for cleanup');
  expect(keyUse({ ...choice, speech: 'openai', cleanup: 'openai' }, 'openai')).toBe('Used for speech and cleanup');
});

test('writing follows its own provider even when cleanup is included or off', () => {
  expect(keyUse({ ...choice, writing: 'claude' }, 'claude')).toBe('Writing');
  const smart = { ...choice, speech: 'gemini', cleanup: 'openai', usesSmart: true, writing: 'gemini' } as const;
  expect(keyUse(smart, 'gemini')).toBe('Speech, cleanup and writing');
  expect(keyUse(smart, 'openai')).toBe('Not in use');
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

const plan = { status: 'connected', signOut: null, account: 'sam@example.com' } as const;

test('says who the ChatGPT plan is connected as', () => {
  expect(planLine(plan)).toBe('Connected as sam@example.com');
  expect(planLine({ ...plan, account: null })).toBe('Connected');
});

test('a plan that is not connected offers the way in, and names nobody', () => {
  const none = { status: 'notConnected', signOut: null, account: null } as const;
  expect(planLine(none)).toBeNull();
  expect(planAction('notConnected')).toEqual({ title: 'Connect', label: 'Connect ChatGPT' });
  // A sign-in that ended keeps the account, to sign in to again.
  expect(planLine({ ...plan, status: 'signInAgain' })).toBe('Sign in again to keep using your subscription');
  expect(planAction('signInAgain')).toEqual({ title: 'Sign in again', label: 'Sign in to ChatGPT again' });
  expect(planAction('connected')).toBeNull();
});

test('a disconnect says while it ends, and when OpenAI did not confirm it', () => {
  const out = { status: 'notConnected', account: null } as const;
  expect(planLine({ ...out, signOut: 'ending' })).toBe('Disconnecting…');
  // Signed out on this device either way, so the card offers the way back in.
  expect(planLine({ ...out, signOut: 'unconfirmed' })).toBeNull();
  const note = planSignOutNote('iPad');
  expect(note).toContain('signed out on this iPad');
  expect(note).toContain('couldn’t confirm it with OpenAI');
  expect(note).toContain('ChatGPT’s settings');
});

test('the usage line says when the limit is reached, and leads to ChatGPT’s own settings', () => {
  expect(planUsageWords({ limitReached: false })).toBe('ChatGPT plan');
  expect(planUsageWords({ limitReached: true })).toBe('Usage limit reached');
  expect(planUsagePage).toBe('https://chatgpt.com/settings/usage');
});
