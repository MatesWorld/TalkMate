import { expect, test } from 'bun:test';

import type { VoiceShortcut } from '../../../contract/bridge';
import { oneLine, problemText, shownShortcuts } from './shortcuts';

const shortcuts: VoiceShortcut[] = [
  { id: '1', phrase: 'my email', typedVersion: 'eml', replacement: 'sam@example.com', aliases: ['my e mail'] },
  { id: '2', phrase: 'email sign off', typedVersion: null, replacement: 'Best regards,\nSam', aliases: [] },
];
const phrases = (found: VoiceShortcut[]) => found.map((shortcut) => shortcut.phrase);

test('search finds a shortcut by its phrase, typed version or inserted text', () => {
  expect(phrases(shownShortcuts(shortcuts, '', 'newest'))).toEqual(['email sign off', 'my email']);
  expect(phrases(shownShortcuts(shortcuts, 'EML', 'newest'))).toEqual(['my email']);
  expect(phrases(shownShortcuts(shortcuts, 'regards', 'newest'))).toEqual(['email sign off']);
  expect(phrases(shownShortcuts(shortcuts, 'email', 'alphabetical'))).toEqual(['email sign off', 'my email']);
  // A misspelling is not searched.
  expect(shownShortcuts(shortcuts, 'e mail', 'newest')).toEqual([]);
});

test('inserted text shows on one line', () => {
  expect(oneLine('Best regards,\nSam')).toBe('Best regards, ↵ Sam');
  expect(oneLine('one\n\n\ntwo\r\nthree\n')).toBe('one ↵ two ↵ three');
  expect(oneLine('plain')).toBe('plain');
});

test('each reason a shortcut is not saved has its sentence', () => {
  const none = { phrase: null, misspelling: null, message: null };
  expect(problemText({ code: 'tooShort', ...none })).toBe('Misspellings need at least 3 characters');
  expect(problemText({ code: 'noMisspelling', ...none })).toBe('Enter a misspelling first');
  expect(problemText({ code: 'duplicate', ...none })).toBe('You already have this shortcut');
  expect(problemText({ code: 'sameAsWord', ...none })).toBe("A misspelling can't be the same as the shortcut");
  expect(problemText({ code: 'alreadyCorrected', phrase: 'my email', misspelling: 'eml', message: null })).toBe(
    '“eml” is already used by the shortcut my email',
  );
  expect(problemText({ code: 'typedConflict', phrase: null, misspelling: null, message: 'From the app' })).toBe(
    'From the app',
  );
});
