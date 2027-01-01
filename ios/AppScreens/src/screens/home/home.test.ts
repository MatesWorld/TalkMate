import { expect, test } from 'bun:test';

import type { Day, HistoryEntry } from '../../../contract/bridge';
import { groupHistory, matching, searchTexts } from './history';
import { barHeight, dictationsText, heatLevel, monthLabels, pairedCell, rowLabels, weekColumns } from './numbers';

const entry = (id: string, at: Date, finalText: string, rawText = finalText): HistoryEntry => ({
  kind: 'dictation',
  id,
  createdAt: at.toISOString(),
  rawText,
  finalText,
  outcome: 'raw',
  hasTranscript: true,
  hasAIEdit: rawText !== finalText,
});

const now = new Date(2026, 11, 23, 9, 30);
const entries = [
  entry('a', new Date(2026, 11, 23, 8, 41), 'Move the meeting to Thursday.', 'um move the meeting to thursday'),
  entry('b', new Date(2026, 11, 23, 0, 5), 'Book the dentist.'),
  entry('c', new Date(2026, 11, 22, 23, 59), 'Call Sam.'),
  entry('d', new Date(2026, 10, 3, 12), 'Old one.'),
];

test('Recents searches copied text and keeps copies separate from dictations with the same ID', () => {
  const copy: HistoryEntry = {
    ...entries[0]!,
    kind: 'clipboard',
    rawText: '',
    finalText: 'Gate A12',
    hasTranscript: false,
    hasAIEdit: false,
    outcome: null,
  };
  const all = [copy, ...entries];
  const texts = searchTexts(all);
  expect(matching(all, texts, 'gate')).toEqual([copy]);
  expect(matching(all, texts, '', 'clipboard')).toEqual([copy]);
  expect(matching(all, texts, '', 'dictation')).toEqual(entries);
  expect(matching(all, texts, 'gate', 'dictation')).toEqual([]);
  expect(matching(all, texts, 'gate', 'clipboard')).toEqual([copy]);
  expect(matching(all, texts, 'um move', 'dictation')).toEqual([entries[0]!]);
  expect(matching(all, texts, '', 'all')).toEqual(all);
  expect(
    groupHistory(all, false, now)
      .items.slice(0, 2)
      .map((item) => item.key),
  ).toEqual(['clipboard:a', 'dictation:a']);
});

test('History is grouped by day, the first title beside the search field', () => {
  const groups = groupHistory(entries, false, now);
  expect(groups.title).toBe('Today');
  expect(groups.items.map((item) => (item.kind === 'title' ? item.title : item.entry.id))).toEqual([
    'a',
    'b',
    'Yesterday',
    'c',
    new Date(2026, 10, 3).toLocaleDateString(undefined, { dateStyle: 'long' }),
    'd',
  ]);
  const rows = groups.items.flatMap((item) => (item.kind === 'row' ? [[item.first, item.last]] : []));
  expect(rows).toEqual([
    [true, false],
    [false, true],
    [true, true],
    [true, true],
  ]);
});

test('History starts with the newest day when nothing was dictated today', () => {
  expect(groupHistory(entries.slice(2), false, now).title).toBe('Yesterday');
  expect(groupHistory([], false, now)).toEqual({ title: 'Today', items: [] });
  expect(groupHistory([], true, now)).toEqual({ title: 'Results', items: [] });
});

test('search results form one group', () => {
  const found = matching(entries, searchTexts(entries), ' THURSDAY ');
  expect(found.map((item) => item.id)).toEqual(['a']);
  // The words as spoken are searched too.
  expect(matching(entries, searchTexts(entries), 'um move').map((item) => item.id)).toEqual(['a']);
  expect(matching(entries, searchTexts(entries), '  ')).toHaveLength(4);
  const groups = groupHistory([entries[0]!, entries[3]!], true, now);
  expect(groups.title).toBe('Results');
  expect(groups.items.map((item) => item.kind)).toEqual(['row', 'row']);
  expect(groups.items.map((item) => item.kind === 'row' && [item.first, item.last])).toEqual([
    [true, false],
    [false, true],
  ]);
});

test('counts read as the stats cards write them', () => {
  expect(dictationsText(1)).toBe('1 dictation');
  expect(dictationsText(0)).toBe('0 dictations');
  expect(barHeight(0, 100)).toBe(5);
  expect(barHeight(1, 1000)).toBe(8);
  expect(barHeight(500, 1000)).toBe(40);
  expect(barHeight(3, 3)).toBe(80);
  expect([0, 1, 899, 900, 1999, 2000].map(heatLevel)).toEqual([0, 1, 1, 2, 2, 3]);
  expect(rowLabels().map((label) => label.trim() !== '')).toEqual([false, true, false, true, false, true, false]);
});

/** `length` days ending on `last`, oldest first. */
const daysTo = (last: Date, length = 35): Day[] =>
  Array.from({ length }, (_, index) => ({
    date: new Date(last.getFullYear(), last.getMonth(), last.getDate() - (length - 1 - index)).toISOString(),
    words: index,
    dictations: 1,
  }));

test('the streak calendar shows whole weeks back from today, from Sunday', () => {
  // 23 December 2026 is a Wednesday: four whole weeks, then Sunday to Wednesday.
  const columns = weekColumns(daysTo(new Date(2026, 11, 23)));
  expect(columns.map((column) => column.length)).toEqual([7, 7, 7, 7, 4]);
  expect(columns.every((column) => new Date(column[0]!.date).getDay() === 0)).toBe(true);
  // A Saturday fills the last week, and all thirty-five days show.
  expect(weekColumns(daysTo(new Date(2026, 11, 26))).map((column) => column.length)).toEqual([7, 7, 7, 7, 7]);
  // A Sunday starts a week of its own.
  expect(weekColumns(daysTo(new Date(2026, 11, 27))).map((column) => column.length)).toEqual([7, 7, 7, 7, 1]);
  expect(weekColumns([])).toEqual([]);
});

test('a month is named over the first week that starts in it', () => {
  const named = (last: Date) => monthLabels(weekColumns(daysTo(last))).map((label) => label !== null);
  // Weeks start 22 and 29 November, then 6, 13 and 20 December.
  expect(named(new Date(2026, 11, 23))).toEqual([true, false, true, false, false]);
  // Weeks start 29 November, then 6, 13, 20 and 27 December: November has no room.
  expect(named(new Date(2026, 11, 27))).toEqual([false, true, false, false, false]);
  // Weeks start 1, 8, 15, 22 and 29 March: every one in the same month.
  expect(named(new Date(2026, 2, 31))).toEqual([true, false, false, false, false]);
});

test('the calendar beside the other stats fits its card, and grows no larger than 40 points', () => {
  // Inside a card: the page without its margins, the gap, and the card's padding and border.
  const inside = (page: number) => (page - 32 - 16) / 2 - 42;
  for (let page = 572; page <= 700; page += 1)
    expect(18 + 8 + 5 * pairedCell(page) + 4 * 5).toBeLessThanOrEqual(inside(page));
  // A portrait 10.2-inch, 10.9-inch and 11-inch iPad beside the sidebar.
  expect([610, 620, 634].map(pairedCell)).toEqual([38, 39, 40]);
});
