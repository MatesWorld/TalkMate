// The Vocabulary tab: terms TalkMate should spell the user's way, each with any misspellings
// it should correct to that term.
import { useCallback, useMemo, useState } from 'react';
import { StyleSheet, View } from 'react-native';

import type { VocabularyTerm } from '../../../contract/bridge';
import { useSnapshot } from '../../bridge';
import { page, sheet, useNav } from '../../nav';
import type { Routes } from '../../nav';
import { corner, palette, sans } from '../../theme';
import { CollectionRow, FlowLayout, LoadState, OnInkChip, Press, surface, Txt } from '../../ui';
import type { CollectionOrder } from '../../ui';
import { CollectionPage, counted, needle, useDelete, usePromoHidden } from '../words';
import { editorTitle, VocabularyEditor } from './Editor';
import type { Editing } from './Editor';
import { shownTerms } from './words';

type VocabularyRoutes = { list: undefined; editor: Editing | undefined };

const suggestions = ['TalkMate', 'ChatGPT', 'Reddit', 'iOS'];

function VocabularyList() {
  const nav = useNav<VocabularyRoutes>();
  const vocabulary = useSnapshot('vocabulary.list', { changed: 'vocabulary.changed' });
  const promo = usePromoHidden('vocabulary.promoHidden');
  const [query, setQuery] = useState('');
  const [order, setOrder] = useState<CollectionOrder>('newest');
  const remove = useDelete('word', "Couldn't delete the word. Try again.");

  // The app leaves out the words that wait to be deleted.
  const terms = vocabulary.data?.terms;
  const shown = useMemo(() => shownTerms(terms ?? [], query, order), [terms, query, order]);
  const row = useCallback(
    (term: VocabularyTerm) => (
      <TermRow
        term={term}
        onEdit={() => nav.open('editor', { original: term })}
        onDelete={() => remove(term.id, `Deleted “${term.term}”`)}
      />
    ),
    [nav, remove],
  );

  if (!terms || promo.hidden === undefined) return <LoadState of={[vocabulary]} />;
  const searching = needle(query) !== '';
  return (
    <CollectionPage
      title="Vocabulary"
      action="New word"
      compactAction="New"
      onAdd={() => nav.open('editor', undefined)}
      promo={{
        hidden: promo.hidden,
        set: promo.set,
        reopen: 'Show more about Vocabulary',
        backdrop: 'vocabulary',
        title: 'TalkMate learns your words',
        message: 'Add names, jargon and acronyms once. TalkMate spells them the same way after that.',
        children: (
          <FlowLayout>
            {suggestions.map((term) => (
              <Press key={term} onPress={() => nav.open('editor', { term })} accessibilityHint="Add this term">
                <OnInkChip text={term} />
              </Press>
            ))}
          </FlowLayout>
        ),
      }}
      prompt="Search your vocabulary"
      query={query}
      onQuery={setQuery}
      order={order}
      onOrder={setOrder}
      count={terms.length > 0 ? counted(shown.length, 'term', 'terms') : null}
      empty={
        searching
          ? { title: 'No matching words' }
          : // While the promo shows, it is the empty state.
            promo.hidden
            ? { title: 'No words yet', icon: 'book' }
            : null
      }
      items={shown}
      keyOf={(term) => term.id}
      row={row}
    />
  );
}

/** A word, over its misspellings. */
function TermRow({ term, onEdit, onDelete }: { term: VocabularyTerm; onEdit: () => void; onDelete: () => void }) {
  return (
    <CollectionRow name={term.term} onEdit={onEdit} onDelete={onDelete}>
      <View style={styles.label}>
        <View style={styles.name}>
          <Txt font={sans('subheadline', 'medium')} lines={1} style={styles.shrinks}>
            {term.term}
          </Txt>
          {/* Learned from the user's edits to a dictation, not typed in. */}
          {term.addedFromSuggestion ? (
            <View style={styles.learned}>
              <Txt font={sans('caption1')} color={palette.muted} lines={1}>
                Learned
              </Txt>
            </View>
          ) : null}
        </View>
        {term.aliases.length > 0 ? (
          <Txt font={sans('footnote')} color={palette.muted} lines={1}>
            {term.aliases.join(', ')}
          </Txt>
        ) : null}
      </View>
    </CollectionRow>
  );
}

const routes: Routes<VocabularyRoutes> = {
  // The page draws its own title, with the button beside it.
  list: page(VocabularyList, { header: false }),
  editor: sheet<VocabularyRoutes['editor']>(VocabularyEditor, { title: editorTitle }),
};

export const Vocabulary = surface('vocabulary', routes, 'list');

const styles = StyleSheet.create({
  label: { gap: 2 },
  name: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  shrinks: { flexShrink: 1 },
  learned: {
    flexShrink: 0,
    paddingHorizontal: 6,
    paddingVertical: 1,
    backgroundColor: palette.tile,
    borderRadius: corner.small,
    borderCurve: 'continuous',
  },
});
