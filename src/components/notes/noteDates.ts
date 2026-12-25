// Note timestamps for display: relative ("5 min ago") in the note list and
// history, and a day plus time on the Notes page rows.

const UNITS: [Intl.RelativeTimeFormatUnit, number][] = [
  ["year", 365 * 24 * 3600],
  ["month", 30 * 24 * 3600],
  ["week", 7 * 24 * 3600],
  ["day", 24 * 3600],
  ["hour", 3600],
  ["minute", 60],
];

export const formatRelativeTime = (
  iso: string,
  language: string,
  style: Intl.RelativeTimeFormatStyle = "long",
) => {
  const seconds = (new Date(iso).getTime() - Date.now()) / 1000;
  const format = new Intl.RelativeTimeFormat(language, {
    numeric: "auto",
    style,
  });
  for (const [unit, size] of UNITS) {
    if (Math.abs(seconds) >= size) {
      return format.format(Math.round(seconds / size), unit);
    }
  }
  return format.format(0, "second");
};

/** The same in few letters, for a line under a name: "4m ago". */
export const formatShortRelativeTime = (iso: string, language: string) =>
  // Some languages write the narrow style as "-10 min".
  formatRelativeTime(iso, language, language === "en" ? "narrow" : "short");

const dayKey = (date: Date) => date.toDateString();

/** "Today", "Yesterday", or the date, with its year only when that isn't this
    year; the caller supplies the two words. */
export const formatNoteDay = (
  iso: string,
  language: string,
  words: { today: string; yesterday: string },
) => {
  const date = new Date(iso);
  const yesterday = new Date();
  yesterday.setDate(yesterday.getDate() - 1);
  if (dayKey(date) === dayKey(new Date())) return words.today;
  if (dayKey(date) === dayKey(yesterday)) return words.yesterday;
  return new Intl.DateTimeFormat(language, {
    month: "short",
    day: "numeric",
    year:
      date.getFullYear() === new Date().getFullYear() ? undefined : "numeric",
  }).format(date);
};

export const formatNoteTime = (iso: string, language: string) =>
  new Intl.DateTimeFormat(language, {
    hour: "numeric",
    minute: "2-digit",
  }).format(new Date(iso));
