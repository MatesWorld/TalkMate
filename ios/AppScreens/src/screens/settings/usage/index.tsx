// Settings › Usage: this device's cloud requests over a day, a week, a month or three, as
// requests, minutes, tokens or an estimate of their cost (`UsageView.swift`). The app sums
// them; this page chooses the period and the metric, draws them and writes the figures.
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  ActivityIndicator,
  AppState,
  RefreshControl,
  ScrollView,
  StyleSheet,
  View,
  useWindowDimensions,
} from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';

import type { Usage as UsageValue, UsageTotals } from '../../../../contract/bridge';
import { useBridge, useSnapshot } from '../../../bridge';
import { card, palette, sans, useTextSize, wash } from '../../../theme';
import { Divider, Icon, Press, ProgressBar, SegmentedChoice, Txt, UndoBanner } from '../../../ui';
import { PlanUsage } from '../ChatGPTCard';
import { LabeledRow } from '../shared';
import { formatCount, formatMetric, formatShare, metrics, metricValue, noTotals, periodLabel } from './format';
import type { Metric } from './format';
import {
  activePeriods,
  currentUsage,
  emptyMessage,
  graphTitle,
  headlineDetail,
  inRows,
  metricLabel,
  modelDetail,
  modelTitle,
  providerIds,
  providerName,
  readPrefs,
  savedHidden,
  share,
  sortedModels,
  toggled,
  windows,
} from './usage';
import type { Days, UsagePrefs, UsageResult } from './usage';
import { tone, UsageChart } from './UsageChart';

const prefKeys = ['usage.days', 'usage.metric', 'usage.hiddenProviders'];
const metricOptions = metrics.map((metric) => ({ id: metric, title: metric }));
const windowOptions = windows.map((days) => ({
  id: String(days),
  title: days === 1 ? '24h' : `${days}d`,
  spoken: days === 1 ? 'Last 24 hours' : `Last ${days} days`,
}));
/** The width from which the page sets its two halves side by side. */
const wideFrom = 740;

/**
 * The usage of a period. It is asked for when the page shows, when TalkMate comes back, when
 * the period or the providers change and when newer prices arrive, and once a minute so the
 * period keeps ending now. Only a refresh keeps the current figures.
 */
function useUsage(days: Days, hidden: readonly string[], ready: boolean) {
  const bridge = useBridge();
  const [result, setResult] = useState<UsageResult>();
  const latest = useRef(0);
  const asked = savedHidden(hidden);

  const load = useCallback(
    (quiet = false) => {
      const mine = ++latest.current;
      return bridge.call('usage.get', { days, hidden: asked.split(',').filter(Boolean) }).then(
        (value) => {
          if (mine !== latest.current) return;
          setResult({ days, hidden: asked, usage: value, failed: false });
        },
        () => {
          if (mine !== latest.current) return;
          setResult((previous) => {
            const current = currentUsage(previous, days, asked);
            if (quiet && current?.usage) return current;
            return { days, hidden: asked, usage: current?.usage, failed: true };
          });
        },
      );
    },
    [bridge, days, asked],
  );

  useEffect(() => {
    if (!ready) return;
    let minute: ReturnType<typeof setInterval> | undefined;
    const stop = () => clearInterval(minute);
    const start = () => {
      stop();
      void load();
      minute = setInterval(() => void load(true), 60_000);
    };
    if (AppState.currentState === 'active') start();
    const state = AppState.addEventListener('change', (next) => (next === 'active' ? start() : stop()));
    const prices = bridge.on('usage.pricesChanged', () => void load(true));
    return () => {
      stop();
      state.remove();
      prices();
      // An answer on its way is for a page that has moved on.
      latest.current++;
    };
  }, [ready, load, bridge]);

  const current = currentUsage(result, days, asked);
  return { usage: current?.usage, failed: current?.failed ?? false, reload: load };
}

