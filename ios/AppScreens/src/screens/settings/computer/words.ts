// The words of Settings › Computer that depend on a value (`ComputerView.swift`).
import { ownerAPIModel } from '../../../../contract/bridge';
import type { Computer, ComputerModel, ComputerPairing, ComputerPicker } from '../../../../contract/bridge';
import { formatShare } from '../usage/format';

/** What the row beside the computer's name says. Off, the computer is not asked. */
export function computerStatus(computer: Pick<Computer, 'inUse' | 'reachable'>): string | null {
  if (!computer.inUse) return 'Off';
  if (computer.reachable === null) return null;
  return computer.reachable ? 'Connected' : 'Not reachable now';
}

/** What stays true while the computer is paired, under its card. */
export const useNote = (inUse: boolean, device: string) =>
  inUse
    ? `If your computer is unavailable, TalkMate uses this ${device}’s settings, including any API providers you chose.`
    : `Your computer stays paired. TalkMate uses this ${device}’s settings, including any API providers you chose.`;

/** The computer's own settings show only while it is in use and answers. */
export const showsShared = (computer: Pick<Computer, 'inUse' | 'reachable' | 'shared'>) =>
  computer.inUse && computer.reachable === true && computer.shared !== null;

/**
 * A picker's choices by the names shown: the owner's API model and no model are named here,
 * the rest by the computer.
 */
export function pickerOptions(picker: ComputerPicker): { id: string; title: string }[] {
  return picker.options.map((option) => {
    if (option.id === ownerAPIModel) return { id: option.id, title: 'API model' };
    return { id: option.id, title: option.id === '' ? option.title || 'None' : option.title };
  });
}

/** Why a pairing did not happen, or nothing when it did or the user closed the camera. */
export function pairingProblem(pairing: ComputerPairing, device: string): string | null {
  const name = pairing.name ?? 'Your computer';
  switch (pairing.outcome) {
    case 'paired':
    case 'cancelled':
      return null;
    case 'cameraDenied':
      return 'Allow TalkMate to use the camera in Settings, or paste the code.';
    case 'notACode':
      return 'This is not a code from TalkMate on your computer.';
    case 'outdated':
      return 'This code is out of date. Show a new code on your computer and scan it.';
    case 'noAnswer':
      return `${name} did not answer. Check that TalkMate is open on it, and that it is on the same Wi-Fi as this ${device}.`;
    case 'wrongCode':
      return 'This code no longer works. Show a new one on your computer.';
    case 'failed':
      return `TalkMate could not connect to ${name}.`;
  }
}

type ModelState = Pick<ComputerModel, 'downloading' | 'size' | 'inUse' | 'installed'>;

/** The line under a model's name: its download, whether it is in use, its size. */
export function modelState(model: ModelState, locale?: string): string {
  if (model.downloading !== null) return `Downloading ${formatShare(model.downloading, 0, locale)}`;
  const parts = (...texts: (string | null)[]) => texts.filter(Boolean).join(' · ');
  if (model.inUse) return parts('In use', model.size);
  return model.installed ? (model.size ?? 'Downloaded') : parts(model.size, 'Not downloaded');
}

/** What the button at the end of a model's row does, if it has one. A model in use has none. */
export function modelAction(model: ModelState): 'stop' | 'download' | 'remove' | null {
  if (model.downloading !== null) return 'stop';
  if (!model.installed) return 'download';
  return model.inUse ? null : 'remove';
}
