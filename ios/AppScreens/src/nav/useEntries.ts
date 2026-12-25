import { useCallback, useRef, useState } from 'react';

import type { Entry } from './routes';

/** The stack's routes, bottom first. Shared by the native stack and the web stand-in. */
export function useEntries(root: string, opened: readonly string[] = []) {
  const nextKey = useRef(1);
  // `opened` are the pages the app asked to start on, over the root, without anything to open them with.
  const [entries, setEntries] = useState<Entry[]>(() => [
    { key: 'root', name: root, params: undefined },
    ...opened.map((name, index) => ({ key: `opened-${index}`, name, params: undefined })),
  ]);

  const open = useCallback((name: string, params?: object) => {
    setEntries((current) => [...current, { key: `route-${nextKey.current++}`, name, params }]);
  }, []);

  /** Removes a route and everything above it. The root stays. */
  const closeFrom = useCallback((key: string) => {
    setEntries((current) => {
      const index = current.findIndex((entry) => entry.key === key);
      return index > 0 ? current.slice(0, index) : current;
    });
  }, []);

  return { entries, open, closeFrom };
}