export function Usage() {
  const bridge = useBridge();
  const insets = useSafeAreaInsets();
  const { accessibility } = useTextSize();
  const saved = useSnapshot('prefs.get', { params: { keys: prefKeys } });
  // A connected ChatGPT plan is limited at OpenAI, so the page leads there.
  const api = useSnapshot('api.get', { changed: 'api.changed' });
  const plan = api.data?.chatgpt?.status === 'connected' ? api.data.chatgpt : null;
  // What was chosen on this visit. A choice the app could not keep still holds until the page closes.
  const [chosen, setChosen] = useState<Partial<UsagePrefs>>({});
  const prefs = useMemo(() => ({ ...readPrefs(saved.data?.values ?? {}), ...chosen }), [saved.data, chosen]);
  const { days, metric, hidden } = prefs;
  const [byTime, setByTime] = useState(false);
  const [wide, setWide] = useState(useWindowDimensions().width >= wideFrom);
  const [refreshing, setRefreshing] = useState(false);
  // Without the saved choices the page starts as it does the first time.
  const { usage, failed, reload } = useUsage(days, hidden, saved.data !== undefined || saved.failed);

  const hourly = days === 1;
  const sideBySide = wide && !accessibility;

  const keep = (choice: Partial<UsagePrefs>, key: string, value: string | number) => {
    setChosen((current) => ({ ...current, ...choice }));
    void bridge.call('prefs.set', { key, value }).catch(() => {});
  };
  const refresh = () => {
    setRefreshing(true);
    void reload().finally(() => setRefreshing(false));
  };

  const metricPicker = (
    <View style={sideBySide && styles.fill} accessibilityLabel="Usage metric">
      <SegmentedChoice
        value={metric}
        options={metricOptions}
        onChange={(next) => keep({ metric: next }, 'usage.metric', next)}
      />
    </View>
  );
  const windowPicker = (
    <View style={sideBySide && styles.fill} accessibilityLabel="Usage period">
      <SegmentedChoice
        value={String(days)}
        options={windowOptions}
        onChange={(next) => {
          const picked = windows.find((window) => String(window) === next) ?? 30;
          keep({ days: picked }, 'usage.days', picked);
        }}
      />
    </View>
  );

  return (
    <View style={styles.canvas} onLayout={(event) => setWide(event.nativeEvent.layout.width >= wideFrom)}>
      <ScrollView
        contentInsetAdjustmentBehavior="automatic"
        contentContainerStyle={styles.content}
        refreshControl={<RefreshControl refreshing={refreshing} onRefresh={refresh} tintColor={palette.muted} />}
      >
        <View style={styles.column}>
          {sideBySide ? (
            <View style={styles.pickers}>
              {windowPicker}
              {metricPicker}
            </View>
          ) : (
            <>
              {metricPicker}
              {windowPicker}
            </>
          )}
          {failed ? (
            <Press feel="plain" dim={0.6} onPress={() => void reload()} style={styles.retry}>
              <Txt font={sans('body')} color={palette.accent} align="center">
                Couldn’t load usage. Try again
              </Txt>
            </Press>
          ) : null}
          {usage ? (
            <>
              <Overview
                usage={usage}
                metric={metric}
                hourly={hourly}
                hidden={hidden}
                sideBySide={sideBySide}
                chartKey={`${metric}-${days}-${savedHidden(hidden)}`}
                onToggle={(id) => {
                  const next = toggled(hidden, id);
                  keep({ hidden: next }, 'usage.hiddenProviders', savedHidden(next));
                }}
              />
              {usage.total.requests > 0 ? (
                <>
                  <Totals total={usage.total} columns={accessibility ? 1 : sideBySide ? 4 : 2} />
                  <Breakdown usage={usage} metric={metric} hourly={hourly} byTime={byTime} onByTime={setByTime} />
                </>
              ) : null}
              <Txt font={sans('footnote')} color={palette.muted} tabular>
                Only completed cloud requests from TalkMate and its keyboard on this device are included. API costs use
                standard USD rates and exclude subscriptions and unpriced models.
              </Txt>
              {plan ? <PlanUsage plan={plan} /> : null}
            </>
          ) : !failed ? (
            <View style={styles.loading}>
              <ActivityIndicator />
            </View>
          ) : null}
        </View>
      </ScrollView>
      <View style={[styles.banner, { bottom: insets.bottom }]} pointerEvents="box-none">
        <UndoBanner />
      </View>
    </View>
  );
}

