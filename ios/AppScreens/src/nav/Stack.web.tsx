// The web render's stand-in for the native stack: the front page with a plain bar, and a sheet
// as a panel over the lower half. It proves layout only.
import { useMemo, useState } from 'react';
import { Pressable, StyleSheet, Text, View } from 'react-native';

import { fonts } from '../theme/values';
import { palette } from '../theme';
import { NavContext, titleOf } from './routes';
import type { Entry, Nav, Params, Route, Routes } from './routes';
import { useEntries } from './useEntries';

export function Stack<R extends Params>({
  routes,
  root,
  opened,
}: {
  routes: Routes<R>;
  root: keyof R & string;
  opened?: readonly string[];
}) {
  const { entries, open, closeFrom } = useEntries(root, opened);
  const table = routes as Record<string, Route<any>>;
  const pages = entries.filter((entry) => table[entry.name]!.presentation === 'push');
  const sheets = entries.filter((entry) => table[entry.name]!.presentation === 'sheet');
  const front = entries[entries.length - 1]!.key;
  const page = pages[pages.length - 1]!;
  const item = (entry: Entry) => (
    <Item
      key={entry.key}
      entry={entry}
      route={table[entry.name]!}
      isFront={entry.key === front}
      isRoot={entry.key === 'root'}
      open={open}
      closeFrom={closeFrom}
    />
  );
  return (
    <View style={styles.fill}>
      {item(page)}
      {sheets.map(item)}
    </View>
  );
}

function Item({
  entry,
  route,
  isFront,
  isRoot,
  open,
  closeFrom,
}: {
  entry: Entry;
  route: Route<any>;
  isFront: boolean;
  isRoot: boolean;
  open: (name: string, params?: object) => void;
  closeFrom: (key: string) => void;
}) {
  const isSheet = route.presentation === 'sheet';
  const [tall, setTall] = useState(false);
  const nav = useMemo<Nav>(
    () => ({ open, close: () => closeFrom(entry.key), setTall, isFront, isSheet }),
    [open, closeFrom, entry.key, isFront, isSheet],
  );
  const Component = route.component;
  return (
    <View style={isSheet ? [styles.sheet, { top: tall ? 24 : '50%' }] : styles.page}>
      {route.header === false ? null : (
        <View style={styles.bar}>
          {isSheet || !isRoot ? (
            <Pressable
              accessibilityRole="button"
              accessibilityLabel={isSheet ? 'Close' : 'Back'}
              onPress={nav.close}
              style={styles.barButton}
            >
              <Text style={styles.barGlyph}>{isSheet ? '✕' : '‹'}</Text>
            </Pressable>
          ) : null}
          <Text accessibilityRole="header" style={styles.barTitle}>
            {titleOf(route, entry.params)}
          </Text>
        </View>
      )}
      <NavContext.Provider value={nav}>
        <Component {...entry.params} />
      </NavContext.Provider>
    </View>
  );
}

const styles = StyleSheet.create({
  fill: { flex: 1 },
  page: { flex: 1, backgroundColor: palette.canvas },
  sheet: {
    position: 'absolute',
    left: 0,
    right: 0,
    bottom: 0,
    backgroundColor: palette.sheet,
    borderTopLeftRadius: 24,
    borderTopRightRadius: 24,
    overflow: 'hidden',
    boxShadow: '0 -8px 40px rgba(0,0,0,0.35)',
  },
  bar: { height: 44, alignItems: 'center', justifyContent: 'center' },
  barButton: { position: 'absolute', left: 8, width: 44, height: 44, alignItems: 'center', justifyContent: 'center' },
  barGlyph: { fontSize: 22, color: palette.text },
  barTitle: { fontFamily: fonts.semibold, fontSize: 17, color: palette.text },
});
