// Small text rules the collection pages share. No React Native here, so tests can read it.

/** What a search field holds, without the spaces around it. Empty means no search. */
export const needle = (query: string) => query.trim();

/** Whether `text` has `search` in it, whatever the case (`localizedCaseInsensitiveContains`). */
export function contains(text: string, search: string): boolean {
  return text.toLocaleLowerCase().includes(search.toLocaleLowerCase());
}

/** "1 note" or "3 notes". */
export function counted(count: number, one: string, many: string): string {
  return count === 1 ? `1 ${one}` : `${count} ${many}`;
}
