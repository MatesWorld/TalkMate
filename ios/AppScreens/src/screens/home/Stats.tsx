import { StyleSheet, View } from 'react-native';

import type { Day, DictationStats } from '../../../contract/bridge';
import { card, corner, palette, sans, wash } from '../../theme';
import { Divider, Eyebrow, Icon, Press, Txt } from '../../ui';
import {
  barHeight,
  count,
  dictationsText,
  heatLevel,
  monthLabels,
  plotHeight,
  rowLabels,
  weekColumns,
  weekdayLetter,
} from './numbers';

/** What VoiceOver skips: the cards' numbers say what the drawings show. */
const hidden = { accessibilityElementsHidden: true, importantForAccessibility: 'no-hide-descendants' } as const;

/**
 * The desktop's stats rail: today, the last seven days, and the streak, each on its own card.
 * `cell`, a larger calendar cell, puts the streak beside the other two, for a portrait iPad.
 */
export function StatsColumn({ stats, onUsage, cell }: { stats: DictationStats; onUsage: () => void; cell?: number }) {
  const wide = cell !== undefined;
  const today = (
    <View style={styles.card}>
      <StatLine title="Today" words={stats.today.words} dictations={stats.today.dictations} />
    </View>
  );
  const week = (
    <View style={[styles.card, wide && styles.fill]}>
      <StatLine title="Last 7 days" words={stats.weekWords} dictations={stats.weekDictations} />
      <WeekBars days={stats.week} />
      <View style={styles.rule}>
        <Divider />
      </View>
      <Press feel="plain" onPress={onUsage} style={styles.usage}>
        <Txt font={sans('subheadline', 'medium')} style={styles.fill}>
          Cloud usage
        </Txt>
        <Icon name="chevron-right" size={15} color={palette.muted} />
      </Press>
    </View>
  );
  const streak = (
    <View style={[styles.card, wide && styles.fill]}>
      <View style={styles.streak}>
        <Txt font={sans('title3', 'medium')} tracking={-0.16} style={styles.fill}>
          {stats.currentStreak}-day streak
        </Txt>
        <Txt font={sans('caption1', 'medium')} color={palette.whisper} tabular>
          Best {stats.bestStreak}
        </Txt>
      </View>
      <View style={[styles.calendar, wide && styles.fill]}>
        <Heatmap days={stats.activity} cell={cell ?? narrowCell} />
        <HeatmapKey />
      </View>
    </View>
  );
  if (wide) {
    return (
      <View style={styles.pair}>
        <View style={[styles.column, styles.fill]}>
          {today}
          {week}
        </View>
        <View style={styles.fill}>{streak}</View>
      </View>
    );
  }
  return (
    <View style={styles.column}>
      {today}
      {week}
      {streak}
    </View>
  );
}

function StatLine({ title, words, dictations }: { title: string; words: number; dictations: number }) {
  const said = dictationsText(dictations);
  return (
    <View accessible accessibilityLabel={`${title}, ${count(words)} words, ${said}`}>
      <Eyebrow text={title} />
      <View style={styles.words}>
        <Txt font={sans('title1', 'semibold')} tracking={-0.42} tabular>
          {count(words)}
        </Txt>
        <Txt font={sans('subheadline')} color={palette.muted}>
          words
        </Txt>
      </View>
      <Txt font={sans('footnote')} color={palette.muted} style={styles.dictations}>
        {said}
      </Txt>
    </View>
  );
}

/** Seven bars, oldest first: today in bright green and every other day in soft green, once they have words. */
function WeekBars({ days }: { days: readonly Day[] }) {
  const most = Math.max(...days.map((day) => day.words), 1);
  return (
    <View style={styles.bars} {...hidden}>
      {days.map((day, index) => {
        const today = index === days.length - 1;
        const fill = day.words === 0 ? palette.barIdle : today ? palette.chart : palette.chartMuted;
        return (
          <View key={day.date} style={styles.day}>
            <View style={styles.plot}>
              <View style={[styles.bar, { height: barHeight(day.words, most), backgroundColor: fill }]} />
            </View>
            <Txt
              font={sans('caption2', today ? 'bold' : 'medium')}
              color={today ? palette.text : palette.whisper}
              align="center"
            >
              {weekdayLetter(day.date)}
            </Txt>
          </View>
        );
      })}
    </View>
  );
}

