// The numbers and calendars of Home's stats cards. No React Native here, so tests can read it.
import type { Day } from '../../../contract/bridge';

const grouped = new Intl.NumberFormat();

/** A count as the device writes numbers, such as "5,158". */
export const count = (value: number) => grouped.format(value);

export const dictationsText = (dictations: number) => (dictations === 1 ? '1 dictation' : `${dictations} dictations`);

/** The week bars' plot, in points. */
export const plotHeight = 80;

/** A day's bar: a stub without words, and never too short to see with them. */
export function barHeight(words: number, most: number): number {
  return words > 0 ? Math.max(8, (plotHeight * words) / Math.max(most, 1)) : 5;
}

const narrowWeekday = new Intl.DateTimeFormat(undefined, { weekday: 'narrow' });
const shortMonth = new Intl.DateTimeFormat(undefined, { month: 'short' });

/** A day's letter under its bar. */
export const weekdayLetter = (date: string) => [...narrowWeekday.format(new Date(date))][0] ?? '';

/** The letters beside the streak calendar's rows, from Sunday: Monday, Wednesday and Friday carry one. */
export function rowLabels(): string[] {
  // 4 January 2026 is a Sunday.
  return Array.from({ length: 7 }, (_, row) =>
    row % 2 === 1 ? narrowWeekday.format(new Date(2026, 0, 4 + row)) : ' ',
  );
}

/** How deep a day's square is, 0 to 3. */
export const heatLevel = (words: number) => (words === 0 ? 0 : words < 900 ? 1 : words < 2000 ? 2 : 3);

const weeks = 5;
const rows = 7;

/**
 * Whole weeks back from today, so every row is one weekday, from Sunday. `days` are oldest
 * first, ending today, whose week can be short.
 */
export function weekColumns(days: readonly Day[]): Day[][] {
  const today = days[days.length - 1];
  if (!today) return [];
  const sundayFirstWeekday = new Date(today.date).getDay() + 1;
  const shown = days.slice(-(rows * (weeks - 1) + sundayFirstWeekday));
  const columns: Day[][] = [];
  for (let start = 0; start < shown.length; start += rows) columns.push(shown.slice(start, start + rows));
  return columns;
}

/**
 * A month's name sits over the first week that starts in it. The month the grid opens on is
 * named only if it has room before the next one.
 */
export function monthLabels(columns: readonly Day[][]): (string | null)[] {
  const starts = columns.map((column) => new Date(column[0]!.date));
  const months = starts.map((start) => start.getMonth());
  const changes = months.map((_, index) => index).filter((index) => index > 0 && months[index] !== months[index - 1]);
  return starts.map((start, column) =>
    changes.includes(column) || (column === 0 && (changes[0] ?? weeks) >= 2) ? shortMonth.format(start) : null,
  );
}

/**
 * The calendar's cell while two stats cards share a page this wide. What the page's margins, the
 * gap between the cards, and a card's padding and border leave holds the weekday letters at the
 * largest text size, the space after them, and five weeks with their gaps.
 */
export function pairedCell(page: number): number {
  const inside = (page - 32 - 16) / 2 - 42;
  return Math.min(40, Math.floor((inside - 18 - 8 - 4 * 5) / 5));
}