/** The period's figure, its graph and its providers: one card, or two side by side on a wide page. */
function Overview({
  usage,
  metric,
  hourly,
  hidden,
  sideBySide,
  chartKey,
  onToggle,
}: {
  usage: UsageValue;
  metric: Metric;
  hourly: boolean;
  hidden: readonly string[];
  sideBySide: boolean;
  /** Changes with what the graph draws, so a period selected in the last graph is let go. */
  chartKey: string;
  onToggle: (id: string) => void;
}) {
  const ids = useMemo(() => providerIds(usage), [usage]);
  const shown = useMemo(() => ids.filter((id) => !hidden.includes(id)), [ids, hidden]);
  const height = sideBySide ? 260 : 156;

  const headline = (
    <View style={styles.headline} accessible>
      <Txt font={sans('largeTitle', 'medium')} lines={1} shrink={0.6} tabular>
        {formatMetric(metric, usage.total)}
      </Txt>
      <Txt font={sans('subheadline')} color={palette.muted} tabular>
        {headlineDetail(metric, usage.total)}
      </Txt>
    </View>
  );
  const graph =
    metricValue(metric, usage.total) > 0 ? (
      <UsageChart
        key={chartKey}
        periods={usage.periods}
        providers={shown}
        colors={ids}
        metric={metric}
        hourly={hourly}
        height={height}
      />
    ) : (
      <View style={[styles.empty, { minHeight: height }]}>
        <Txt font={sans('subheadline')} color={palette.muted} align="center">
          {emptyMessage(metric, usage)}
        </Txt>
      </View>
    );
  const providers = (
    <View>
      {ids.map((id) => {
        const off = hidden.includes(id);
        return (
          <Press
            key={id}
            feel="plain"
            dim={0.6}
            onPress={() => onToggle(id)}
            accessibilityValue={{ text: off ? 'Hidden' : 'Included' }}
            accessibilityHint={off ? 'Show this provider' : 'Hide this provider'}
          >
            <View style={[styles.provider, off && styles.hidden]}>
              <View style={[styles.dot, { backgroundColor: tone(id, ids) }]} />
              <Txt font={sans('subheadline')} style={[styles.fill, off && styles.struck]}>
                {providerName(id)}
              </Txt>
              <Txt font={sans('subheadline', 'medium')} tabular>
                {formatMetric(metric, usage.providers[id] ?? noTotals)}
              </Txt>
            </View>
          </Press>
        );
      })}
    </View>
  );

  if (!sideBySide) {
    return (
      <View style={[styles.panel, card()]}>
        {headline}
        {graph}
        {providers}
      </View>
    );
  }
  return (
    <View style={styles.halves}>
      <View style={[styles.panel, styles.fill, card()]}>
        {headline}
        {providers}
      </View>
      <View style={[styles.panel, styles.fill, card()]}>
        <Txt font={sans('subheadline', 'medium')}>{graphTitle(metric, hourly)}</Txt>
        {graph}
      </View>
    </View>
  );
}

function SectionTitle({ title }: { title: string }) {
  return (
    <Txt font={sans('title3', 'medium')} accessibilityRole="header">
      {title}
    </Txt>
  );
}

/** A figure's parts, as `LabeledContent` writes them: the name, then the figure in a quieter shade. */
function Detail({ label, value }: { label: string; value: string }) {
  return <LabeledRow label={label} value={value} font={sans('footnote')} valueColor={wash('text', 0.5)} tabular />;
}

/** Where the tokens went: what was read fresh, what was read from the cache, what was written. */
function TokenDetails({ totals }: { totals: UsageTotals }) {
  return (
    <>
      <Detail label="Uncached input" value={formatCount(totals.input - totals.cached)} />
      <Detail label="Cached input" value={formatCount(totals.cached)} />
      <Detail label="Output" value={formatCount(totals.output)} />
    </>
  );
}

/** Every metric for the whole period, in a grid, over the tokens' parts. */
function Totals({ total, columns }: { total: UsageTotals; columns: number }) {
  return (
    <View style={styles.section}>
      <SectionTitle title="Totals" />
      <View style={[styles.panel, card()]}>
        <View style={styles.grid}>
          {inRows(metrics, columns).map((row) => (
            <View key={row[0]} style={styles.gridRow}>
              {row.map((metric) => (
                <View key={metric} style={styles.cell} accessible>
                  <Txt font={sans('footnote')} color={palette.muted}>
                    {metricLabel(metric)}
                  </Txt>
                  <Txt font={sans('title2', 'medium')} lines={1} shrink={0.6} tabular>
                    {formatMetric(metric, total)}
                  </Txt>
                </View>
              ))}
            </View>
          ))}
        </View>
        {total.input + total.output > 0 ? (
          <>
            <Divider />
            <View style={styles.details}>
              <TokenDetails totals={total} />
            </View>
            {total.estimated ? (
              <Txt font={sans('footnote')} color={palette.muted}>
                ≈ includes text token estimates where the provider didn’t return counts.
              </Txt>
            ) : null}
          </>
        ) : null}
      </View>
    </View>
  );
}