const narrowCell = 22;
const gap = 5;
/** An even ramp of the graph green, as on the desktop. */
const levels = [palette.heatEmpty, wash('chart', 0.25), wash('chart', 0.55), palette.chart];
const label = sans('caption2');

/**
 * The desktop's streak calendar: a column per week and a row per weekday from Sunday, labelled
 * with the months and three weekdays. It shows five weeks, not the desktop's ten, because
 * history is kept for 30 days on iPhone, so the earliest days of the first week can stay empty.
 */
function Heatmap({ days, cell }: { days: readonly Day[]; cell: number }) {
  const columns = weekColumns(days);
  const months = monthLabels(columns);
  const today = days[days.length - 1];
  return (
    <View style={styles.heatmap} {...hidden}>
      <View style={styles.weekdays}>
        {rowLabels().map((letter, row) => (
          <View key={row} style={[styles.weekday, { height: cell }]}>
            <Txt font={label} color={palette.whisper}>
              {letter}
            </Txt>
          </View>
        ))}
      </View>
      {/* Today's week can be short, so every week hangs from the top. */}
      <View style={styles.weeks}>
        {columns.map((column, index) => (
          <View key={column[0]!.date} style={styles.week}>
            <View style={{ width: cell }}>
              {/* Keeps the line's height; the name itself may run over the next weeks. */}
              <Txt font={label}> </Txt>
              {months[index] ? (
                <Txt font={label} color={palette.whisper} lines={1} style={styles.monthName}>
                  {months[index]}
                </Txt>
              ) : null}
            </View>
            {column.map((day) => (
              <View
                key={day.date}
                style={[styles.square, { width: cell, height: cell, backgroundColor: levels[heatLevel(day.words)] }]}
              >
                {/* Concentric with the cell: its corner plus the ring's outset. */}
                {day === today ? <View style={styles.ring} /> : null}
              </View>
            ))}
          </View>
        ))}
      </View>
    </View>
  );
}

/** The heatmap's scale. */
function HeatmapKey() {
  return (
    <View style={styles.key} {...hidden}>
      <Txt font={sans('caption1')} color={palette.whisper}>
        Less
      </Txt>
      {levels.map((level, index) => (
        <View key={index} style={[styles.keySquare, { backgroundColor: level }]} />
      ))}
      <Txt font={sans('caption1')} color={palette.whisper}>
        More
      </Txt>
    </View>
  );
}

const styles = StyleSheet.create({
  fill: { flex: 1 },
  column: { gap: 16 },
  pair: { flexDirection: 'row', gap: 16 },
  // On the plain surface, as on the desktop, where empty heatmap days stay visible.
  card: { ...card(corner.card, palette.surface), padding: 20 },
  words: { flexDirection: 'row', alignItems: 'baseline', gap: 8, paddingTop: 14 },
  dictations: { paddingTop: 8 },
  bars: { flexDirection: 'row', alignItems: 'flex-end', gap: 9, paddingTop: 18 },
  day: { flex: 1, gap: 9 },
  plot: { height: plotHeight, justifyContent: 'flex-end' },
  bar: { borderRadius: 4, borderCurve: 'continuous' },
  rule: { paddingTop: 16 },
  usage: { flexDirection: 'row', alignItems: 'center', minHeight: 44, marginBottom: -10 },
  streak: { flexDirection: 'row', alignItems: 'baseline', gap: 8 },
  calendar: {
    flexDirection: 'row',
    flexWrap: 'wrap',
    alignItems: 'flex-end',
    justifyContent: 'space-between',
    columnGap: 16,
    rowGap: 14,
    paddingTop: 18,
  },
  heatmap: { flexDirection: 'row', alignItems: 'flex-end', gap: 8 },
  weekdays: { gap },
  weekday: { alignItems: 'center', justifyContent: 'center' },
  weeks: { flexDirection: 'row', alignItems: 'flex-start', gap },
  week: { gap },
  // Wide enough for any month's name at any text size.
  monthName: { position: 'absolute', left: 0, top: 0, width: 400 },
  square: { borderRadius: corner.small, borderCurve: 'continuous' },
  ring: {
    position: 'absolute',
    top: -2.5,
    right: -2.5,
    bottom: -2.5,
    left: -2.5,
    borderWidth: 1.5,
    borderColor: palette.chart,
    borderRadius: corner.small + 2.5,
    borderCurve: 'continuous',
  },
  key: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  keySquare: { width: 11, height: 11, borderRadius: corner.small, borderCurve: 'continuous' },
});
