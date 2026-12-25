import { expect, test } from 'bun:test';

import { added, boxesFor, listHeight, removed, removeLabel, rowsFor } from './boxes';
import { contains, counted, needle } from './text';

test('a word starts with a box for each misspelling, or one empty box', () => {
  expect(boxesFor([]).map((box) => box.text)).toEqual(['']);
  expect(boxesFor(['pria', 'preeya']).map((box) => box.text)).toEqual(['pria', 'preeya']);
  const ids = boxesFor(['a', 'b', 'c']).map((box) => box.id);
  expect(new Set(ids).size).toBe(3);
});

test('two to four boxes show at once', () => {
  expect([0, 1, 2, 3, 4, 9].map(rowsFor)).toEqual([2, 2, 2, 3, 4, 4]);
  expect(listHeight(1, 44)).toBe(44);
  expect(listHeight(3, 44)).toBe(148);
});

test('Add another misspelling goes back to the last box while it is empty', () => {
  const one = boxesFor(['pria']);
  const two = added(one);
  expect(two.boxes).toHaveLength(2);
  expect(two.focus).toBe(two.boxes[1]!.id);
  const again = added(two.boxes);
  expect(again.boxes).toHaveLength(2);
  expect(again.focus).toBe(two.boxes[1]!.id);
  const spaces = added([{ id: 'x', text: '  ' }]);
  expect(spaces.boxes).toHaveLength(1);
});

test('removing a box moves to the one before it', () => {
  const boxes = boxesFor(['a', 'b', 'c']);
  const middle = removed(boxes, boxes[1]!.id);
  expect(middle.boxes.map((box) => box.text)).toEqual(['a', 'c']);
  expect(middle.focus).toBe(boxes[0]!.id);
  const first = removed(boxes, boxes[0]!.id);
  expect(first.focus).toBe(boxes[1]!.id);
  expect(removed(boxes, 'gone').focus).toBeNull();
});

test('a box’s ✕ names what it removes', () => {
  expect(removeLabel('  ')).toBe('Remove misspelling');
  expect(removeLabel(' pria ')).toBe('Remove “pria”');
});

test('search ignores case and the spaces around it', () => {
  expect(needle('  Talk ')).toBe('Talk');
  expect(contains('TalkMate', 'talk')).toBe(true);
  expect(contains('TalkMate', 'mates')).toBe(false);
  expect(counted(1, 'note', 'notes')).toBe('1 note');
  expect(counted(0, 'note', 'notes')).toBe('0 notes');
});
