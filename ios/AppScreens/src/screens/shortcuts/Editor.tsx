import { useEffect, useState } from 'react';
import { StyleSheet } from 'react-native';

import type { VoiceShortcut } from '../../../contract/bridge';
import { BridgeError, useBridge } from '../../bridge';
import { useNav } from '../../nav';
import { growth, useTextSize } from '../../theme';
import { EditorBox, EditorBoxButton, EditorField, EditorInput, EditorSheet, useToast } from '../../ui';
import { boxesFor, MisspellingFields, savedMessage, useFocusFields } from '../words';
import type { BoxField } from '../words';
import { problemText } from './shortcuts';

/** What the sheet opens on: a shortcut to change, or a new one, which a starter may fill in. */
export type Editing = { original?: VoiceShortcut; phrase?: string; replacement?: string };

export const editorTitle = (editing?: Editing) => (editing?.original ? 'Edit shortcut' : 'Add shortcut');

/** A line of the inserted text at the default text size, as the boxes count theirs. */
const line = 20;

/**
 * Add shortcut and Edit shortcut. Misspellings work as in Vocabulary. The keyboard icon in the
 * phrase's box adds When I type, a shorter version for typing.
 */
export function ShortcutEditor({ original, phrase: startPhrase, replacement: startReplacement }: Editing) {
  const bridge = useBridge();
  const nav = useNav();
  const toast = useToast();
  const text = useTextSize();
  const adding = !original;
  const aliases = original?.aliases ?? [];
  const [phrase, setPhrase] = useState(original?.phrase ?? startPhrase ?? '');
  const [replacement, setReplacement] = useState(original?.replacement ?? startReplacement ?? '');
  /** Null while When I type is closed. Opened, it starts empty. */
  const [typedVersion, setTypedVersion] = useState<string | null>(original?.typedVersion ?? null);
  const [correcting, setCorrecting] = useState(aliases.length > 0);
  const [boxes, setBoxes] = useState(() => boxesFor(aliases));
  const [error, setError] = useState<string | null>(null);
  const focus = useFocusFields<'phrase' | 'typedVersion' | 'replacement' | BoxField>();

  // The extra fields need the taller sheet.
  useEffect(() => {
    if (typedVersion !== null || aliases.length > 0) nav.setTall(true);
    // Once, as the sheet opens.
  }, []);

  const hasPhrase = phrase.trim() !== '';
  const phraseLabel = typedVersion === null ? 'When I say or type' : 'When I say';
  const lineHeight = line * growth('subheadline', text.category);

  /** Saves what is typed, or says the first problem with it, so nothing is silently dropped. */
  const submit = async () => {
    try {
      const saved = await bridge.call('shortcuts.save', {
        originalId: original?.id ?? null,
        original,
        phrase,
        replacement,
        typedVersion,
        misspellings: correcting ? boxes.map((box) => box.text) : null,
      });
      if (saved.error) setError(problemText(saved.error));
      else toast(savedMessage(phrase, adding));
      return !saved.error;
    } catch (error) {
      setError(
        error instanceof BridgeError && error.code === 'not_found'
          ? 'This shortcut changed. Reopen it to see the latest version.'
          : "Couldn't save the shortcut. Try again.",
      );
      return false;
    }
  };

  return (
    <EditorSheet
      action={adding ? 'Add shortcut' : 'Save changes'}
      canSave={hasPhrase && replacement.trim() !== ''}
      error={error}
      onSave={submit}
    >
      <MisspellingFields
        label={phraseLabel}
        example="my e mail"
        correcting={correcting}
        onCorrecting={(on) => {
          setCorrecting(on);
          setError(null);
          if (on) nav.setTall(true);
        }}
        boxes={boxes}
        onBoxes={(next) => {
          setBoxes(next);
          setError(null);
        }}
        focus={focus}
        word="phrase"
        wordBox={
          <EditorBox>
            <EditorInput
              {...focus.bind('phrase')}
              label={phraseLabel}
              placeholder="my email"
              value={phrase}
              onChangeText={(typed) => {
                setPhrase(typed);
                setError(null);
              }}
              autoCapitalize="none"
              autoCorrect={false}
              autoFocus={adding && !hasPhrase}
            />
            {typedVersion === null && hasPhrase ? (
              <EditorBoxButton
                icon="keyboard"
                size={18}
                label="Type something shorter"
                onPress={() => {
                  setTypedVersion('');
                  setError(null);
                  nav.setTall(true);
                  // Once the new field is there to take it.
                  focus.focus('typedVersion');
                }}
              />
            ) : null}
          </EditorBox>
        }
      />
      {typedVersion !== null ? (
        <EditorField label="When I type">
          <EditorInput
            {...focus.bind('typedVersion')}
            label="When I type"
            value={typedVersion}
            onChangeText={(typed) => {
              setTypedVersion(typed);
              setError(null);
            }}
            autoCapitalize="none"
            autoCorrect={false}
          />
          <EditorBoxButton
            icon="dismiss"
            size={13}
            label="Remove typed version"
            onPress={() => {
              if (focus.focused() === 'typedVersion') focus.focus('phrase');
              setTypedVersion(null);
              setError(null);
            }}
          />
        </EditorField>
      ) : null}
      <EditorField label="Insert this instead">
        <EditorInput
          {...focus.bind('replacement')}
          label="Insert this instead"
          placeholder="sam@example.com"
          value={replacement}
          onChangeText={(typed) => {
            setReplacement(typed);
            setError(null);
          }}
          multiline
          // Three lines tall, growing to eight, then it scrolls.
          style={[styles.replacement, { minHeight: 3 * lineHeight, maxHeight: 8 * lineHeight }]}
          autoCapitalize="none"
          autoCorrect={false}
        />
      </EditorField>
    </EditorSheet>
  );
}

const styles = StyleSheet.create({ replacement: { textAlignVertical: 'top' } });
