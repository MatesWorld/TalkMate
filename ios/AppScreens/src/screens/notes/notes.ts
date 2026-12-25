// Notes' rules that are not layout. No React Native here, so tests can read it.
import type { NoteRow } from '../../../contract/bridge';
import { applyOrder } from '../../ui/order';
import type { CollectionOrder } from '../../ui/order';
import { needle } from '../words/text';

/** What a note is called in its row, to VoiceOver and in the Undo banner. */
export const noteName = (note: NoteRow) => (note.title === '' ? 'Empty note' : note.title);

/** The notes a search finds, in the chosen order. `notes` arrive newest first. */
export function shownNotes(notes: readonly NoteRow[], query: string, order: CollectionOrder): NoteRow[] {
  const search = needle(query).toLowerCase();
  const found = notes.filter((note) => search === '' || note.searchText.includes(search));
  // The orders expect oldest first.
  return applyOrder(order, found.reverse(), (note) => note.title);
}

const sameDay = (a: Date, b: Date) =>
  a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();

/** Whether `date` is the day before `now`'s. */
export function isYesterday(date: Date, now: Date): boolean {
  return sameDay(date, new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1));
}

export const isToday = sameDay;

const short = new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric' });
const withYear = new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric', year: 'numeric' });

/** "Today", "Yesterday" or "Nov 3", with the year when it isn't this year. */
export function noteDay(updatedAt: string, now: Date): string {
  const date = new Date(updatedAt);
  if (isToday(date, now)) return 'Today';
  if (isYesterday(date, now)) return 'Yesterday';
  return (date.getFullYear() === now.getFullYear() ? short : withYear).format(date);
}

/** The promo's starters; tapping one opens a new note with that title. */
export const starters = ['Meeting', 'To-do list', 'Journal'];
