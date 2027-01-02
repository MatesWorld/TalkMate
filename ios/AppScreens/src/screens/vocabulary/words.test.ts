import { expect, test } from 'bun:test';

import { shownTerms } from './words';

const terms = [
  { id: '1', term: 'Priya Raghunathan', aliases: ['pria ragunathan'], addedFromSuggestion: false },
  { id: '2', term: 'TalkMate', aliases: [], addedFromSuggestion: true },
  { id: '3', term: 'iOS', aliases: ['eye oh ess'], addedFromSuggestion: false },
];
const names = (found: typeof terms) => found.map((term) => term.term);

test('words show newest first until another order is chosen', () => {
  expect(names(shownTerms(terms, '', 'newest'))).toEqual(['iOS', 'TalkMate', 'Priya Raghunathan']);
  expect(names(shownTerms(terms, '', 'oldest'))).toEqual(['Priya Raghunathan', 'TalkMate', 'iOS']);
  expect(names(shownTerms(terms, '', 'alphabetical'))).toEqual(['iOS', 'Priya Raghunathan', 'TalkMate']);
});

test('search finds a word by itself or by a misspelling', () => {
  expect(names(shownTerms(terms, ' talk ', 'newest'))).toEqual(['TalkMate']);
  expect(names(shownTerms(terms, 'RAGUN', 'newest'))).toEqual(['Priya Raghunathan']);
  expect(names(shownTerms(terms, 'oh ess', 'newest'))).toEqual(['iOS']);
  expect(shownTerms(terms, 'zebra', 'newest')).toEqual([]);
});
