import { expect, test } from 'bun:test';

import { keyboardCover, revealOffset } from './reveal';

const word = { y: 48, height: 44 };

test('a sheet with no room yet does not scroll its field away', () => {
  for (const room of [-80, 0, 40]) expect(revealOffset(word, { offset: 0, room, content: 161 })).toBeNull();
});

test('fields that all fit are never left scrolled', () => {
  expect(revealOffset(word, { offset: 0, room: 277, content: 161 })).toBeNull();
  expect(revealOffset(word, { offset: 104, room: 277, content: 161 })).toBe(0);
});

test('a field under the button or over the top is brought into view, within the content', () => {
  expect(revealOffset({ y: 300, height: 44 }, { offset: 0, room: 200, content: 400 })).toBe(156);
  expect(revealOffset({ y: 100, height: 44 }, { offset: 180, room: 200, content: 400 })).toBe(88);
  expect(revealOffset({ y: 350, height: 44 }, { offset: 0, room: 200, content: 400 })).toBe(200);
  expect(revealOffset({ y: 100, height: 44 }, { offset: 50, room: 200, content: 400 })).toBeNull();
});

test('a floating iPad keyboard leaves Save in place, a docked keyboard lifts it', () => {
  expect(keyboardCover(1024, { screenY: 180, height: 260 })).toBe(0);
  expect(keyboardCover(1024, { screenY: 664, height: 360 })).toBe(360);
  expect(keyboardCover(1024, { screenY: 900, height: 360 })).toBe(124);
  expect(keyboardCover(1024, { screenY: 1024, height: 360 })).toBe(0);
  expect(keyboardCover(844, { screenY: 510, height: 334 })).toBe(334);
});
