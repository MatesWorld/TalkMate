// How long ago a date was, in words, as Swift's `date.formatted(.relative(presentation: .named))`
// says it in English: "now", "5 minutes ago", "yesterday", "last week".
//
// This follows Foundation's own steps (`Date.RelativeFormatStyle`), so the words change at the
// same moments: hours, minutes and seconds round to the nearest, and days, weeks, months and
// years count calendar ones, so 11pm last night is "yesterday" an hour into today.

const units = ['year', 'month', 'week', 'day', 'hour', 'minute', 'second'] as const;
type Unit = (typeof units)[number];
type Amount = { unit: Unit; value: number };

const milliseconds = { hour: 3_600_000, minute: 60_000, second: 1000 } as const;

/** A date moved by whole units, as `Calendar.date(byAdding:)`: a month's end stays in its month. */
function add(date: Date, unit: Unit, count: number): Date {
  const moved = new Date(date);
  if (unit === 'year' || unit === 'month') {
    const day = moved.getDate();
    moved.setDate(1);
    moved.setMonth(moved.getMonth() + count * (unit === 'year' ? 12 : 1));
    const last = new Date(moved.getFullYear(), moved.getMonth() + 1, 0).getDate();
    moved.setDate(Math.min(day, last));
  } else if (unit === 'week' || unit === 'day') {
    moved.setDate(moved.getDate() + count * (unit === 'week' ? 7 : 1));
  } else {
    moved.setTime(moved.getTime() + count * milliseconds[unit]);
  }
  return moved;
}

/** The whole units between two dates, largest first, as `Calendar.dateComponents(_:from:to:)`. */
function between(from: Date, to: Date): Amount[] {
  const sign = to >= from ? 1 : -1;
  const passes = (date: Date) => (sign > 0 ? date > to : date < to);
  let at = from;
  return units.map((unit) => {
    let value = 0;
    while (!passes(add(at, unit, value + sign))) value += sign;
    at = add(at, unit, value);
    return { unit, value };
  });
}

const firstNonZero = (amounts: Amount[]) => amounts.find((amount) => amount.value !== 0);

/** Hours, minutes and seconds go to the nearest one: 90 seconds is 2 minutes, 59 and a half minutes 1 hour. */
function rounded(reference: Date, date: Date, largest: Amount): Amount {
  const amounts = between(reference, date);
  const next = amounts[units.indexOf(largest.unit) + 1];
  let value = largest.value;
  // Sixty of each in the one above it.
  if (next && Math.abs(next.value) * 2 >= 60) value += Math.sign(next.value);
  // Sixty minutes are said as an hour, and twenty-four hours as a day.
  const carried = firstNonZero(between(add(date, largest.unit, -value), date));
  return carried && carried.unit !== largest.unit ? carried : { unit: largest.unit, value };
}

/** Where the unit that holds `date` starts. A week starts on `firstWeekday` (0 is Sunday). */
function startOf(date: Date, unit: Unit, firstWeekday: number): Date {
  const start = new Date(date);
  start.setHours(0, 0, 0, 0);
  if (unit === 'week') start.setDate(start.getDate() - ((start.getDay() - firstWeekday + 7) % 7));
  if (unit === 'month' || unit === 'year') start.setDate(1);
  if (unit === 'year') start.setMonth(0);
  return start;
}

/** Days and longer are counted from the edge of today, this week, this month or this year. */
function aligned(reference: Date, date: Date, largest: Amount, firstWeekday: number): Amount {
  const start = startOf(reference, largest.unit, firstWeekday);
  const end = new Date(add(start, largest.unit, 1).getTime() - 1000);
  return firstNonZero(between(reference < date ? start : end, date)) ?? largest;
}

const names: Partial<Record<Unit, [last: string, next: string]>> = {
  day: ['yesterday', 'tomorrow'],
  week: ['last week', 'next week'],
  month: ['last month', 'next month'],
  year: ['last year', 'next year'],
};

function words({ unit, value }: Amount): string {
  if (value === 0) return 'now';
  const name = names[unit];
  if (name && Math.abs(value) === 1) return value < 0 ? name[0] : name[1];
  const count = `${Math.abs(value)} ${unit}${Math.abs(value) === 1 ? '' : 's'}`;
  return value < 0 ? `${count} ago` : `in ${count}`;
}

/**
 * `date` as seen from `now`, in the device's time zone. `firstWeekday` is the day a week starts
 * on, 0 for Sunday: it decides when "last week" becomes "2 weeks ago".
 */
export function relativeNamed(date: Date, now: Date, firstWeekday = 0): string {
  // Whole seconds apart, the half going away from zero.
  const apart = (now.getTime() - date.getTime()) / 1000;
  const reference = new Date(date.getTime() + Math.sign(apart) * Math.round(Math.abs(apart)) * 1000);
  const largest = firstNonZero(between(reference, date)) ?? { unit: 'second', value: 0 };
  const clock = largest.unit === 'hour' || largest.unit === 'minute' || largest.unit === 'second';
  return words(clock ? rounded(reference, date, largest) : aligned(reference, date, largest, firstWeekday));
}
