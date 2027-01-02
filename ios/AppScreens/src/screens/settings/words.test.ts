import { expect, test } from 'bun:test';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';

import { noticeTitle } from './words';

test('every notice in the app has a plain name', () => {
  const files = readdirSync(join(import.meta.dir, '../../../../Resources/Notices'));
  expect(files.length).toBeGreaterThan(0);
  expect(files.filter((file) => noticeTitle(file) === file)).toEqual([]);
  expect(new Set(files.map(noticeTitle)).size).toBe(files.length);
});
