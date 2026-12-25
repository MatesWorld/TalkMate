// The numbers of Settings › Usage, written as `UsageMetric.formatted` in UsageView.swift writes
// them: the same rounding, the same "—" for what has no figure, the same "≈" for an estimate.
import type { UsageTotals } from '../../../../contract/bridge';

/** A metric's name is also what is saved for it (`usage.metric`). */
export const metrics = ['Requests', 'Minutes', 'Tokens', 'Cost'] as const;
export type Metric = (typeof metrics)[number];

export const noTotals: UsageTotals = {
  requests: 0,
  seconds: 0,
  input: 0,
  cached: 0,
  output: 0,
  cost: 0,
  priced: 0,
  estimated: false,
};

/** What a bar's height and a share are measured in. */
export function metricValue(metric: Metric, totals: UsageTotals): number {
  switch (metric) {
    case 'Requests':
      return totals.requests;
    case 'Minutes':
      return totals.seconds / 60;
    case 'Tokens':
      return totals.input + totals.output;
    case 'Cost':
      return totals.cost;
  }
}

/**
 * A number of zero or more, rounded to `places` decimals the way Swift's number formats round:
 * on the number as it is written out, with a half going to the even digit. `shift` moves the
 * decimal point first, as a percentage does. JavaScript's own formatting rounds a half up, and
 * a cost must not differ by a cent between the two.
 */
export function roundHalfEven(value: number, places: number, shift = 0): number {
  if (!Number.isFinite(value) || value <= 0) return 0;
  // The shortest digits that mean this number: 0.2825 is "2.825e-1".
  const [mantissa = '0', exponent = '0'] = value.toExponential().split('e');
  const digits = mantissa.replace('.', '');
  const keep = Number(exponent) + 1 + shift + places;
  // Nothing to drop, or more digits than a number holds exactly.
  if (keep >= digits.length || keep > 15) return value * 10 ** shift;
  if (keep < 0) return 0;
  let kept = Number(digits.slice(0, keep) || '0');
  const dropped = digits.slice(keep);
  const first = dropped.charCodeAt(0) - 48;
  const more = /[1-9]/.test(dropped.slice(1));
  if (first > 5 || (first === 5 && (more || kept % 2 === 1))) kept += 1;
  return kept / 10 ** places;
}

const formats = new Map<string, Intl.NumberFormat>();

/** A number in the device's own format, or in `locale`'s. It is given already rounded. */
function written(value: number, locale: string | undefined, options: Intl.NumberFormatOptions = {}): string {
  const key = `${locale}/${JSON.stringify(options)}`;
  let format = formats.get(key);
  if (!format) {
    format = new Intl.NumberFormat(locale, options);
    formats.set(key, format);
  }
  return format.format(value);
}

/** A count, with the device's grouping: "10,600". */
export const formatCount = (count: number, locale?: string) => written(count, locale);

/** A share from 0 to 1 as a percentage with up to `places` decimals: "12.5%". */
export function formatShare(share: number, places: number, locale?: string): string {
  return written(roundHalfEven(share, places, 2) / 100, locale, { style: 'percent', maximumFractionDigits: places });
}

/** A metric's figure for some totals. `locale` is the device's unless a test names one. */
export function formatMetric(metric: Metric, totals: UsageTotals, locale?: string): string {
  switch (metric) {
    case 'Requests':
      return formatCount(totals.requests, locale);
    case 'Minutes':
      if (totals.seconds > 0 && totals.seconds < 0.6) return '<0.01';
      return written(roundHalfEven(totals.seconds / 60, 2), locale, { maximumFractionDigits: 2 });
    case 'Tokens': {
      const tokens = totals.input + totals.output;
      if (tokens <= 0) return '—';
      return (totals.estimated ? '≈ ' : '') + formatCount(tokens, locale);
    }
    case 'Cost': {
      if (totals.priced <= 0) return '—';
      if (totals.cost > 0 && totals.cost < 0.0001) return '<$0.0001';
      // Two decimals from one cent up. A smaller amount keeps the digits that show it.
      const places = totals.cost >= 0.01 ? 2 : 4;
      return written(roundHalfEven(totals.cost, places), locale, {
        style: 'currency',
        currency: 'USD',
        minimumFractionDigits: 2,
        maximumFractionDigits: places,
      });
    }
  }
}

const dates = new Map<string, Intl.DateTimeFormat>();

function dated(date: Date, locale: string | undefined, timeZone: string | undefined, options: Intl.DateTimeFormatOptions) {
  const key = `${locale}/${timeZone}/${JSON.stringify(options)}`;
  let format = dates.get(key);
  if (!format) {
    format = new Intl.DateTimeFormat(locale, { ...options, timeZone });
    dates.set(key, format);
  }
  return format.format(date);
}

/** A period in full: "Dec 17, 2026", with its hour when the periods are hours. */
export function periodLabel(start: string, hourly: boolean, locale?: string, timeZone?: string): string {
  return dated(new Date(start), locale, timeZone, hourly ? { dateStyle: 'medium', timeStyle: 'short' } : { dateStyle: 'medium' });
}

/** A period under the graph: "9:00 AM" for an hour, "Dec 17" for a day. */
export function axisLabel(start: string, hourly: boolean, locale?: string, timeZone?: string): string {
  return dated(new Date(start), locale, timeZone, hourly ? { timeStyle: 'short' } : { month: 'short', day: 'numeric' });
}
