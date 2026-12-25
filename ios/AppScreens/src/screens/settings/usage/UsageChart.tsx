// The graph of Settings › Usage (`UsageChart` in UsageView.swift): one bar a period, a piece of
// it for each provider shown, drawn with plain views. There are no axes: the first and the last
// period are named under the bars, and the period under a finger is named in full.
import { useMemo, useState } from 'react';
import { StyleSheet, View } from 'react-native';
import type { ColorValue, GestureResponderEvent } from 'react-native';

import type { Usage } from '../../../../contract/bridge';
import { corner, isRTL, palette, sans, wash } from '../../../theme';
import { Txt } from '../../../ui';
import { LabeledRow } from '../shared';
import { axisLabel, formatMetric, noTotals, periodLabel } from './format';
import type { Metric } from './format';
import { bars, providerName } from './usage';

/** How much of a period's place its bar fills. */
const barShare = 0.8;

/** A provider's shade, by its place among all the period's providers, so hiding one moves no other. */
export function tone(id: string, ids: readonly string[]): ColorValue {
  const shades = [palette.text, palette.muted, palette.accentMuted, palette.secondary, wash('muted', 0.6)];
  return shades[Math.max(0, ids.indexOf(id)) % shades.length]!;
}

export function UsageChart({
  periods,
  providers,
  colors,
  metric,
  hourly,
  height,
}: {
  periods: Usage['periods'];
  /** The providers drawn, bottom first. */
  providers: readonly string[];
  /** Every provider of the period, which decides each one's shade. */
  colors: readonly string[];
  metric: Metric;
  hourly: boolean;
  height: number;
}) {
  const [selected, setSelected] = useState<number | null>(null);
  const [width, setWidth] = useState(0);
  const drawn = useMemo(() => bars(periods, providers, metric), [periods, providers, metric]);
  const place = drawn.length > 0 ? width / drawn.length : 0;
  const radius = Math.min(corner.small, (place * barShare) / 2);
  const first = periods[0];
  const last = periods[periods.length - 1];
  const chosen = selected === null ? undefined : periods[selected];

  // The period under the finger, while it is down.
  const touch = (event: GestureResponderEvent) => {
    if (place <= 0) return;
    const index = Math.min(drawn.length - 1, Math.max(0, Math.floor(event.nativeEvent.locationX / place)));
    setSelected(isRTL() ? drawn.length - 1 - index : index);
  };
  const release = () => setSelected(null);

  return (
    <View style={styles.chart}>
      <View style={[styles.bars, { height }]} onLayout={(event) => setWidth(event.nativeEvent.layout.width)}>
        {drawn.map((bar, index) => (
          <View
            key={bar.start}
            style={[
              styles.place,
              { paddingHorizontal: (place * (1 - barShare)) / 2 },
              selected !== null && selected !== index && styles.dimmed,
            ]}
          >
            {/* The first provider is at the bottom. */}
            {[...bar.pieces].reverse().map((piece) => (
              <View
                key={piece.provider}
                accessible
                accessibilityLabel={`${periodLabel(bar.start, hourly)}, ${providerName(piece.provider)}`}
                accessibilityValue={{ text: formatMetric(metric, piece.totals ?? noTotals) }}
                style={{
                  height: `${piece.height * 100}%`,
                  backgroundColor: tone(piece.provider, colors),
                  borderRadius: radius,
                  borderCurve: 'continuous',
                }}
              />
            ))}
          </View>
        ))}
        {/* Takes the touches over the bars. A scroll that starts here takes over, and nothing stays selected. */}
        <View
          style={StyleSheet.absoluteFill}
          onStartShouldSetResponder={() => true}
          onResponderGrant={touch}
          onResponderMove={touch}
          onResponderRelease={release}
          onResponderTerminate={release}
        />
      </View>
      {first && last ? (
        <View style={styles.axis}>
          <Txt font={sans('caption1')} color={palette.muted} tabular>
            {axisLabel(first.start, hourly)}
          </Txt>
          <Txt font={sans('caption1')} color={palette.muted} tabular>
            {axisLabel(last.start, hourly)}
          </Txt>
        </View>
      ) : null}
      {chosen ? (
        <LabeledRow
          label={periodLabel(chosen.start, hourly)}
          value={formatMetric(metric, chosen.total)}
          font={sans('footnote', 'medium')}
          valueColor={wash('text', 0.5)}
          tabular
        />
      ) : null}
    </View>
  );
}

const styles = StyleSheet.create({
  chart: { gap: 8, alignSelf: 'stretch' },
  bars: { flexDirection: 'row', alignItems: 'flex-end' },
  place: { flex: 1, height: '100%', justifyContent: 'flex-end' },
  dimmed: { opacity: 0.45 },
  axis: { flexDirection: 'row', justifyContent: 'space-between' },
});
