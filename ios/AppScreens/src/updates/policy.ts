// When the screens ask for an update, with nothing in it that touches the app: tests drive it
// with a fake clock.
//
// At launch the app itself (native expo-updates) starts the newest screens it has and asks the
// server in the background, so that works even when this JavaScript is broken. This file covers
// the other moment: coming back to the app after a while away.
//
// A download is only ever used from the next cold start. Nothing here reloads, and nothing in
// the screens may: swapping JavaScript while the app runs leaves its pages blank for good.

/** Away this long, a return to the app asks again. */
export const AWAY_BEFORE_CHECK_MS = 15 * 60 * 1000;

/** The two things the screens may ask of expo-updates. */
export interface UpdateSource {
  /** Whether the server has something this phone should download. */
  check(): Promise<boolean>;
  /** Downloads it, to be used from the next cold start. */
  download(): Promise<void>;
}

export interface UpdateChecker {
  /** The app went to the background. */
  left(): void;
  /** The app came back. Settles when any check it started is over; never rejects. */
  returned(): Promise<void>;
}

export function createUpdateChecker(source: UpdateSource, now: () => number = Date.now): UpdateChecker {
  let leftAt: number | null = null;
  let checking = false;
  // A failure is silent and is tried again at the next return, however short the time away.
  let retry = false;

  return {
    left() {
      leftAt ??= now();
    },
    async returned() {
      const away = leftAt === null ? 0 : now() - leftAt;
      leftAt = null;
      if (checking || (!retry && away < AWAY_BEFORE_CHECK_MS)) return;
      checking = true;
      try {
        if (await source.check()) await source.download();
        retry = false;
      } catch {
        retry = true;
      } finally {
        checking = false;
      }
    },
  };
}

/** Which updates a phone follows. Everyone is on production; preview is for trying one first. */
export type Channel = 'production' | 'preview';

export const otherChannel = (channel: Channel): Channel => (channel === 'preview' ? 'production' : 'preview');

/**
 * What a phone sends to follow preview, or null when it may not. Preview is for testers: the
 * website offers it only to a request that carries a tester's code, and answers any other as
 * production. The build names both headers (app.config.js), and a phone can change only those.
 */
export const previewHeaders = (code?: string): Record<string, string> | null => {
  const given = code?.trim() ?? '';
  // Only what can travel as a header's value.
  return /^[\x21-\x7e]{1,128}$/.test(given)
    ? { 'expo-channel-name': 'preview', 'x-talkmate-preview-code': given }
    : null;
};

/**
 * Counts taps on the version in About. Returns a function to call on each tap; it answers true
 * on the seventh of seven quick taps, and starts over after that or after a pause.
 */
export function createTapCounter(now: () => number = Date.now, taps = 7, pauseMs = 1500): () => boolean {
  let count = 0;
  let last = 0;
  return () => {
    const at = now();
    count = at - last <= pauseMs ? count + 1 : 1;
    last = at;
    if (count < taps) return false;
    count = 0;
    return true;
  };
}
