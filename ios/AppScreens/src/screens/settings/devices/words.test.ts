import { expect, test } from 'bun:test';

import { pairingProblem, statusLine } from './words';

const now = new Date('2026-12-23T09:15:00Z');
const synced = '2026-12-23T08:50:00Z';

test('a computer says how it stands, and when it last synced', () => {
  expect(statusLine({ state: 'upToDate', lastSynced: synced }, now)).toBe('Synced 25 minutes ago');
  expect(statusLine({ state: 'upToDate', lastSynced: null }, now)).toBe('Up to date');
  expect(statusLine({ state: 'waiting', lastSynced: synced }, now)).toBe('Synced 25 minutes ago');
  expect(statusLine({ state: 'waiting', lastSynced: null }, now)).toBe('Waiting to sync');
  expect(statusLine({ state: 'offline', lastSynced: synced }, now)).toBe('Not reachable · Synced 25 minutes ago');
  expect(statusLine({ state: 'offline', lastSynced: null }, now)).toBe('Not reachable');
  expect(statusLine({ state: 'syncing', lastSynced: synced }, now)).toBe('Syncing…');
  expect(statusLine({ state: 'failed', lastSynced: synced }, now)).toBe('Couldn’t sync. Try again.');
  expect(statusLine({ state: 'offThere', lastSynced: synced }, now)).toBe('Sync is off on that computer');
  expect(statusLine({ state: 'notSyncing', lastSynced: null }, now)).toBe('Not syncing');
  expect(statusLine({ state: 'removed', lastSynced: synced }, now)).toBe('Removed on that computer');
});

test('a pairing that worked or was closed says nothing', () => {
  expect(pairingProblem({ outcome: 'paired', name: 'Studio PC' }, 'iPhone')).toBeNull();
  expect(pairingProblem({ outcome: 'cancelled', name: null }, 'iPhone')).toBeNull();
});

test('a pairing that failed names the computer and the device', () => {
  expect(pairingProblem({ outcome: 'unreachable', name: 'Studio PC' }, 'iPad')).toBe(
    'Studio PC didn’t answer. Check that this iPad can reach it, such as on the same Wi‑Fi or VPN.',
  );
  expect(pairingProblem({ outcome: 'cameraDenied', name: null }, 'iPhone')).toBe(
    'Allow TalkMate to use the camera in Settings.',
  );
});

test('an old code points back to the unified pairing screen', () => {
  expect(pairingProblem({ outcome: 'notACode', name: null }, 'iPhone')).toContain('Settings › Devices');
});

test('a partial pairing tells the user which connection still needs attention', () => {
  expect(pairingProblem({ outcome: 'modelsOnly', name: 'PC' }, 'iPad')).toContain('Try a new code');
  expect(pairingProblem({ outcome: 'syncOnly', name: 'PC' }, 'iPhone')).toContain('Pair again');
});
