// The misspelling boxes of Add word and Add shortcut (`MisspellingBox` and `MisspellingFields`
// in VocabularyView.swift), as plain rules. No React Native here, so tests can read it.

/** One misspelling box. Its id keeps focus and typing on the right box as others come and go. */
export type Box = { id: string; text: string };

let made = 0;

export const newBox = (text = ''): Box => ({ id: `box-${++made}`, text });

/** A box for each saved misspelling, or one empty box. */
export function boxesFor(misspellings: readonly string[]): Box[] {
  return misspellings.length === 0 ? [newBox()] : misspellings.map((text) => newBox(text));
}

/**
 * How many boxes show at once, the same for as long as the sheet is open: two leave room for
 * the keyboard, and a longer saved list shows up to four.
 */
export const rowsFor = (count: number) => Math.min(Math.max(count, 2), 4);

/** The height of `count` boxes of `box` points with 8pt between them. */
export const listHeight = (count: number, box: number) => count * (box + 8) - 8;

/**
 * Add another misspelling: a new box, or `existing` when the last box is still empty and takes
 * the focus instead.
 */
export function added(boxes: readonly Box[]): { boxes: Box[]; focus: string } {
  const last = boxes[boxes.length - 1];
  if (last && last.text.trim() === '') return { boxes: [...boxes], focus: last.id };
  const box = newBox();
  return { boxes: [...boxes, box], focus: box.id };
}

/** Removes a box and names the one before it, which takes the focus. */
export function removed(boxes: readonly Box[], id: string): { boxes: Box[]; focus: string | null } {
  const index = boxes.findIndex((box) => box.id === id);
  if (index < 0) return { boxes: [...boxes], focus: null };
  const left = boxes.filter((box) => box.id !== id);
  return { boxes: left, focus: left[Math.max(0, index - 1)]?.id ?? null };
}

/** What VoiceOver calls a box's ✕. */
export function removeLabel(text: string): string {
  const typed = text.trim();
  return typed === '' ? 'Remove misspelling' : `Remove “${typed}”`;
}
