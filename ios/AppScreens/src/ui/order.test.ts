import { expect, test } from 'bun:test';

import { applyOrder } from './order';

test('a collection is shown newest first, oldest first or by name', () => {
  const stored = ['pear', 'Apple', 'fig'];
  const name = (item: string) => item;
  expect(applyOrder('newest', stored, name)).toEqual(['fig', 'Apple', 'pear']);
  expect(applyOrder('oldest', stored, name)).toEqual(['pear', 'Apple', 'fig']);
  expect(applyOrder('alphabetical', stored, name)).toEqual(['Apple', 'fig', 'pear']);
  expect(stored).toEqual(['pear', 'Apple', 'fig']);
});
