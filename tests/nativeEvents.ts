import type { Page } from "@playwright/test";

function nativeEvents() {
  let nextId = 1;
  const callbacks = new Map<number, (event: unknown) => void>();
  type Listener = { event: string; handler: number };
  const listeners = new Map<number, Listener>();

  return {
    transformCallback(callback: (event: unknown) => void) {
      const id = nextId++;
      callbacks.set(id, callback);
      return id;
    },
    listen(listener: Listener) {
      const id = nextId++;
      listeners.set(id, listener);
      return id;
    },
    unlisten(id: number) {
      listeners.delete(id);
    },
    emit(event: string, payload: unknown) {
      for (const [id, listener] of listeners) {
        if (listener.event === event)
          callbacks.get(listener.handler)?.({ id, event, payload });
      }
    },
    /** What the overlay window is told to show once the page has asked for
        `toast` with show_result_toast. */
    resultToast: (toast: { kind: string }) => ({
      state: toast.kind,
      recovery: toast.kind === "copy_failed" ? toast : undefined,
    }),
  };
}

// Playwright does not guarantee the order of separate init scripts. Create
// the event bridge and the mock in one script, before the app starts.
export function initWithEvents<T>(
  page: Page,
  options: T,
  init: (events: ReturnType<typeof nativeEvents>, options: T) => void,
) {
  return page.addInitScript({
    content: `(${init})((${nativeEvents})(), ${JSON.stringify(options)});`,
  });
}
