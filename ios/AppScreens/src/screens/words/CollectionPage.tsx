import { useEffect } from 'react';

import type { IconName } from '../../theme';
import { CollectionCount, CollectionHeader, EmptyState, PageTitle, PromoBanner, PromoReopenChip } from '../../ui';
import type { BackdropName, CollectionOrder } from '../../ui';
import { CardRows, ListScreen } from '../lists';

/**
 * The page Notes, Vocabulary and Shortcuts share: the title with its "New …" button, the promo
 * or the chip that brings it back, the search row, the count, and the card of rows.
 */
export function CollectionPage<Item>({
  title,
  action,
  compactAction,
  onAdd,
  promo,
  prompt,
  query,
  onQuery,
  order,
  onOrder,
  count,
  empty,
  items,
  keyOf,
  row,
}: {
  title: string;
  action: string;
  compactAction?: string;
  onAdd: () => void;
  promo: {
    hidden: boolean;
    set: (hidden: boolean) => void;
    /** The chip's words while the promo is closed. */
    reopen: string;
    backdrop: BackdropName;
    title: string;
    /** The promo's examples. */
    children: React.ReactNode;
  };
  prompt: string;
  query: string;
  onQuery: (query: string) => void;
  order: CollectionOrder;
  onOrder: (order: CollectionOrder) => void;
  /** The count over the list, such as "3 shortcuts", while the page has anything. */
  count: string | null;
  /** What stands in for the list while `items` is empty, if anything. */
  empty: { title: string; icon?: IconName } | null;
  items: readonly Item[];
  keyOf: (item: Item) => string;
  row: (item: Item) => React.ReactElement;
}) {
  // The search row goes with the last item, so its words can't stay behind.
  const hidden = count === null;
  useEffect(() => {
    if (hidden) onQuery('');
  }, [hidden, onQuery]);
  return (
    <ListScreen>
      <PageTitle title={title} action={action} compactAction={compactAction} onAdd={onAdd} />
      {promo.hidden ? (
        <PromoReopenChip label={promo.reopen} onShow={() => promo.set(false)} />
      ) : (
        <PromoBanner backdrop={promo.backdrop} title={promo.title} onClose={() => promo.set(true)}>
          {promo.children}
        </PromoBanner>
      )}
      {count ? (
        <CollectionHeader prompt={prompt} query={query} onQuery={onQuery} order={order} onOrder={onOrder} />
      ) : null}
      {count ? <CollectionCount text={count} /> : null}
      {items.length > 0 ? (
        <CardRows items={items} keyOf={keyOf} row={row} />
      ) : empty ? (
        <EmptyState title={empty.title} icon={empty.icon} />
      ) : null}
    </ListScreen>
  );
}
