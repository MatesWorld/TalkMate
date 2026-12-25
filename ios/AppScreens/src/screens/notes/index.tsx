// The Notes tab's list: text the user keeps, as a searchable list. A note opens in the Swift
// editor, which the app pushes over this surface (`notes.open`).
import { useCallback, useMemo, useState } from 'react';
import { StyleSheet, View } from 'react-native';

import type { NoteRow } from '../../../contract/bridge';
import { useBridge, useSnapshot } from '../../bridge';
import { page } from '../../nav';
import type { Routes } from '../../nav';
import { palette, sans } from '../../theme';
import { CollectionRow, FlowLayout, LoadState, OnInkChip, Press, surface, Txt } from '../../ui';
import type { CollectionOrder } from '../../ui';
import { CollectionPage, counted, tell, useDelete, usePromoHidden } from '../words';
import { noteDay, noteName, shownNotes, starters } from './notes';

type NotesRoutes = { list: undefined };

function NotesList() {
  const bridge = useBridge();
  const saved = useSnapshot('notes.list', { changed: 'notes.changed' });
  const promo = usePromoHidden('notes.promoHidden');
  const [query, setQuery] = useState('');
  const [order, setOrder] = useState<CollectionOrder>('newest');
  const remove = useDelete('note', "Couldn't delete the note. Try again.");

  /** Opens the editor on a note, or on a new one, which may start with a title. */
  const open = useCallback(
    (id: string | null, title?: string) => {
      bridge.call('notes.open', { id, title }).catch(() => tell(bridge, "Couldn't open the note. Try again."));
    },
    [bridge],
  );

  // The app leaves out the notes that wait to be deleted.
  const notes = saved.data?.notes;
  const shown = useMemo(() => shownNotes(notes ?? [], query, order), [notes, query, order]);
  const row = useCallback(
    (note: NoteRow) => {
      const name = noteName(note);
      return (
        <CollectionRow name={name} onEdit={() => open(note.id)} onDelete={() => remove(note.id, `Deleted “${name}”`)}>
          <View style={styles.label}>
            <Txt font={sans('subheadline', 'medium')} lines={1}>
              {name}
            </Txt>
            <View style={styles.detail}>
              <Txt font={sans('footnote')} color={palette.secondary} lines={1} style={styles.preview}>
                {note.preview}
              </Txt>
              {note.updatedAt ? (
                <Txt font={sans('footnote')} color={palette.muted} lines={1} style={styles.day}>
                  {noteDay(note.updatedAt, new Date())}
                </Txt>
              ) : null}
            </View>
          </View>
        </CollectionRow>
      );
    },
    [open, remove],
  );

  if (!notes || promo.hidden === undefined) return <LoadState of={[saved]} />;
  return (
    <CollectionPage
      title="Notes"
      action="New note"
      onAdd={() => open(null)}
      promo={{
        hidden: promo.hidden,
        set: promo.set,
        reopen: 'Show more about Notes',
        backdrop: 'notes',
        title: 'Think out loud, keep it',
        message: 'Talk through an idea or a plan. TalkMate keeps it as a note.',
        children: (
          <FlowLayout>
            {starters.map((title) => (
              <Press key={title} onPress={() => open(null, title)} accessibilityHint="Start this note">
                <OnInkChip text={title} />
              </Press>
            ))}
          </FlowLayout>
        ),
      }}
      prompt="Search notes"
      query={query}
      onQuery={setQuery}
      order={order}
      onOrder={setOrder}
      count={notes.length > 0 ? counted(shown.length, 'note', 'notes') : null}
      empty={
        notes.length === 0
          ? // While the promo shows, it is the empty state.
            promo.hidden
            ? { title: 'No notes yet', icon: 'note-edit' }
            : null
          : { title: 'No matching notes' }
      }
      items={shown}
      keyOf={(note) => note.id}
      row={row}
    />
  );
}

// The page draws its own title, with the button beside it. The app's own stack is around this
// surface, for the editor.
const routes: Routes<NotesRoutes> = { list: page(NotesList, { header: false }) };

export const Notes = surface('notes', routes, 'list');

const styles = StyleSheet.create({
  label: { gap: 2 },
  detail: { flexDirection: 'row', alignItems: 'center', gap: 10 },
  preview: { flex: 1 },
  day: { flexShrink: 0 },
});
