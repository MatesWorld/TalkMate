// The Home tab: the setup notice, the hero card, the three stats cards, then History grouped by
// day. With room for both, such as a 13-inch iPad, the stats move to a column of their own.
import { useEffect, useState } from 'react';
import { StyleSheet, View } from 'react-native';

import { ask, useBridge, useSnapshot } from '../../bridge';
import { page, sheet, useNav } from '../../nav';
import type { Routes } from '../../nav';
import { useTextSize } from '../../theme';
import { LoadState, surface } from '../../ui';
import { ListScreen } from '../lists';
import { KeyboardSetup } from '../settings/Setup';
import { Usage } from '../settings/usage';
import { tell } from '../words';
import { HeroCard, SetupBanner } from './Hero';
import { HistoryList } from './HistoryList';
import { pairedCell } from './numbers';
import { StatsColumn } from './Stats';

type HomeRoutes = { home: undefined; keyboardSetup: undefined; usage: undefined };

/** The stats column, and the narrowest Home, inside the safe area, that keeps the main column as wide as on a 375-point iPhone. */
const statsWidth = 300;
const statsBesideFrom = 692;
/** From here, stats above the history sit side by side: two cards, with a larger calendar that fits its card. */
const statsPairedFrom = 572;

function Home() {
  const bridge = useBridge();
  const nav = useNav<HomeRoutes>();
  const dictation = useSnapshot('dictation.get', { changed: 'dictation.changed' });
  // The event says only that History changed, so it is asked for again.
  const history = useSnapshot('history.list', { changed: 'history.changed', from: () => ask });
  const [query, setQuery] = useState('');
  const [width, setWidth] = useState(0);
  const text = useTextSize();

  // The dictation Re-transcribe works on now: History says it, and so does each change.
  const [retranscribing, setRetranscribing] = useState<string | null>(null);
  const listed = history.data?.retranscribing ?? null;
  useEffect(() => setRetranscribing(listed), [listed, history.data]);
  useEffect(() => bridge.on('history.retranscribing', ({ id }) => setRetranscribing(id)), [bridge]);

  if (!dictation.data || !history.data) return <LoadState of={[dictation, history]} />;

  // Accessibility text sizes need the full width for the stats.
  const statsBeside = width >= statsBesideFrom && !text.accessibility;
  const statsPaired = !statsBeside && width >= statsPairedFrom && !text.accessibility;
  const stats = (
    <StatsColumn
      cell={statsPaired ? pairedCell(width) : undefined}
      stats={history.data.stats}
      onUsage={() => nav.open('usage')}
    />
  );
  return (
    <ListScreen readable={false} onWidth={setWidth}>
      <View style={styles.columns}>
        <View style={styles.main}>
          {dictation.data.keyboardSetUp ? null : <SetupBanner onFix={() => nav.open('keyboardSetup')} />}
          <HeroCard
            dictation={dictation.data}
            onDownload={() =>
              bridge
                .call('dictation.downloadModels')
                .catch(() => tell(bridge, "Couldn't start the download. Try again."))
            }
            onCancel={() =>
              bridge
                .call('dictation.cancelDownload')
                .catch(() => tell(bridge, "Couldn't cancel the download. Try again."))
            }
          />
          {statsBeside ? null : stats}
          <HistoryList history={history.data} retranscribing={retranscribing} query={query} onQuery={setQuery} />
        </View>
        {statsBeside ? <View style={styles.stats}>{stats}</View> : null}
      </View>
    </ListScreen>
  );
}

/** Keyboard setup opens at full height over Home, as the Swift sheet does. */
function KeyboardSetupSheet() {
  const nav = useNav();
  useEffect(() => nav.setTall(true), []);
  return <KeyboardSetup inSheet />;
}

const routes: Routes<HomeRoutes> = {
  home: page(Home, { header: false }),
  // Settings' own pages, opened from Home as the Swift screen opens them.
  keyboardSetup: sheet(KeyboardSetupSheet, { title: 'Set up keyboard' }),
  usage: page(Usage, { title: 'Usage' }),
};

export const HomeSurface = surface('home', routes, 'home');

const styles = StyleSheet.create({
  columns: { flexDirection: 'row', alignItems: 'flex-start', gap: 16 },
  main: { flex: 1, minWidth: 0, gap: 16 },
  stats: { width: statsWidth },
});
