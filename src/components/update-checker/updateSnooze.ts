// "Not now" on the update prompt hides it for a while: a week, or a day for
// an urgent update. It is kept for that version only, so a newer version
// asks again at once, and it lasts across restarts.

const SNOOZE_KEY = "talkmate.updateSnooze";
const DAY_MS = 24 * 60 * 60 * 1000;
export const SNOOZE_MS = 7 * DAY_MS;
export const URGENT_SNOOZE_MS = DAY_MS;

type SnoozeStore = Pick<Storage, "getItem" | "setItem">;

/** Records that the prompt for `version` was declined at `now`. */
export function snoozeUpdate(
  version: string,
  now: number,
  store: SnoozeStore = localStorage,
) {
  try {
    store.setItem(SNOOZE_KEY, JSON.stringify({ version, at: now }));
  } catch {
    // Without storage the prompt just asks again at the next check.
  }
}

/** Whether the prompt for `version` is still hidden at `now`. */
export function isUpdateSnoozed(
  version: string,
  urgent: boolean,
  now: number,
  store: SnoozeStore = localStorage,
): boolean {
  try {
    const saved: unknown = JSON.parse(store.getItem(SNOOZE_KEY) ?? "null");
    if (typeof saved !== "object" || saved === null) return false;
    const { version: snoozed, at } = saved as Record<string, unknown>;
    if (snoozed !== version || typeof at !== "number") return false;
    const since = now - at;
    // A clock set back must not hide the prompt for longer than asked.
    return since >= 0 && since < (urgent ? URGENT_SNOOZE_MS : SNOOZE_MS);
  } catch {
    return false;
  }
}
