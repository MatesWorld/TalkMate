// The icons by name, as `IconName` in `TalkMateKeyboard/Icons.swift`. The drawings are
// generated from the asset catalogue (`scripts/gen-icons.mjs`).
import { drawings } from './icons.generated';
import type { Shape } from './icons.generated';

export const iconNames = [
  'home',
  'note-edit',
  'book',
  'bolt',
  'settings',
  'mic',
  'mic-off',
  'warning',
  'info',
  'sparkle',
  'history',
  'bookmark',
  'keyboard',
  'airplane',
  'rename',
  'lock-closed',
  'chat',
  'note',
  'mail',
  'copy',
  'clipboard',
  'checkmark',
  'undo',
  'delete',
  'edit',
  'add',
  'compose',
  'search',
  'open',
  'link',
  'dismiss',
  'dismiss-circle',
  'checkmark-circle',
  'circle',
  'radio-button',
  'more-vertical',
  'more-horizontal',
  'arrow-sort',
  'arrow-right',
  'arrow-down',
  'arrow-download',
  'arrow-counterclockwise',
  'refresh',
  'grid',
  'clock',
  'play',
  'stop',
  'histogram',
  'devices',
  'laptop',
  'chevron-right',
  'chevron-left',
  'chevron-up-down',
  'text-font',
  'text-bold',
  'text-italic',
  'text-underline',
  'text-strikethrough',
  'text-quote',
  'code',
  'bullet-list',
  'number-list',
  'task-list',
  'openai',
  'gemini',
  'claude',
] as const;

export type IconName = (typeof iconNames)[number];

/** Icons that point the other way in a right-to-left language (`IconName.flips`). */
const flipping: readonly IconName[] = [
  'arrow-right',
  'chevron-right',
  'chevron-left',
  'bullet-list',
  'task-list',
  'text-quote',
  'open',
  'undo',
];

export const flips = (name: IconName) => flipping.includes(name);

/**
 * The drawing for a size, as `IconName.asset`: 16 points and below are drawn separately, and
 * what is selected has a solid version. An icon without one of those falls back to what it has.
 */
export function drawing(name: IconName, filled: boolean, size: number): { box: number; shapes: Shape[] } {
  const small = size <= 16;
  const candidates = [
    small && filled ? `${name}-small-filled` : null,
    filled ? `${name}-filled` : null,
    small ? `${name}-small` : null,
    name,
  ];
  for (const candidate of candidates) {
    const found = candidate ? drawings[candidate] : undefined;
    if (found) return found;
  }
  throw new Error(`No drawing for the icon ${name}`);
}

/** For the proof page only; removed with it. Screens use `<Icon>` from `src/ui`. */
export const icons = { bolt: (drawings.bolt!.shapes[0] as { d: string }).d };
