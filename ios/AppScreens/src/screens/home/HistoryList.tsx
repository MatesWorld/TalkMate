import { memo, useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { ActivityIndicator, FlatList, StyleSheet, View } from 'react-native';
import type { ListRenderItem } from 'react-native';

import type { History, HistoryEntry } from '../../../contract/bridge';
import { useBridge } from '../../bridge';
import { palette, sans, useTextSize } from '../../theme';
import { EmptyState, Eyebrow, Icon, IconButton, Menu, SearchField, Txt, useToast } from '../../ui';
import type { MenuAction } from '../../ui';
import { CardRow, windowing } from '../lists';
import { needle, tell } from '../words';
import { entryMark, groupHistory, matching, recentFilters, searchTexts, timeOfDay } from './history';
import type { HistoryItem, RecentFilter } from './history';

const playbackFailed = "This recording isn't available or is already in use";

/**
 * Home plays one recording at a time, in the app. This follows which one, and says when a
 * recording could not be played.
 */
function usePlayback() {
  const bridge = useBridge();
  const [playing, setPlaying] = useState<string | null>(null);
  useEffect(() => {
    const stop = bridge.on('recordings.playback', (playback) => {
      setPlaying(playback.playing);
      if (playback.failed) tell(bridge, playbackFailed);
    });
    return () => {
      stop();
      // The keyboard can use the recording again as soon as playback ends.
      void bridge.call('recordings.stop').catch(() => {});
    };
  }, [bridge]);
  const toggle = useCallback(
    (id: string) => {
      bridge.call('recordings.toggle', { id }).catch(() => tell(bridge, playbackFailed));
    },
    [bridge],
  );
  return { playing, toggle };
}

/**
 * Recents grouped by day, newest first, with the desktop's copy, Undo AI edits, and delete.
 * The first heading shares its row with the search field. It belongs in a `ListScreen`, which
 * lets it draw only the rows near the window.
 */
export function HistoryList({
  history,
  retranscribing,
  query,
  onQuery,
}: {
  history: History;
  /** The dictation Re-transcribe works on now. */
  retranscribing: string | null;
  query: string;
  onQuery: (query: string) => void;
}) {
  const bridge = useBridge();
  // Accessibility text sizes need the full width for the search field.
  const stacked = useTextSize().accessibility;
  const { playing, toggle } = usePlayback();
  /** The rows that show the text before AI edits, each with the dictation as it was then. */
  const [originals, setOriginals] = useState<ReadonlyMap<string, string>>(new Map());

  const [filter, setFilter] = useState<RecentFilter>('all');
  const { entries } = history;
  const recorded = useMemo(() => new Set(history.recorded), [history.recorded]);
  const texts = useMemo(() => searchTexts(entries), [entries]);
  const searching = needle(query) !== '';
  const groups = useMemo(
    () => groupHistory(matching(entries, texts, query, filter), searching, new Date()),
    [entries, texts, query, searching, filter],
  );

  // The search field goes with the last item, so its words can't stay behind.
  const empty = entries.length === 0;
  useEffect(() => {
    if (empty) {
      setFilter('all');
      onQuery('');
    }
  }, [empty, onQuery]);

  const flip = useCallback((entry: HistoryEntry) => {
    setOriginals((current) => {
      const next = new Map(current);
      if (next.get(entry.id) === entryMark(entry)) next.delete(entry.id);
      else next.set(entry.id, entryMark(entry));
      return next;
    });
  }, []);

  const retranscribe = useCallback(
    (id: string) => {
      bridge.call('history.retranscribe', { id }).then(
        ({ failure }) => {
          if (failure) tell(bridge, failure);
        },
        () => tell(bridge, "Couldn't re-transcribe the dictation. Try again."),
      );
    },
    [bridge],
  );

  const remove = useCallback(
    ({ kind, id }: HistoryEntry) => {
      const text = kind === 'clipboard' ? 'Deleted from Clipboard' : 'Dictation deleted';
      bridge
        .call('deletes.delete', { kind, id, text })
        .catch(() => tell(bridge, "Couldn't delete the item. Try again."));
    },
    [bridge],
  );

  const renderItem = useCallback<ListRenderItem<HistoryItem>>(
    ({ item }) =>
      item.kind === 'title' ? (
        <View style={styles.dayTitle}>
          <Eyebrow text={item.title} />
        </View>
      ) : (
        <CardRow first={item.first} last={item.last}>
          <HistoryRow
            entry={item.entry}
            recorded={item.entry.kind === 'dictation' && recorded.has(item.entry.id)}
            busy={
              item.entry.kind === 'clipboard'
                ? null
                : retranscribing === item.entry.id
                  ? 'this'
                  : retranscribing
                    ? 'other'
                    : null
            }
            playing={item.entry.kind === 'dictation' && playing === item.entry.id}
            // New text from Re-transcribe shows as it is, as on the desktop.
            original={
              item.entry.hasAIEdit &&
              originals.has(item.entry.id) &&
              originals.get(item.entry.id) === entryMark(item.entry)
            }
            onPlay={toggle}
            onOriginal={flip}
            onRetranscribe={retranscribe}
            onDelete={remove}
          />
        </CardRow>
      ),
    [recorded, retranscribing, playing, originals, toggle, flip, retranscribe, remove],
  );

  return (
    <View style={styles.list}>
      {/* Stays in one place across day groups and results, keeping its focus. Appears with the first item. */}
      {entries.length === 0 ? null : (
        <View style={stacked ? styles.headerStacked : styles.header}>
          <View style={styles.shrinks}>
            <Eyebrow text={groups.title} />
          </View>
          <View style={[styles.search, !stacked && styles.searchBeside]}>
            <Menu options={recentFilters} value={filter} onChange={setFilter} accessibilityLabel="Filter recents">
              <View style={styles.filterTarget}>
                <View style={[styles.filter, filter !== 'all' && styles.selected]}>
                  <Icon
                    name="filter"
                    size={22}
                    fixed
                    color={filter === 'all' ? palette.secondary : palette.actionText}
                  />
                </View>
              </View>
            </Menu>
            <SearchField
              prompt={
                filter === 'all' ? 'Search recents' : filter === 'clipboard' ? 'Search clipboard' : 'Search dictations'
              }
              text={query}
              onText={onQuery}
            />
          </View>
        </View>
      )}
      {groups.items.length === 0 ? (
        searching ? (
          <EmptyState title="No matches" />
        ) : filter === 'clipboard' ? (
          <EmptyState title="Nothing copied yet" icon="clipboard" />
        ) : filter === 'dictation' ? (
          <EmptyState title="No dictations yet" icon="mic" />
        ) : (
          <EmptyState title="Nothing recent yet" icon="clock" />
        )
      ) : (
        <FlatList data={groups.items} keyExtractor={keyOf} renderItem={renderItem} {...windowing} />
      )}
    </View>
  );
}

const keyOf = (item: HistoryItem) => item.key;

const HistoryRow = memo(function HistoryRow({
  entry,
  recorded,
  busy,
  playing,
  original,
  onPlay,
  onOriginal,
  onRetranscribe,
  onDelete,
}: {
  entry: HistoryEntry;
  /** Whether its recording is still kept, for playing and Re-transcribe. */
  recorded: boolean;
  /** Whether Re-transcribe works on this dictation now, or on another. */
  busy: 'this' | 'other' | null;
  playing: boolean;
  /** Whether the row shows the text before AI edits. */
  original: boolean;
  onPlay: (id: string) => void;
  onOriginal: (entry: HistoryEntry) => void;
  onRetranscribe: (id: string) => void;
  onDelete: (entry: HistoryEntry) => void;
}) {
  const bridge = useBridge();
  const toast = useToast();
  const wasPlaying = useRef(playing);
  wasPlaying.current = playing;

  useEffect(
    () => () => {
      // A row that leaves the list takes its playback with it.
      if (wasPlaying.current) void bridge.call('recordings.stop').catch(() => {});
    },
    [bridge],
  );

  const clipboard = entry.kind === 'clipboard';
  const hasText = clipboard || entry.hasTranscript;
  const text = original ? entry.rawText : entry.finalText;

  const copy = () => {
    bridge.call('clipboard.copy', { text }).then(
      () => toast('Copied'),
      () => tell(bridge, "Couldn't copy. Try again."),
    );
  };

  /** Keeps the text shown as a new note. */
  const saveToNotes = () => {
    bridge.call('history.saveToNotes', { text }).then(
      ({ noteId }) => {
        if (noteId) {
          toast('Saved to Notes');
          void bridge.call('haptics.play', { kind: 'success' }).catch(() => {});
        } else tell(bridge, "Couldn't save the note. Try again.");
      },
      () => tell(bridge, "Couldn't save the note. Try again."),
    );
  };

  const actions: MenuAction[] = [
    ...(hasText ? [{ title: 'Save to Notes', onPress: saveToNotes }] : []),
    ...(recorded ? [{ title: 'Re-transcribe', onPress: () => onRetranscribe(entry.id), disabled: busy !== null }] : []),
    {
      title: clipboard ? 'Delete from Clipboard' : 'Delete transcript',
      onPress: () => onDelete(entry),
      destructive: true,
      disabled: busy === 'this',
    },
  ];

  return (
    <View style={styles.row}>
      {hasText ? (
        // The row's trailing space is smaller by what the finger-sized buttons add.
        <Txt font={sans('subheadline')} selectable style={styles.text}>
          {text}
        </Txt>
      ) : (
        <Txt font={sans('subheadline')} color={palette.muted}>
          No transcript
        </Txt>
      )}
      {/* Undo comes first, so Play, Copy and More keep their place on every row. */}
      <View style={styles.tools}>
        <View
          style={styles.source}
          accessible
          accessibilityLabel={`${clipboard ? 'Clipboard' : 'Dictation'}, ${timeOfDay(entry.createdAt)}`}
        >
          <Icon name={clipboard ? 'clipboard' : 'mic'} size={14} color={palette.muted} />
          <Txt font={sans('caption1', 'medium')} color={palette.muted} tabular>
            {timeOfDay(entry.createdAt)}
          </Txt>
        </View>
        {entry.hasAIEdit ? (
          <IconButton
            icon={original ? 'sparkle' : 'undo'}
            size={17}
            label={original ? 'Redo AI edits' : 'Undo AI edits'}
            onPress={() => onOriginal(entry)}
            style={styles.tool}
          />
        ) : null}
        {busy === 'this' ? (
          <View style={styles.working} accessible accessibilityLabel="Re-transcribing">
            <ActivityIndicator size="small" color={palette.whisper} />
          </View>
        ) : recorded ? (
          <IconButton
            icon={playing ? 'stop' : 'play'}
            size={17}
            label={playing ? 'Stop playback' : 'Play recording'}
            onPress={() => onPlay(entry.id)}
            style={styles.tool}
          />
        ) : null}
        {hasText ? (
          <IconButton
            icon="copy"
            size={17}
            label={clipboard ? 'Copy' : 'Copy transcript'}
            onPress={copy}
            style={styles.tool}
          />
        ) : null}
        <View style={styles.tool}>
          <Menu actions={actions} accessibilityLabel="More options">
            <View style={styles.more}>
              <Icon name="more-vertical" size={18} color={palette.whisper} />
            </View>
          </Menu>
        </View>
      </View>
    </View>
  );
});

const styles = StyleSheet.create({
  source: { flex: 1, flexDirection: 'row', alignItems: 'center', gap: 5 },
  shrinks: { flexShrink: 1 },
  list: { gap: 12, paddingTop: 8 },
  header: { flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', gap: 16 },
  headerStacked: { gap: 8 },
  search: { flexDirection: 'row', alignItems: 'center', gap: 4 },
  searchBeside: { width: 244, maxWidth: '72%' },
  filterTarget: { width: 44, height: 44, alignItems: 'center', justifyContent: 'center' },
  filter: {
    width: 36,
    height: 36,
    alignItems: 'center',
    justifyContent: 'center',
    borderRadius: 18,
    backgroundColor: palette.tile,
  },
  selected: { backgroundColor: palette.action },
  // 26pt under the card before it, 12pt over its own.
  dayTitle: { paddingTop: 26, paddingBottom: 12 },
  row: { gap: 8, paddingLeft: 16, paddingRight: 3, paddingVertical: 14 },
  text: { paddingRight: 5 },
  tools: { flexDirection: 'row', alignItems: 'center' },
  // A 44pt target for a finger that keeps the row at the height its 30pt buttons gave it.
  tool: { marginVertical: -7 },
  working: { width: 44, height: 30, alignItems: 'center', justifyContent: 'center' },
  more: { width: 44, height: 44, alignItems: 'center', justifyContent: 'center' },
});
