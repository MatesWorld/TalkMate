import { expect, test } from 'bun:test';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

import { AWAY_BEFORE_CHECK_MS, createTapCounter, createUpdateChecker, otherChannel, previewHeaders } from './policy';

/** A clock the test moves, and a server whose answers the test sets. */
function setup() {
  const clock = { now: 1_000_000 };
  const calls: string[] = [];
  const server = { available: false, checkFails: false, downloadFails: false };
  const checker = createUpdateChecker(
    {
      check: async () => {
        calls.push('check');
        if (server.checkFails) throw new Error('offline');
        return server.available;
      },
      download: async () => {
        calls.push('download');
        if (server.downloadFails) throw new Error('offline');
      },
    },
    () => clock.now,
  );
  /** Leaves the app, waits, and comes back. */
  const away = async (ms: number) => {
    checker.left();
    clock.now += ms;
    await checker.returned();
  };
  return { clock, calls, server, checker, away };
}

test('a short time away asks nothing', async () => {
  const { calls, away } = setup();
  await away(AWAY_BEFORE_CHECK_MS - 1);
  expect(calls).toEqual([]);
});

test('coming back after 15 minutes checks, and downloads only what is offered', async () => {
  const { calls, server, away } = setup();
  await away(AWAY_BEFORE_CHECK_MS);
  expect(calls).toEqual(['check']);
  server.available = true;
  await away(AWAY_BEFORE_CHECK_MS);
  expect(calls).toEqual(['check', 'check', 'download']);
});

test('becoming active without having left asks nothing', async () => {
  const { calls, clock, checker } = setup();
  clock.now += AWAY_BEFORE_CHECK_MS * 10;
  await checker.returned();
  expect(calls).toEqual([]);
});

test('the time away counts from the first moment the app left', async () => {
  const { calls, clock, checker } = setup();
  checker.left();
  clock.now += AWAY_BEFORE_CHECK_MS;
  checker.left();
  await checker.returned();
  expect(calls).toEqual(['check']);
});

test('a failed check or download is silent and tried again at the next return', async () => {
  const { calls, server, away } = setup();
  server.checkFails = true;
  await away(AWAY_BEFORE_CHECK_MS);
  expect(calls).toEqual(['check']);

  server.checkFails = false;
  server.available = true;
  server.downloadFails = true;
  await away(1);
  expect(calls).toEqual(['check', 'check', 'download']);

  server.downloadFails = false;
  await away(1);
  expect(calls).toEqual(['check', 'check', 'download', 'check', 'download']);

  // Once it has worked, short visits are quiet again.
  await away(1);
  expect(calls.length).toBe(5);
});

test('a second return while a check is running does not start another', async () => {
  const clock = { now: 0 };
  let finish = (_available: boolean) => {};
  let checks = 0;
  const checker = createUpdateChecker(
    {
      check: () => {
        checks += 1;
        return new Promise<boolean>((resolve) => (finish = resolve));
      },
      download: async () => {},
    },
    () => clock.now,
  );
  checker.left();
  clock.now += AWAY_BEFORE_CHECK_MS;
  const first = checker.returned();
  checker.left();
  clock.now += AWAY_BEFORE_CHECK_MS;
  await checker.returned();
  expect(checks).toBe(1);
  finish(false);
  await first;
});

test('seven quick taps switch the channel; a pause starts the count over', () => {
  const clock = { now: 10_000 };
  const tap = createTapCounter(() => clock.now);
  const taps = (count: number) => Array.from({ length: count }, () => ((clock.now += 200), tap()));
  expect(taps(7)).toEqual([false, false, false, false, false, false, true]);
  expect(taps(6)).toEqual([false, false, false, false, false, false]);
  clock.now += 5_000;
  expect(taps(7).at(-1)).toBe(true);
  expect(otherChannel('production')).toBe('preview');
  expect(otherChannel('preview')).toBe('production');
});

test('a phone asks for preview only with a tester\'s code', () => {
  expect(previewHeaders()).toBeNull();
  expect(previewHeaders('')).toBeNull();
  expect(previewHeaders('   ')).toBeNull();
  // Not a header's value: a line break would start another header.
  expect(previewHeaders('sam-7f3k\nexpo-channel-name: preview')).toBeNull();
  expect(previewHeaders('s\u00e4m')).toBeNull();
  expect(previewHeaders(' sam-7f3k ')).toEqual({
    'expo-channel-name': 'preview',
    'x-talkmate-preview-code': 'sam-7f3k',
  });
});

// Proven on the Mac: reloading JavaScript while the app runs leaves its pages blank for good.
// A downloaded update waits for the next cold start, so no screen may ask for a reload.
test('no screen ever reloads the JavaScript', () => {
  const root = join(import.meta.dir, '..', '..');
  const sources = (folder: string): string[] =>
    readdirSync(folder, { withFileTypes: true }).flatMap((entry) =>
      entry.isDirectory()
        ? sources(join(folder, entry.name))
        : /\.(ts|tsx|js)$/.test(entry.name) && !/\.test\.tsx?$/.test(entry.name)
          ? [join(folder, entry.name)]
          : [],
    );
  const reloads = /reloadAsync|reloadAppAsync|DevSettings\s*\.\s*reload|NativeModules\s*\.\s*DevSettings/;
  const offenders = [join(root, 'index.js'), ...sources(join(root, 'src')), ...sources(join(root, 'contract'))].filter(
    (file) => reloads.test(readFileSync(file, 'utf8')),
  );
  expect(offenders).toEqual([]);
});
