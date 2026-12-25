// The Shortcuts tab. The same shortcuts work when speaking and typing.
import { useCallback, useMemo, useState } from 'react';
import { StyleSheet, View } from 'react-native';

import type { VoiceShortcut } from '../../../contract/bridge';
import { useSnapshot } from '../../bridge';
import { page, sheet, useNav } from '../../nav';
import type { Routes } from '../../nav';
import { corner, onInkTile, palette, sans, sansItalic, wash } from '../../theme';
import { CollectionRow, Icon, LoadState, MappedRow, Press, surface, Txt } from '../../ui';
import type { CollectionOrder } from '../../ui';
import { CollectionPage, counted, needle, useDelete, usePromoHidden } from '../words';
import { editorTitle, ShortcutEditor } from './Editor';
import type { Editing } from './Editor';
import { oneLine, shownShortcuts, starters } from './shortcuts';

type ShortcutsRoutes = { list: undefined; editor: Editing | undefined };

function ShortcutsList() {
  const nav = useNav<ShortcutsRoutes>();
  const saved = useSnapshot('shortcuts.list', { changed: 'shortcuts.changed' });
  const promo = usePromoHidden('shortcuts.promoHidden');
  const [query, setQuery] = useState('');
  const [order, setOrder] = useState<CollectionOrder>('newest');
  const remove = useDelete('shortcut', "Couldn't delete the shortcut. Try again.");

  // The app leaves out the shortcuts that wait to be deleted.
  const shortcuts = saved.data?.shortcuts;
  const shown = useMemo(() => shownShortcuts(shortcuts ?? [], query, order), [shortcuts, query, order]);
  const row = useCallback(
    (shortcut: VoiceShortcut) => (
      <CollectionRow
        name={shortcut.phrase}
        onEdit={() => nav.open('editor', { original: shortcut })}
        onDelete={() => remove(shortcut.id, `Deleted “${shortcut.phrase}”`)}
      >
        <MappedRow lead={shortcut.phrase} trail={oneLine(shortcut.replacement)} typedVersion={shortcut.typedVersion} />
      </CollectionRow>
    ),
    [nav, remove],
  );

  if (!shortcuts || promo.hidden === undefined) return <LoadState of={[saved]} />;
  const searching = needle(query) !== '';
  return (
    <CollectionPage
      title="Shortcuts"
      action="New shortcut"
      compactAction="New"
      onAdd={() => nav.open('editor', undefined)}
      promo={{
        hidden: promo.hidden,
        set: promo.set,
        reopen: 'Show more about Shortcuts',
        backdrop: 'shortcuts',
        title: 'Say or type a word, get a whole phrase',
        message: 'Save the phrases you write over and over. Then say or type a word to drop them in.',
        children: (
          <View style={styles.starters}>
            {starters.map((starter) => (
              <Press
                key={starter.phrase}
                onPress={() => nav.open('editor', { phrase: starter.phrase, replacement: starter.replacement })}
                accessibilityHint="Add this shortcut"
                style={styles.starter}
              >
                {/* The phrase over all of its text, across the banner. */}
                <View style={styles.starterWords}>
                  <Txt font={sansItalic('subheadline')} color={palette.onInk}>
                    “{starter.phrase}”
                  </Txt>
                  <Txt font={sans('footnote')} color={wash('onInk', 0.8)}>
                    {starter.replacement}
                  </Txt>
                </View>
                <Icon name="add" size={16} color={palette.onInk} />
              </Press>
            ))}
          </View>
        ),
      }}
      prompt="Search your shortcuts"
      query={query}
      onQuery={setQuery}
      order={order}
      onOrder={setOrder}
      count={shortcuts.length > 0 ? counted(shown.length, 'shortcut', 'shortcuts') : null}
      empty={
        searching
          ? { title: 'No matching shortcuts' }
          : // While the promo shows, it is the empty state.
            promo.hidden
            ? { title: 'No shortcuts yet', icon: 'bolt' }
            : null
      }
      items={shown}
      keyOf={(shortcut) => shortcut.id}
      row={row}
    />
  );
}

const routes: Routes<ShortcutsRoutes> = {
  // The page draws its own title, with the button beside it.
  list: page(ShortcutsList, { header: false }),
  editor: sheet<ShortcutsRoutes['editor']>(ShortcutEditor, { title: editorTitle }),
};

export const Shortcuts = surface('shortcuts', routes, 'list');

const styles = StyleSheet.create({
  starters: { gap: 8 },
  starter: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 12,
    minHeight: 44,
    paddingHorizontal: 16,
    paddingVertical: 11,
    backgroundColor: onInkTile,
    borderRadius: corner.control,
    borderCurve: 'continuous',
  },
  starterWords: { flex: 1, minWidth: 0, gap: 3 },
});
