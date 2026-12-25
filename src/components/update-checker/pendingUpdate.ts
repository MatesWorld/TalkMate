// "Update & restart" hands over to another process (the new version, or an
// installer), so a failure can only show on the next start: TalkMate is then
// still the old version.

const PENDING_UPDATE_KEY = "talkmate.pendingUpdate";

type PendingStore = Pick<Storage, "getItem" | "setItem" | "removeItem">;

/** Records the version the app is restarting into. */
export function rememberPendingUpdate(
  version: string,
  store: PendingStore = localStorage,
) {
  try {
    store.setItem(PENDING_UPDATE_KEY, version);
  } catch {
    // Without storage the failure just goes unreported.
  }
}

/** Forgets the pending update, e.g. when installing failed right away. */
export function forgetPendingUpdate(store: PendingStore = localStorage) {
  try {
    store.removeItem(PENDING_UPDATE_KEY);
  } catch {
    // Nothing to forget.
  }
}

/**
 * Called once at start. Says how the restart for an update ended: the app now
 * runs that version ("installed") or still the old one ("failed"). Null when
 * no update was pending. Clears the record either way.
 */
export function takePendingUpdate(
  runningVersion: string,
  store: PendingStore = localStorage,
): "installed" | "failed" | null {
  try {
    const pending = store.getItem(PENDING_UPDATE_KEY);
    store.removeItem(PENDING_UPDATE_KEY);
    if (pending === null) return null;
    return pending === runningVersion ? "installed" : "failed";
  } catch {
    return null;
  }
}
