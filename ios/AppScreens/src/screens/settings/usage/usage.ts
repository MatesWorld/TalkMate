// What Settings › Usage says and in which order, as plain functions (`UsageView.swift`).
import type { Usage, UsageTotals } from '../../../../contract/bridge';
import type { PrefValue } from '../../../../contract/bridge';
import { formatCount, metrics, metricValue } from './format';
import type { Metric } from './format';

export const windows = [1, 7, 30, 90] as const;
export type Days = (typeof windows)[number];

/** What the page keeps between visits, under the keys the Swift page used. */
export type UsagePrefs = { days: Days; metric: Metric; hidden: string[] };

/** A value never saved, or one this page cannot read, is what the page starts with. */
export function readPrefs(values: Record<string, PrefValue | undefined>): UsagePrefs {
  const days = windows.find((window) => window === values['usage.days']) ?? 30;
  const metric = metrics.find((name) => name === values['usage.metric']) ?? 'Requests';
  const saved = values['usage.hiddenProviders'];
  return { days, metric, hidden: typeof saved === 'string' ? saved.split(',').filter(Boolean) : [] };
}

/** The providers left out, as they are saved: sorted, with commas between. */
export const savedHidden = (hidden: readonly string[]) => [...hidden].sort().join(',');

/** Only a refresh of the same period and providers may keep the previous figures. */
export type UsageResult = { days: Days; hidden: string; usage?: Usage; failed: boolean };

export function currentUsage(result: UsageResult | undefined, days: Days, hidden: string) {
  return result?.days === days && result.hidden === hidden ? result : undefined;
}

/** A provider's hidden state turned over. */
export function toggled(hidden: readonly string[], id: string): string[] {
  return hidden.includes(id) ? hidden.filter((other) => other !== id) : [...hidden, id].sort();
}

const apis: Record<string, string> = { openai_api: 'OpenAI', gemini_api: 'Gemini', claude_api: 'Claude' };
const plans: Record<string, string> = {
  codex: 'Codex',
  claude_code: 'Claude Code',
  chatgpt: 'ChatGPT',
  antigravity: 'Antigravity',
};

/** A provider by the name people know it by. One this page has not heard of keeps its id. */
export function providerName(id: string): string {
  const api = apis[id];
  return api ? `${api} API` : (plans[id] ?? id);
}

/** Every provider of the period in a fixed order, which is also the order of their shades. */
export const providerIds = (usage: Pick<Usage, 'providers'>) => Object.keys(usage.providers).sort();

/** The line under the big figure. */
export function headlineDetail(metric: Metric, totals: UsageTotals, locale?: string): string {
  if (metric === 'Requests') return 'Cloud requests';
  const requests = `${formatCount(totals.requests, locale)} ${totals.requests === 1 ? 'request' : 'requests'}`;
  return `${requests} · ${metric === 'Cost' ? 'API estimate' : metric}`;
}

/** A total's label: a cost is always called an estimate. */
export const metricLabel = (metric: Metric) => (metric === 'Cost' ? 'API estimate' : metric);

/** Over the graph on a wide page: "Daily cost". */
export const graphTitle = (metric: Metric, hourly: boolean) => `${hourly ? 'Hourly' : 'Daily'} ${metric.toLowerCase()}`;

/** What stands in for the graph when there is nothing to draw. */
export function emptyMessage(metric: Metric, usage: Pick<Usage, 'providers' | 'total'>): string {
  if (Object.keys(usage.providers).length === 0) return 'No cloud activity in this period.';
  if (usage.total.requests === 0) return 'Tap a provider to show its usage.';
  switch (metric) {
    case 'Cost':
      return 'No priced API requests in this period.';
    case 'Minutes':
      return 'No cloud transcription in this period.';
    case 'Tokens':
      return 'No token counts available for these requests.';
    case 'Requests':
      return 'No requests in this period.';
  }
}

type Model = Usage['models'][number];

/** What a model was used for. */
export function activity(model: Pick<Model, 'speech' | 'includesCleanup'>): string {
  if (model.includesCleanup) return 'Transcription + AI Text Cleanup';
  return model.speech ? 'Transcription' : 'AI Text Cleanup';
}

const compare = (a: string, b: string) => (a < b ? -1 : a > b ? 1 : 0);

/** The models with the most of the metric first. Equal ones go by provider, name, then use. */
export function sortedModels(models: readonly Model[], metric: Metric): Model[] {
  return [...models].sort((a, b) => {
    const [left, right] = [metricValue(metric, a.total), metricValue(metric, b.total)];
    if (left !== right) return right - left;
    return compare(a.provider, b.provider) || compare(a.name, b.name) || compare(activity(a), activity(b));
  });
}

/** A row of the breakdown by model: the model, or its provider when the model has no name. */
export const modelTitle = (model: Pick<Model, 'name' | 'provider'>) => model.name || providerName(model.provider);
export const modelDetail = (model: Model) => `${providerName(model.provider)} · ${activity(model)}`;

/** The periods that had requests, newest first. */
export const activePeriods = (usage: Pick<Usage, 'periods'>) =>
  [...usage.periods].reverse().filter((period) => period.total.requests > 0);

/** How much of the whole this is, from 0 to 1 and beyond. Nothing when the whole is nothing. */
export function share(metric: Metric, totals: UsageTotals, overall: UsageTotals): number | null {
  const whole = metricValue(metric, overall);
  return whole > 0 ? metricValue(metric, totals) / whole : null;
}

/** One period's bar: a piece for each provider shown, bottom first, as a share of the tallest bar. */
export function bars(
  periods: Usage['periods'],
  providers: readonly string[],
  metric: Metric,
): { start: string; pieces: { provider: string; totals: UsageTotals | undefined; height: number }[] }[] {
  const value = (totals: UsageTotals | undefined) => (totals ? Math.max(0, metricValue(metric, totals)) : 0);
  const heights = periods.map((period) => providers.map((provider) => value(period.providers[provider])));
  const tallest = Math.max(0, ...heights.map((pieces) => pieces.reduce((sum, piece) => sum + piece, 0)));
  return periods.map((period, index) => ({
    start: period.start,
    pieces: providers.map((provider, place) => ({
      provider,
      totals: period.providers[provider],
      height: tallest > 0 ? heights[index]![place]! / tallest : 0,
    })),
  }));
}

/** Rows of a grid with `columns` cells in each. */
export function inRows<T>(items: readonly T[], columns: number): T[][] {
  const rows: T[][] = [];
  for (let index = 0; index < items.length; index += columns) rows.push(items.slice(index, index + columns));
  return rows;
}
