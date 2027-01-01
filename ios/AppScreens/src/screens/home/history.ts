// History's rules that are not layout: search, the day groups and their titles. No React Native
// here, so tests can read it.
import type { HistoryEntry } from '../../../contract/bridge';
import { isToday, isYesterday } from '../notes/notes';
import { needle } from '../words/text';

/** What the list draws, top to bottom: a day's title, or one item as a row of its day's card. */
export type HistoryItem =
  | { kind: 'title'; key: string; title: string }
  | { kind: 'row'; key: string; entry: HistoryEntry; first: boolean; last: boolean };

export type HistoryGroups = {
  /** The title beside the search field: the first group's. */
  title: string;
  /** Every later group starts with its title. Empty when there is nothing to show. */
  items: HistoryItem[];
};

/** Each item's text in lower case, made once per change, so a search does no more than look. */
export function searchTexts(entries: readonly HistoryEntry[]): string[] {
  return entries.map((entry) => `${entry.finalText}\n${entry.rawText}`.toLocaleLowerCase());
}

export const recentFilters = [
  { id: 'all', title: 'All' },
  { id: 'clipboard', title: 'Clipboard' },
  { id: 'dictation', title: 'Dictations' },
] as const;

export type RecentFilter = (typeof recentFilters)[number]['id'];

/** Search copied text and both versions of each dictation. */
export function matching(
  entries: readonly HistoryEntry[],
  texts: readonly string[],
  query: string,
  filter: RecentFilter = 'all',
): HistoryEntry[] {
  const search = needle(query).toLocaleLowerCase();
  return entries.filter(
    (entry, index) => (filter === 'all' || filter === entry.kind) && texts[index]!.includes(search),
  );
}

const fullDay = new Intl.DateTimeFormat(undefined, { month: 'long', day: 'numeric', year: 'numeric' });
const shortTime = new Intl.DateTimeFormat(undefined, { timeStyle: 'short' });

/** "Today", "Yesterday" or "December 3, 2026". */
export function dayTitle(day: Date, now: Date): string {
  if (isToday(day, now)) return 'Today';
  if (isYesterday(day, now)) return 'Yesterday';
  return fullDay.format(day);
}

/** When a dictation was made, such as "8:41 AM". */
export const timeOfDay = (createdAt: string) => shortTime.format(new Date(createdAt));

/**
 * Recents grouped by day, newest first. Search results form one group, under "Results".
 * `shown` is already in order, so a new day starts wherever the day changes.
 */
export function groupHistory(shown: readonly HistoryEntry[], searching: boolean, now: Date): HistoryGroups {
  const items: HistoryItem[] = [];
  let title = searching ? 'Results' : 'Today';
  let day = '';
  shown.forEach((entry, index) => {
    const date = new Date(entry.createdAt);
    const key = searching ? 'results' : `${date.getFullYear()}-${date.getMonth()}-${date.getDate()}`;
    const first = key !== day;
    if (first) {
      const previous = items[items.length - 1];
      if (previous?.kind === 'row') previous.last = true;
      const name = searching ? 'Results' : dayTitle(date, now);
      if (index === 0) title = name;
      else items.push({ kind: 'title', key: `day-${key}`, title: name });
      day = key;
    }
    items.push({ kind: 'row', key: `${entry.kind}:${entry.id}`, entry, first, last: index === shown.length - 1 });
  });
  return { title, items };
}

/** What marks a row as showing the text before AI edits: it holds until the dictation changes. */
export const entryMark = (entry: HistoryEntry) => JSON.stringify(entry);
