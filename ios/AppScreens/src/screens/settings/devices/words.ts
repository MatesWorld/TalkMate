// The words of Settings › Devices that depend on a value (`DevicesView.swift`).
import type { DevicePairing, Devices, SyncKind } from '../../../../contract/bridge';
import { relativeNamed } from './relative';

/** What two paired devices can share, with the name each has here. */
export const deviceKinds: readonly { kind: SyncKind; title: string }[] = [
  { kind: 'shortcut', title: 'Shortcuts' },
  { kind: 'vocabulary', title: 'Vocabulary' },
  { kind: 'note', title: 'Notes' },
  { kind: 'dictation', title: 'Recent dictations' },
  { kind: 'clipboard', title: 'Clipboard' },
];

type Computer = Devices['computers'][number];

/** How the computer stands, and when the two last synced. */
export function statusLine(computer: Pick<Computer, 'state' | 'lastSynced'>, now: Date): string {
  const synced = computer.lastSynced ? `Synced ${relativeNamed(new Date(computer.lastSynced), now)}` : null;
  switch (computer.state) {
    case 'waiting':
      return synced ?? 'Waiting to sync';
    case 'failed':
      return 'Couldn’t sync. Try again.';
    case 'syncing':
      return 'Syncing…';
    case 'upToDate':
      return synced ?? 'Up to date';
    case 'offline':
      return ['Not reachable', synced].filter(Boolean).join(' · ');
    case 'offThere':
      return 'Sync is off on that computer';
    case 'notSyncing':
      return 'Not syncing';
    case 'removed':
      return 'Removed on that computer';
  }
}

/** Why a pairing did not happen, or nothing when it did or the user closed the camera. */
export function pairingProblem(pairing: DevicePairing, device: string): string | null {
  switch (pairing.outcome) {
    case 'paired':
    case 'cancelled':
      return null;
    case 'multiple':
      return 'Close the pairing code on other computers and try again.';
    case 'modelsOnly':
      return 'Sync didn’t connect. Try a new code from Devices.';
    case 'syncOnly':
      return 'Sync is connected. Pair again to set up transcription.';
    case 'cameraDenied':
      return 'Allow TalkMate to use the camera in Settings.';
    case 'notACode':
      return 'Use a new code from Settings › Devices on your computer.';
    case 'unreachable':
      return `${pairing.name ?? 'Your computer'} didn’t answer. Check that this ${device} can reach it, such as on the same Wi‑Fi or VPN.`;
    case 'wrongCode':
      return 'Check the code on your computer and try again.';
    case 'failed':
      return 'Pairing didn’t finish. Try a new code.';
  }
}
