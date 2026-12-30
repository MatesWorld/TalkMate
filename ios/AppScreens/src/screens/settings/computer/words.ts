// The words of Settings › Computer that depend on a value (`ComputerView.swift`).
import { ownerAPIModel } from '../../../../contract/bridge';
import type { Computer, ComputerModel, ComputerPicker } from '../../../../contract/bridge';
import { formatShare } from '../usage/format';

/** What the row beside the computer's name says. Off, the computer is not asked. */
export function computerStatus(computer: Pick<Computer, 'inUse' | 'reachable'>): string | null {
  if (!computer.inUse) return 'Off';
  if (computer.reachable === null) return null;
  return computer.reachable ? 'Connected' : 'Not reachable now';
}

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
