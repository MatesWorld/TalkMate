import { memo } from 'react';
import { FlatList, StyleSheet, View } from 'react-native';
import type { ListRenderItem } from 'react-native';

import { corner, palette } from '../../theme';
import { Divider } from '../../ui';

/**
 * One row's share of a card: the card's shade and side borders, its top with the first row and
 * its bottom with the last, and the hairline between rows. Rows drawn one by one this way look
 * like one `Card`, and a list can leave out the rows that are far from the window.
 */
export const CardRow = memo(function CardRow({
  first,
  last,
  children,
}: {
  first: boolean;
  last: boolean;
  children: React.ReactNode;
}) {
  return (
    <View style={[styles.row, first && styles.first, last && styles.last]}>
      {first ? null : <Divider />}
      {children}
    </View>
  );
});

/**
 * A card of rows inside a `ListScreen`, drawing only the rows near the window. `row` should be
 * a function that stays the same between draws, giving rows that draw again only when they change.
 */
export function CardRows<Item>({
  items,
  keyOf,
  row,
}: {
  items: readonly Item[];
  keyOf: (item: Item) => string;
  row: (item: Item) => React.ReactElement;
}) {
  const last = items.length - 1;
  const renderItem: ListRenderItem<Item> = ({ item, index }) => (
    <CardRow first={index === 0} last={index === last}>
      {row(item)}
    </CardRow>
  );
  return <FlatList data={items} keyExtractor={keyOf} renderItem={renderItem} {...windowing} />;
}

/** How much of a long list is drawn: a few windows either side of what shows. */
export const windowing = { initialNumToRender: 12, maxToRenderPerBatch: 12, windowSize: 9 } as const;

const styles = StyleSheet.create({
  row: {
    backgroundColor: palette.raised,
    borderColor: palette.border,
    borderLeftWidth: 1,
    borderRightWidth: 1,
    borderCurve: 'continuous',
  },
  first: { borderTopWidth: 1, borderTopLeftRadius: corner.card, borderTopRightRadius: corner.card },
  last: { borderBottomWidth: 1, borderBottomLeftRadius: corner.card, borderBottomRightRadius: corner.card },
});
