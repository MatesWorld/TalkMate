import { expect, test } from 'bun:test';

import examples from '../../../../contract/examples.json';
import type { Usage } from '../../../../contract/bridge';
import { noTotals } from './format';
import {
  activePeriods,
  activity,
  bars,
  currentUsage,
  emptyMessage,
  graphTitle,
  headlineDetail,
  inRows,
  modelDetail,
  modelTitle,
  providerIds,
  providerName,
  readPrefs,
  savedHidden,
  share,
  sortedModels,
  toggled,
} from './usage';

const usage = examples.methods['usage.get'][0]!.result as Usage;
const model = (provider: string, name: string, requests: number, speech = false, includesCleanup = false) => ({
  provider,
  name,
  speech,
  includesCleanup,
  total: { ...noTotals, requests },
});

test('reads what was saved, and starts as the Swift page did', () => {
  expect(readPrefs({})).toEqual({ days: 30, metric: 'Requests', hidden: [] });
  expect(readPrefs({ 'usage.days': 7, 'usage.metric': 'Cost', 'usage.hiddenProviders': 'codex,openai_api' })).toEqual({
    days: 7,
    metric: 'Cost',
    hidden: ['codex', 'openai_api'],
  });
  expect(readPrefs({ 'usage.days': 12, 'usage.metric': 'cost', 'usage.hiddenProviders': '' })).toEqual({
    days: 30,
    metric: 'Requests',
    hidden: [],
  });
});

test('hides and shows a provider, saved in order', () => {
  expect(toggled(['openai_api'], 'codex')).toEqual(['codex', 'openai_api']);
  expect(toggled(['codex', 'openai_api'], 'codex')).toEqual(['openai_api']);
  expect(savedHidden(['openai_api', 'codex'])).toBe('codex,openai_api');
  expect(savedHidden([])).toBe('');
});

test('names providers', () => {
  expect(providerName('openai_api')).toBe('OpenAI API');
  expect(providerName('claude_code')).toBe('Claude Code');
  expect(providerName('something_new')).toBe('something_new');
  expect(providerIds({ providers: { openai_api: noTotals, claude_api: noTotals, codex: noTotals } })).toEqual([
    'claude_api',
    'codex',
    'openai_api',
  ]);
});

test('the line under the figure counts requests and calls a cost an estimate', () => {
  expect(headlineDetail('Requests', { ...noTotals, requests: 41 }, 'en-US')).toBe('Cloud requests');
  expect(headlineDetail('Cost', { ...noTotals, requests: 1 }, 'en-US')).toBe('1 request · API estimate');
  expect(headlineDetail('Tokens', { ...noTotals, requests: 1200 }, 'en-US')).toBe('1,200 requests · Tokens');
  expect(graphTitle('Cost', false)).toBe('Daily cost');
  expect(graphTitle('Requests', true)).toBe('Hourly requests');
});

test('says why there is no graph', () => {
  const some = { openai_api: noTotals };
  expect(emptyMessage('Cost', { providers: {}, total: noTotals })).toBe('No cloud activity in this period.');
  expect(emptyMessage('Cost', { providers: some, total: noTotals })).toBe('Tap a provider to show its usage.');
  const total = { ...noTotals, requests: 3 };
  expect(emptyMessage('Cost', { providers: some, total })).toBe('No priced API requests in this period.');
  expect(emptyMessage('Minutes', { providers: some, total })).toBe('No cloud transcription in this period.');
  expect(emptyMessage('Tokens', { providers: some, total })).toBe('No token counts available for these requests.');
});

test('lists models by the metric, then by provider, name and use', () => {
  const models = [
    model('openai_api', 'b', 2),
    model('gemini_api', 'a', 2, true, true),
    model('openai_api', 'a', 2, true),
    model('openai_api', 'a', 2),
    model('claude_api', '', 9),
  ];
  expect(sortedModels(models, 'Requests').map((item) => `${modelTitle(item)}: ${modelDetail(item)}`)).toEqual([
    'Claude API: Claude API · AI Text Cleanup',
    'a: Gemini API · Transcription + AI Text Cleanup',
    'a: OpenAI API · AI Text Cleanup',
    'a: OpenAI API · Transcription',
    'b: OpenAI API · AI Text Cleanup',
  ]);
  expect(activity({ speech: true, includesCleanup: true })).toBe('Transcription + AI Text Cleanup');
});

test('lists the periods with requests, newest first', () => {
  const starts = activePeriods(usage).map((period) => period.start);
  expect(starts[0]! > starts[1]!).toBe(true);
  expect(starts).not.toContain('2026-12-18T00:00:00Z');
});

test('a share of nothing is nothing', () => {
  expect(share('Requests', { ...noTotals, requests: 5 }, { ...noTotals, requests: 20 })).toBe(0.25);
  expect(share('Cost', { ...noTotals, cost: 1 }, noTotals)).toBeNull();
});

test('bars are measured against the tallest, with a piece for each provider shown', () => {
  const drawn = bars(usage.periods, ['gemini_api', 'openai_api'], 'Requests');
  expect(drawn).toHaveLength(usage.periods.length);
  expect(drawn[0]!.pieces.map((piece) => piece.provider)).toEqual(['gemini_api', 'openai_api']);
  const heights = drawn.map((bar) => bar.pieces.reduce((sum, piece) => sum + piece.height, 0));
  expect(Math.max(...heights)).toBeCloseTo(1);
  // A day with no requests has pieces of no height.
  expect(heights[1]).toBe(0);
  expect(bars(usage.periods, [], 'Requests')[0]!.pieces).toEqual([]);
});

test('a grid fills its rows in order', () => {
  expect(inRows([1, 2, 3, 4], 2)).toEqual([
    [1, 2],
    [3, 4],
  ]);
  expect(inRows([1, 2, 3, 4], 4)).toEqual([[1, 2, 3, 4]]);
  expect(inRows([1, 2, 3], 1)).toEqual([[1], [2], [3]]);
});

test('a failed refresh keeps totals only for the matching period and providers', () => {
  const result = { days: 7, hidden: 'claude_api', usage, failed: true } as const;
  expect(currentUsage(result, 7, 'claude_api')).toEqual(result);
  expect(currentUsage(result, 1, 'claude_api')).toBeUndefined();
  expect(currentUsage(result, 7, '')).toBeUndefined();
  expect(currentUsage(undefined, 7, '')).toBeUndefined();
});

test('the screenshot requests the period and providers its figures describe', () => {
  const { days, hidden } = readPrefs(examples.methods['prefs.get'][0]!.result.values);
  expect(examples.methods['usage.get'][0]!.params).toEqual({ days, hidden });
});
