// A collection's sort orders (`CollectionOrder` in Swift). No React Native here, so tests can read it.
export const collectionOrders = [
  { id: 'newest', title: 'Newest' },
  { id: 'oldest', title: 'Oldest' },
  { id: 'alphabetical', title: 'A–Z' },
] as const;

export type CollectionOrder = (typeof collectionOrders)[number]['id'];

/** Puts a collection in the chosen order. Items arrive oldest first, in the order they were added. */
export function applyOrder<Item>(order: CollectionOrder, items: readonly Item[], name: (item: Item) => string): Item[] {
  if (order === 'newest') return [...items].reverse();
  if (order === 'oldest') return [...items];
  return [...items].sort((a, b) => name(a).localeCompare(name(b), undefined, { sensitivity: 'accent' }));
}
