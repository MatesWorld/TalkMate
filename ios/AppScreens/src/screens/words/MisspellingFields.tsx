import { useEffect, useRef, useState } from 'react';
import { ScrollView, StyleSheet, View } from 'react-native';

import { palette, sans, useTextSize } from '../../theme';
import {
  AccentSwitch,
  EditorBox,
  EditorBoxButton,
  EditorInput,
  EditorLabel,
  Icon,
  Press,
  Txt,
  useEditorBoxHeight,
} from '../../ui';
import { added, listHeight, removed, removeLabel, rowsFor } from './boxes';
import type { Box } from './boxes';
import type { FocusFields } from './hooks';

/** The focus name of a misspelling box. */
export type BoxField = `box:${string}`;
export const boxField = (id: string): BoxField => `box:${id}`;

const arrowSize = 15;

/**
 * The misspelling layout shared by Vocabulary and Shortcuts: the word's box, then the Correct a
 * misspelling switch. While the switch is on, one box per misspelling stands on the left,
 * pointing at the word, which is level with the middle of the list.
 *
 * The word never moves while boxes come and go: the space over the list is what the list still
 * has to grow by, half of it upwards. A longer list scrolls inside itself. Accessibility text
 * sizes stack the two instead, word first.
 */
export function MisspellingFields<Field extends string>({
  label,
  example,
  correcting,
  onCorrecting,
  boxes,
  onBoxes,
  focus,
  word,
  wordBox,
}: {
  /** Names the word's field. */
  label: string;
  /** What an empty misspelling box shows. */
  example: string;
  correcting: boolean;
  onCorrecting: (on: boolean) => void;
  boxes: Box[];
  onBoxes: (boxes: Box[]) => void;
  focus: FocusFields<Field | BoxField>;
  /** The focus name of the word's field. */
  word: Field;
  /** The word's own box, which the editor draws. */
  wordBox: React.ReactNode;
}) {
  const text = useTextSize();
  const box = useEditorBoxHeight();
  // The same for as long as the sheet is open.
  const [rows] = useState(() => rowsFor(boxes.length));
  const list = useRef<React.ComponentRef<typeof ScrollView>>(null);
  const count = useRef(boxes.length);

  // A new box is scrolled to, and the list's scroll bar shows for a moment.
  useEffect(() => {
    if (boxes.length > count.current) list.current?.scrollToEnd({ animated: true });
    if (boxes.length !== count.current) list.current?.flashScrollIndicators();
    count.current = boxes.length;
  }, [boxes.length]);

  const add = () => {
    const next = added(boxes);
    onBoxes(next.boxes);
    focus.focus(boxField(next.focus));
  };
  const remove = (id: string) => {
    const next = removed(boxes, id);
    onBoxes(next.boxes);
    if (next.focus) focus.focus(boxField(next.focus));
  };
  const toggle = (on: boolean) => {
    onCorrecting(on);
    const first = boxes[0];
    focus.focus(on && first ? boxField(first.id) : word);
  };

  const fields = boxes.map((item) => (
    <EditorBox key={item.id}>
      <EditorInput
        {...focus.bind(boxField(item.id))}
        label="Misspelling"
        placeholder={example}
        value={item.text}
        onChangeText={(typed) =>
          onBoxes(boxes.map((other) => (other.id === item.id ? { ...other, text: typed } : other)))
        }
        autoCapitalize="none"
        autoCorrect={false}
      />
      {boxes.length > 1 ? (
        <EditorBoxButton icon="dismiss" size={13} label={removeLabel(item.text)} onPress={() => remove(item.id)} />
      ) : null}
    </EditorBox>
  ));

  const wordColumn = (above: number) => (
    <View nativeID="word" style={styles.column}>
      <EditorLabel text={label} />
      <View style={{ paddingTop: above }}>{wordBox}</View>
    </View>
  );

  const full = listHeight(rows, box);
  const shown = listHeight(Math.min(boxes.length, rows), box);

  return (
    <>
      <View style={styles.group}>
        {text.accessibility ? (
          <View style={styles.stacked}>
            {wordColumn(0)}
            {correcting ? (
              <View style={styles.misspellings}>
                <EditorLabel text="Misspellings" />
                {fields}
              </View>
            ) : null}
          </View>
        ) : (
          // VoiceOver reads the word first, then its misspellings. Always a view of its own: one
          // that came and went with the switch would move the word's field to another parent,
          // which takes the caret from it and drops the keyboard.
          <View
            collapsable={false}
            style={styles.columns}
            experimental_accessibilityOrder={correcting ? ['word', 'misspellings'] : undefined}
          >
            {correcting ? (
              <>
                <View nativeID="misspellings" style={styles.column}>
                  <EditorLabel text="Misspellings" />
                  <View style={{ paddingTop: (full - shown) / 2 }}>
                    <ScrollView
                      ref={list}
                      style={{ height: shown }}
                      contentContainerStyle={styles.boxes}
                      alwaysBounceVertical={false}
                      keyboardShouldPersistTaps="handled"
                    >
                      {fields}
                    </ScrollView>
                  </View>
                </View>
                {/* Level with the middle of the list, under a label's height. */}
                <View style={styles.arrow}>
                  <EditorLabel text=" " />
                  <View style={{ paddingTop: (full - text.scaled(arrowSize)) / 2 }}>
                    <Icon name="arrow-right" size={arrowSize} color={palette.whisper} />
                  </View>
                </View>
              </>
            ) : null}
            {wordColumn(correcting ? (full - box) / 2 : 0)}
          </View>
        )}
        {correcting ? (
          // A finger-sized target around the words.
          <Press onPress={add} hitSlop={{ top: 12, bottom: 12 }} style={styles.add}>
            <Icon name="add" size={16} color={palette.accent} />
            <Txt font={sans('subheadline', 'semibold')} color={palette.accent}>
              Add another misspelling
            </Txt>
          </Press>
        ) : null}
      </View>
      <AccentSwitch
        label={<Txt font={sans('subheadline', 'medium')}>Correct a misspelling</Txt>}
        accessibilityLabel="Correct a misspelling"
        value={correcting}
        onChange={toggle}
      />
    </>
  );
}

const styles = StyleSheet.create({
  group: { gap: 10 },
  stacked: { gap: 18 },
  misspellings: { gap: 8 },
  columns: { flexDirection: 'row', alignItems: 'flex-start', gap: 10 },
  column: { flex: 1, minWidth: 0, gap: 8 },
  arrow: { gap: 8 },
  boxes: { gap: 8 },
  add: { flexDirection: 'row', alignItems: 'center', gap: 6, alignSelf: 'flex-start' },
});
