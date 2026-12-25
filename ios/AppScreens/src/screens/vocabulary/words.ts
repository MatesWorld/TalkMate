// Vocabulary's rules that are not layout. No React Native here, so tests can read it.
import type { VocabularyProblem, VocabularyTerm } from '../../../contract/bridge';
import { applyOrder } from '../../ui/order';
import type { CollectionOrder } from '../../ui/order';
import { contains, needle } from '../words/text';

/** The words a search finds, by the word or any of its misspellings, in the chosen order. */
export function shownTerms(terms: readonly VocabularyTerm[], query: string, order: CollectionOrder): VocabularyTerm[] {
  const search = needle(query);
  const found = terms.filter(
    (term) => search === '' || contains(term.term, search) || term.aliases.some((alias) => contains(alias, search)),
  );
  return applyOrder(order, found, (term) => term.term);
}

/** Why a word was not saved, in the editor's words (`VocabularyEditor.message`). */
export function problemText(problem: VocabularyProblem): string {
  switch (problem.code) {
    case 'noMisspelling':
      return 'Enter a misspelling first';
    case 'duplicate':
      return `“${problem.term ?? ''}” is already in your vocabulary`;
    case 'sameAsWord':
      return "A misspelling can't be the same as the word";
    case 'alreadyCorrected':
      return `“${problem.misspelling ?? ''}” already corrects to ${problem.term ?? ''}`;
    default:
      return 'Use at least 3 characters';
  }
}
