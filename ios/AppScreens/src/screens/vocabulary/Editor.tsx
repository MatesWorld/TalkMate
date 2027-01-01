import { useEffect, useState } from 'react';

import type { VocabularyTerm } from '../../../contract/bridge';
import { BridgeError, useBridge } from '../../bridge';
import { useNav } from '../../nav';
import { EditorBox, EditorInput, EditorSheet, useToast } from '../../ui';
import { boxesFor, MisspellingFields, savedMessage, useFocusFields } from '../words';
import type { BoxField } from '../words';
import { problemText } from './words';

/** What the sheet opens on: a word to change, or a new one, which the promo may suggest. */
export type Editing = { original?: VocabularyTerm; term?: string };

export const editorTitle = (editing?: Editing) => (editing?.original ? 'Edit word' : 'Add word');

/**
 * Add word and Edit word. Turning Correct a misspelling off and saving clears the word's
 * misspellings.
 */
export function VocabularyEditor({ original, term: suggested }: Editing) {
  const bridge = useBridge();
  const nav = useNav();
  const toast = useToast();
  const adding = !original;
  const aliases = original?.aliases ?? [];
  const [term, setTerm] = useState(original?.term ?? suggested ?? '');
  const [correcting, setCorrecting] = useState(aliases.length > 0);
  const [boxes, setBoxes] = useState(() => boxesFor(aliases));
  const [error, setError] = useState<string | null>(null);
  const focus = useFocusFields<'word' | BoxField>();

  // A long list needs the taller sheet.
  useEffect(() => {
    if (aliases.length > 2) nav.setTall(true);
    // Once, as the sheet opens.
  }, []);

  /** Saves what is typed, or says the first problem with it, so nothing is silently dropped. */
  const submit = async () => {
    try {
      const saved = await bridge.call('vocabulary.save', {
        originalId: original?.id ?? null,
        original,
        term,
        misspellings: correcting ? boxes.map((box) => box.text) : null,
      });
      if (saved.error) setError(problemText(saved.error));
      else toast(savedMessage(term, adding));
      return !saved.error;
    } catch (error) {
      setError(
        error instanceof BridgeError && error.code === 'not_found'
          ? 'This word changed. Reopen it to see the latest version.'
          : "Couldn't save the word. Try again.",
      );
      return false;
    }
  };

  return (
    <EditorSheet
      action={adding ? 'Add word' : 'Save changes'}
      canSave={term.trim() !== ''}
      error={error}
      onSave={submit}
    >
      <MisspellingFields
        label="Word"
        example="Pria Ragunathan"
        correcting={correcting}
        onCorrecting={(on) => {
          setCorrecting(on);
          setError(null);
        }}
        boxes={boxes}
        onBoxes={(next) => {
          setBoxes(next);
          setError(null);
        }}
        focus={focus}
        word="word"
        wordBox={
          <EditorBox>
            <EditorInput
              {...focus.bind('word')}
              label="Word"
              placeholder="Priya Raghunathan"
              value={term}
              onChangeText={(typed) => {
                setTerm(typed);
                setError(null);
              }}
              autoCapitalize="none"
              autoCorrect={false}
              autoFocus={adding}
            />
          </EditorBox>
        }
      />
    </EditorSheet>
  );
}
