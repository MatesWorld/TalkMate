import { expect, test } from 'bun:test';

import fixtures from './relative.fixtures.json';
import { relativeNamed } from './relative';

// What Foundation's `Date.RelativeFormatStyle(presentation: .named)` says in en_US and UTC for
// each date, seen from the moment it is listed under. Tests run in UTC.
test('says what Swift says, at the same moments', () => {
  for (const [now, rows] of Object.entries(fixtures)) {
    for (const [date, text] of rows as [number, string][]) {
      expect(`${date}: ${relativeNamed(new Date(date), new Date(now))}`).toBe(`${date}: ${text}`);
    }
  }
});

test('a week starts on the day it is told', () => {
  // Wednesday 23 December 2026, and the Sunday ten days before.
  const now = new Date('2026-12-23T09:15:00Z');
  const sunday = new Date('2026-12-13T09:15:00Z');
  expect(relativeNamed(sunday, now, 0)).toBe('last week');
  expect(relativeNamed(sunday, now, 1)).toBe('2 weeks ago');
});
