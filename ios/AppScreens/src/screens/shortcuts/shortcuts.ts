// Shortcuts' rules that are not layout. No React Native here, so tests can read it.
import type { ShortcutProblem, VoiceShortcut } from '../../../contract/bridge';
import { applyOrder } from '../../ui/order';
import type { CollectionOrder } from '../../ui/order';
import { contains, needle } from '../words/text';

/** The shortcuts a search finds, by phrase, typed version or inserted text, in the chosen order. */
export function shownShortcuts(
  shortcuts: readonly VoiceShortcut[],
  query: string,
  order: CollectionOrder,
): VoiceShortcut[] {
  const search = needle(query);
  const found = shortcuts.filter(
    (shortcut) =>
      search === '' ||
      contains(shortcut.phrase, search) ||
      contains(shortcut.replacement, search) ||
      (shortcut.typedVersion !== null && contains(shortcut.typedVersion, search)),
  );
  return applyOrder(order, found, (shortcut) => shortcut.phrase);
}

/** The inserted text on one line, with ↵ where its lines break. */
export function oneLine(replacement: string): string {
  return replacement
    .split(/[\n\r\u2028\u2029\u0085\v\f]+/)
    .filter((line) => line !== '')
    .join(' ↵ ');
}

/** Why a shortcut was not saved, in the editor's words (`ShortcutEditor.message`). */
export function problemText(problem: ShortcutProblem): string {
  switch (problem.code) {
    case 'typedConflict':
      // The app's own sentence.
      return problem.message ?? '';
    case 'noMisspelling':
      return 'Enter a misspelling first';
    case 'duplicate':
      return 'You already have this shortcut';
    case 'sameAsWord':
      return "A misspelling can't be the same as the shortcut";
    case 'alreadyCorrected':
      return `“${problem.misspelling ?? ''}” is already used by the shortcut ${problem.phrase ?? ''}`;
    default:
      return 'Misspellings need at least 3 characters';
  }
}

/** The starters in the promo; tapping one opens the editor with it filled in. */
export const starters = [
  { phrase: 'email sign off', replacement: 'Best regards, [Your name]' },
  { phrase: 'running late', replacement: "I'm running about 10 minutes late. Sorry for the delay." },
  { phrase: 'my LinkedIn', replacement: 'linkedin.com/in/your-name' },
] as const;
