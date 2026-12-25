import { createContext, useContext, useEffect, useMemo, useRef, useSyncExternalStore } from 'react';

import type { EventName, Events, Method, Methods } from '../../contract/bridge';
import type { Bridge } from './client';

type Result<M extends Method> = Methods[M]['result'];

/** Returned by `from` when an event does not carry the value: the value is asked for again. */
export const ask = Symbol('ask');

type Changed<M extends Method, E extends EventName> = {
  /** The event that says the value changed. */
  changed?: E;
} & (Events[E] extends Result<M>
  ? { from?: (payload: Events[E]) => Result<M> | typeof ask }
  : {
      /** The new value out of the event, or `ask` to fetch it again. */
      from: (payload: Events[E]) => Result<M> | typeof ask;
    });

export type SnapshotOptions<M extends Method, E extends EventName> = Changed<M, E> &
  (Methods[M]['params'] extends undefined ? { params?: undefined } : { params: Methods[M]['params'] });

export type Snapshot<T> = {
  /** The latest value, or undefined until the first one arrives. */
  data: T | undefined;
  /** The app did not answer and there is nothing to show. */
  failed: boolean;
  /** Asks again, after a failure. */
  retry: () => void;
};

/** What a surface was started with: its bridge, its name, and its first values by method. */
export type SurfaceValue = { bridge: Bridge; name: string; initial: Partial<Record<Method, unknown>> };

export const SurfaceContext = createContext<SurfaceValue | null>(null);

export function useSurface(): SurfaceValue {
  const surface = useContext(SurfaceContext);
  if (!surface) throw new Error('This needs a surface above it');
  return surface;
}

/** The bridge to the app: `useBridge().call('haptics.play', { kind: 'success' })`. */
export const useBridge = () => useSurface().bridge;

type Watch<M extends Method, E extends EventName> = {
  bridge: Pick<Bridge, 'call' | 'on'>;
  get: M;
  params?: Methods[M]['params'];
  changed?: E;
  from?: (payload: Events[E]) => Result<M> | typeof ask;
  /** The value the surface was started with, if the app sent one. */
  first?: Result<M>;
};

/**
 * The get + changed pattern outside React, so it can be tested: `start` listens, then asks;
 * the function it returns stops both, and nothing that arrives afterwards is kept.
 */
export function watchSnapshot<M extends Method, E extends EventName = never>(watch: Watch<M, E>) {
  let state: { data: Result<M> | undefined; failed: boolean } = { data: watch.first, failed: false };
  /** Counts values as they arrive, so an older answer never replaces a newer value. */
  let latest = 0;
  let alive = false;
  const listeners = new Set<() => void>();
  const set = (next: typeof state) => {
    state = next;
    listeners.forEach((listener) => listener());
  };

  const load = () => {
    const mine = ++latest;
    const call = watch.bridge.call as (method: Method, params?: unknown) => Promise<unknown>;
    call(watch.get, ...(watch.params === undefined ? [] : [watch.params])).then(
      (data) => {
        if (alive && mine === latest) set({ data: data as Result<M>, failed: false });
      },
      () => {
        // What is on screen stays; only a screen with nothing to show says it failed.
        if (alive && mine === latest) set({ data: state.data, failed: state.data === undefined });
      },
    );
  };

  return {
    state: () => state,
    subscribe(listener: () => void) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    start() {
      alive = true;
      // Listening comes first, so a change between the two is not lost.
      const stop = watch.changed
        ? watch.bridge.on(watch.changed, (payload) => {
            const value = watch.from ? watch.from(payload) : (payload as Result<M>);
            if (value === ask) return load();
            latest++;
            set({ data: value, failed: false });
          })
        : () => {};
      load();
      return () => {
        alive = false;
        stop();
      };
    },
    /** Asks again, after a failure. */
    retry() {
      set({ data: state.data, failed: false });
      load();
    },
  };
}

/**
 * A value the app holds, kept up to date: `useSnapshot('settings.get', { changed: 'settings.changed' })`.
 *
 * The first value comes from what the surface was started with, when the app sent one, so the
 * first frame needs no round trip. It listens for the event before it asks, so a change between
 * the two is not lost, and it ignores an answer that arrives after the screen has gone or after
 * a newer value.
 */
export function useSnapshot<M extends Method, E extends EventName = never>(
  get: M,
  ...[options]: {} extends SnapshotOptions<M, E> ? [options?: SnapshotOptions<M, E>] : [options: SnapshotOptions<M, E>]
): Snapshot<Result<M>> {
  const { bridge, initial } = useSurface();
  const { changed, from, params } = (options ?? {}) as Pick<Watch<M, E>, 'changed' | 'from' | 'params'>;
  // Parameters are compared by what they say, so a new object with the same fields asks nothing.
  const paramsKey = JSON.stringify(params ?? null);
  const fromRef = useRef(from);
  fromRef.current = from;
  const watch = useMemo(
    () =>
      watchSnapshot<M, E>({
        bridge,
        get,
        params,
        changed,
        from: fromRef.current ? (payload) => fromRef.current!(payload) : undefined,
        first: initial[get] as Result<M> | undefined,
      }),
    // `params` is followed through `paramsKey`.
    [bridge, get, changed, paramsKey, initial],
  );
  useEffect(() => watch.start(), [watch]);
  const state = useSyncExternalStore(watch.subscribe, watch.state, watch.state);
  return { data: state.data, failed: state.failed, retry: watch.retry };
}
