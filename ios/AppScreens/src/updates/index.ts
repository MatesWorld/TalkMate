// Screen updates, as the screens see them. The rules are in ./policy.ts.
import { AppState } from 'react-native';
import * as Updates from 'expo-updates';

import { createUpdateChecker, otherChannel, previewHeaders, type Channel, type UpdateSource } from './policy';

export { createTapCounter, type Channel } from './policy';

const source: UpdateSource = {
  // A signed "go back to the shipped screens" is fetched the same way as an update.
  check: async () => {
    const result = await Updates.checkForUpdateAsync();
    return result.isAvailable || result.isRollBackToEmbedded;
  },
  download: async () => {
    await Updates.fetchUpdateAsync();
  },
};

let started = false;

/**
 * Starts asking for updates when the app comes back after a while away. Call once, when the
 * JavaScript starts. Does nothing in a build without updates (no certificate, or development).
 */
export function startUpdates(): void {
  if (started || !Updates.isEnabled) return;
  started = true;
  const checker = createUpdateChecker(source);
  AppState.addEventListener('change', (state) => {
    if (state === 'background') checker.left();
    else if (state === 'active') void checker.returned();
  });
}

// expo-updates reports the channel the app started with; a change made since is kept here.
let channel: Channel = Updates.channel === 'preview' ? 'preview' : 'production';

/** The channel this phone follows. */
export const updateChannel = (): Channel => channel;

/**
 * Switches this phone between production and preview, and returns the channel it now follows.
 * Preview needs a tester's code. Seven taps on the version in About give none, so they only
 * ever lead back to production. The choice is kept across launches by expo-updates.
 * In a build without updates nothing changes.
 */
export function toggleUpdateChannel(previewCode?: string): Channel {
  if (!Updates.isEnabled) return channel;
  const next = otherChannel(channel);
  // Production is the app's built-in setting, so going back means dropping the override.
  const headers = next === 'preview' ? previewHeaders(previewCode) : null;
  if (next === 'preview' && !headers) return channel;
  try {
    Updates.setUpdateRequestHeadersOverride(headers);
    channel = next;
  } catch {
    // Refused by expo-updates: the phone stays where it was.
  }
  return channel;
}