/** The period by model, or by hour or day: one row each, which opens to every metric. */
function Breakdown({
  usage,
  metric,
  hourly,
  byTime,
  onByTime,
}: {
  usage: UsageValue;
  metric: Metric;
  hourly: boolean;
  byTime: boolean;
  onByTime: (byTime: boolean) => void;
}) {
  const options = [
    { id: 'model', title: 'Model' },
    { id: 'time', title: hourly ? 'Hour' : 'Day' },
  ];
  return (
    <View style={styles.section}>
      <View style={styles.breakdownTitle}>
        <SectionTitle title="Breakdown" />
        <View style={styles.breakdownChoice} accessibilityLabel="Breakdown">
          <SegmentedChoice
            value={byTime ? 'time' : 'model'}
            options={options}
            onChange={(next) => onByTime(next === 'time')}
          />
        </View>
      </View>
      <View style={[styles.rows, card()]}>
        {byTime
          ? activePeriods(usage).map((period) => (
              <UsageRow
                key={period.start}
                title={periodLabel(period.start, hourly)}
                metric={metric}
                totals={period.total}
                overall={usage.total}
              />
            ))
          : sortedModels(usage.models, metric).map((model) => (
              <UsageRow
                key={`${model.provider}/${model.name}/${model.speech}/${model.includesCleanup}`}
                title={modelTitle(model)}
                detail={modelDetail(model)}
                metric={metric}
                totals={model.total}
                overall={usage.total}
              />
            ))}
      </View>
    </View>
  );
}

/** A row of the breakdown, as a `DisclosureGroup`: its figure and its share, opening to every metric. */
function UsageRow({
  title,
  detail,
  metric,
  totals,
  overall,
}: {
  title: string;
  detail?: string;
  metric: Metric;
  totals: UsageTotals;
  overall: UsageTotals;
}) {
  const [open, setOpen] = useState(false);
  const part = share(metric, totals, overall);
  return (
    <View style={styles.row}>
      <Press
        feel="plain"
        dim={0.6}
        onPress={() => setOpen(!open)}
        accessibilityState={{ expanded: open }}
        style={styles.rowHead}
      >
        <View style={styles.rowLabel}>
          <View style={styles.rowTitle}>
            <Txt font={sans('subheadline', 'medium')} style={styles.fill}>
              {title}
            </Txt>
            <Txt font={sans('subheadline', 'medium')} tabular>
              {formatMetric(metric, totals)}
            </Txt>
          </View>
          {detail ? (
            <Txt font={sans('footnote')} color={palette.muted}>
              {detail}
            </Txt>
          ) : null}
          {part !== null ? (
            <View style={styles.share}>
              <View style={styles.fill}>
                <ProgressBar value={Math.min(1, part)} />
              </View>
              <Txt font={sans('caption1')} color={palette.muted} tabular>
                {formatShare(part, 1)}
              </Txt>
            </View>
          ) : null}
        </View>
        <Icon name="chevron-right" size={14} color={palette.accent} style={open ? styles.turned : undefined} />
      </Press>
      {open ? (
        <View style={styles.rowDetails}>
          {metrics.map((item) => (
            <Detail key={item} label={item} value={formatMetric(item, totals)} />
          ))}
          {totals.input + totals.output > 0 ? <TokenDetails totals={totals} /> : null}
        </View>
      ) : null}
    </View>
  );
}

const styles = StyleSheet.create({
  fill: { flex: 1 },
  canvas: { flex: 1, backgroundColor: palette.canvas },
  content: { paddingHorizontal: 16, paddingTop: 8, paddingBottom: 24, alignItems: 'center' },
  // Wider than a settings page's column: the wide layout needs the room.
  column: { width: '100%', maxWidth: 1080, gap: 16 },
  banner: { position: 'absolute', left: 0, right: 0, height: 0 },
  pickers: { flexDirection: 'row', gap: 12 },
  retry: { minHeight: 44, alignItems: 'center', justifyContent: 'center' },
  loading: { minHeight: 156, alignItems: 'center', justifyContent: 'center' },
  panel: { padding: 16, gap: 16 },
  halves: { flexDirection: 'row', alignItems: 'flex-start', gap: 16 },
  headline: { gap: 3 },
  empty: { alignItems: 'center', justifyContent: 'center' },
  provider: { flexDirection: 'row', alignItems: 'center', gap: 10, minHeight: 44 },
  hidden: { opacity: 0.5 },
  struck: { textDecorationLine: 'line-through' },
  dot: { width: 9, height: 9, borderRadius: 4.5 },
  section: { gap: 10 },
  grid: { gap: 18 },
  gridRow: { flexDirection: 'row', gap: 8 },
  cell: { flex: 1, gap: 4 },
  details: { gap: 8 },
  breakdownTitle: { flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', gap: 8 },
  breakdownChoice: { flex: 1, maxWidth: 160 },
  rows: { paddingHorizontal: 16 },
  row: { paddingVertical: 12 },
  rowHead: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  rowLabel: { flex: 1, gap: 6 },
  rowTitle: { flexDirection: 'row', alignItems: 'baseline', gap: 4 },
  share: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  turned: { transform: [{ rotate: '90deg' }] },
  rowDetails: { gap: 8, paddingVertical: 10 },
});
