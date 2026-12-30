import type { EventName, Events, Incoming, Method, Methods, Request } from '../../contract/bridge';

/** Carries one JSON text each way. The app's is in `transport.ts`; tests bring their own. */
export type Transport = {
  send(json: string): void;
  listen(receive: (json: string) => void): () => void;
};

export class BridgeError extends Error {
  constructor(readonly code: string) {
    super(code);
  }
}

type Pending = { resolve(value: unknown): void; reject(error: Error): void; timer?: ReturnType<typeof setTimeout> };

/**
 * Typed calls to the app: `await bridge.call('app.hello')`. A call rejects with a
 * `BridgeError` when the app answers with an error code. A read rejects with
 * `timeout` when no answer comes, so a page can offer Try again. A change has no time limit: it may
 * be waiting for the person, the network or a model.
 */
export function createBridge(transport: Transport, timeoutMs = 10_000) {
  let nextId = 1;
  const pending = new Map<number, Pending>();
  const listeners = new Map<string, Set<(payload: unknown) => void>>();

  const stop = transport.listen((json) => {
    let message: Incoming;
    try {
      message = JSON.parse(json) as Incoming;
    } catch {
      return;
    }
    if (message.t === 'res') {
      const waiting = pending.get(message.id);
      if (!waiting) return;
      pending.delete(message.id);
      clearTimeout(waiting.timer);
      if (message.ok) waiting.resolve(message.r);
      else waiting.reject(new BridgeError(message.e.code));
    } else if (message.t === 'evt') {
      listeners.get(message.n)?.forEach((listener) => listener(message.p));
    }
  });

  return {
    call<M extends Method>(
      method: M,
      ...params: Methods[M]['params'] extends undefined ? [] : [Methods[M]['params']]
    ): Promise<Methods[M]['result']> {
      const id = nextId++;
      const request: Request = { t: 'req', id, m: method, p: params[0] };
      return new Promise((resolve, reject) => {
        const read = /\.(get|list)$/.test(method) || method === 'app.hello' || method === 'about.notice';
        const timer = read
          ? setTimeout(() => {
              pending.delete(id);
              reject(new BridgeError('timeout'));
            }, timeoutMs)
          : undefined;
        pending.set(id, { resolve: resolve as (value: unknown) => void, reject, timer });
        transport.send(JSON.stringify(request));
      });
    },
    /** Listens for an event from the app. Returns the function that stops listening. */
    on<E extends EventName>(event: E, listener: (payload: Events[E]) => void): () => void {
      const set = listeners.get(event) ?? new Set();
      listeners.set(event, set);
      const heard = listener as (payload: unknown) => void;
      set.add(heard);
      return () => set.delete(heard);
    },
    close() {
      stop();
      pending.forEach(({ reject, timer }) => {
        clearTimeout(timer);
        reject(new BridgeError('closed'));
      });
      pending.clear();
    },
  };
}

export type Bridge = ReturnType<typeof createBridge>;

/** A prompt may cover Undo only once the app has taken back any waiting delete. */
export function canCoverUndo(bridge: Bridge): Promise<boolean> {
  return bridge.call('deletes.keepAll').then(() => true, () => false);
}
