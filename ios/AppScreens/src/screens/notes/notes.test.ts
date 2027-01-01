import { expect, test } from 'bun:test';

import type { NoteRow } from '../../../contract/bridge';
import { deletionMessage, savedMessage } from '../words/text';
import { noteDay, noteName, shownNotes } from './notes';

const note = (id: string, title: string, searchText = title.toLowerCase()): NoteRow => ({
  id,
  title,
  preview: '',
  searchText,
  updatedAt: null,
});
// Newest first, as the app sends them.
const notes = [note('3', 'Journal'), note('2', ''), note('1', 'Meeting', 'meeting move the launch')];
const ids = (found: NoteRow[]) => found.map((item) => item.id);

test('notes show newest first until another order is chosen', () => {
  expect(ids(shownNotes(notes, '', 'newest'))).toEqual(['3', '2', '1']);
  expect(ids(shownNotes(notes, '', 'oldest'))).toEqual(['1', '2', '3']);
  expect(ids(shownNotes(notes, '', 'alphabetical'))).toEqual(['2', '3', '1']);
  expect(ids(notes)).toEqual(['3', '2', '1']);
});

test('search reads every line of a note, whatever the case', () => {
  expect(ids(shownNotes(notes, ' LAUNCH ', 'newest'))).toEqual(['1']);
  expect(shownNotes(notes, 'budget', 'newest')).toEqual([]);
});

test('a note without a first line is called Empty note', () => {
  expect(noteName(notes[1]!)).toBe('Empty note');
  expect(noteName(notes[0]!)).toBe('Journal');
});

test('a note says when it last changed', () => {
  const now = new Date(2026, 11, 23, 9, 30);
  const at = (year: number, month: number, day: number, hour = 12) => new Date(year, month, day, hour).toISOString();
  expect(noteDay(at(2026, 11, 23, 0), now)).toBe('Today');
  expect(noteDay(at(2026, 11, 22, 23), now)).toBe('Yesterday');
  expect(noteDay(at(2026, 10, 3), now)).toBe(
    new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric' }).format(new Date(2026, 10, 3)),
  );
  expect(noteDay(at(2025, 10, 3), now)).toContain('2025');
  // The first of the month still has a yesterday.
  expect(noteDay(at(2026, 10, 30), new Date(2026, 11, 1))).toBe('Yesterday');
});

test('long titles and names still fit in an Undo offer without cutting a character', () => {
  const name = 'a'.repeat(290);
  expect(deletionMessage(name, 'note')).toBe(`Deleted “${name}”`);
  const long = noteName(note('n', name + 'b'));
  expect(long).toHaveLength(291);
  for (const kind of ['note', 'word', 'shortcut', 'model'] as const) {
    expect(deletionMessage(long, kind)).toBe(`Deleted ${kind}`);
    expect(deletionMessage('👩🏽‍💻'.repeat(500), kind)).toBe(`Deleted ${kind}`);
  }
});

test('a saved word or shortcut is named without the spaces around it', () => {
  expect(savedMessage(' Raghunathan ', true)).toBe('Added “Raghunathan”');
  expect(savedMessage('my address', false)).toBe('Saved “my address”');
});
