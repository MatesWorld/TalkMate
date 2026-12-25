import { expect, test } from 'bun:test';

import type { API } from '../../../../contract/bridge';
import { keyLine, keyUse } from './words';

const choice: API['choice'] = {
  speech: null,
  live: true,
  geminiMode: 'verbatim',
  cleanup: null,
  cleanupModels: {},
  usesSmart: false,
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

test('a provider without a key says what a key would be for', () => {
  expect(keyLine({ choice, saved: [] }, openai)).toBe('Speech and cleanup');
  expect(keyLine({ choice, saved: [] }, claude)).toBe('Cleanup');
  expect(keyLine({ choice: { ...choice, cleanup: 'claude' }, saved: ['claude'] }, claude)).toBe(
    'Key saved · Used for cleanup',
  );
});
