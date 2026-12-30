// The pieces of an editor sheet (`CollectionViews.swift`): labelled, boxed fields over one
// primary action.
import { createContext, useCallback, useContext, useEffect, useRef, useState } from 'react';
import {
  AccessibilityInfo,
  Animated,
  Dimensions,
  Easing,
  Keyboard,
  Platform,
  ScrollView,
  StyleSheet,
  TextInput,
  View,
} from 'react-native';
import type { KeyboardEvent, TextInputProps } from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';

import { useNav } from '../nav';
import { corner, growth, heading, moveVoiceOverTo, palette, sans, useTextSize } from '../theme';
import type { IconName } from '../theme';
import { PrimaryButton } from './buttons';
import { Icon } from './Icon';
import { Press } from './Press';
import { keyboardCover, revealOffset } from './reveal';
import { Txt, useFaceStyle } from './Txt';
import { UndoBanner } from './UndoBanner';

/** Lets a field ask its sheet to scroll it into view (`EditorInput` does when it takes focus). */
const RevealContext = createContext<() => void>(() => {});

/** The curve the iPhone keyboard moves by. */
const keyboardCurve = Easing.bezier(0.38, 0.7, 0.125, 1);

/**
 * How much of the sheet's bottom the keyboard covers, so the button stays over it as SwiftUI's
 * `safeAreaInset` does. A sheet on an iPhone ends at the screen's bottom, so that is the
 * keyboard's own height. An iPad's sheet is a card in the middle of the screen, and only what
 * reaches past the space under it counts.
 */
function useKeyboardCover(sheetHeight: number): { covered: number; duration: number } {
  const [keyboard, setKeyboard] = useState({ covered: 0, duration: 0 });
  useEffect(() => {
    /** `covered` is how far up from the screen's bottom the keyboard will reach. */
    const move = (event: KeyboardEvent, covered: number) => setKeyboard({ covered, duration: event.duration ?? 0 });
    const subscriptions = [
      // Nothing for a keyboard that floats over the screen or is not there.
      Keyboard.addListener('keyboardWillChangeFrame', (event) =>
        move(event, keyboardCover(Dimensions.get('screen').height, event.endCoordinates)),
      ),
      Keyboard.addListener('keyboardWillHide', (event) => move(event, 0)),
    ];
    return () => subscriptions.forEach((subscription) => subscription.remove());
  }, []);
  const screen = Dimensions.get('screen').height;
  const card = Platform.OS === 'ios' && Platform.isPad && sheetHeight > 0 && sheetHeight < screen - 120;
  const covered = Math.max(0, keyboard.covered - (card ? (screen - sheetHeight) / 2 : 0));
  return { covered, duration: keyboard.duration };
}

/**
 * The body of an editor sheet: labelled fields, then one primary action, with what stopped the
 * last save over the button. The fields fill the sheet at every height, and the button lies over
 * them and is moved, not laid out, with the keyboard. So the room left for the fields is known
 * while the keyboard comes up, and the field with the caret is scrolled clear of the button.
 * Its route is a `sheet()`, which gives it the title and the close button.
 */
export function EditorSheet({
  action,
  canSave,
  error,
  onSave,
  children,
}: {
  /** The button's words, such as "Add word". */
  action: string;
  canSave: boolean;
  /** What stopped the last save, shown over the button. */
  error?: string | null;
  /** Saves, and says whether the sheet can close. */
  onSave: () => boolean | Promise<boolean>;
  children: React.ReactNode;
}) {
  const nav = useNav();
  const insets = useSafeAreaInsets();
  const [failedSaves, setFailedSaves] = useState(0);
  const [saving, setSaving] = useState(false);
  const [sheetHeight, setSheetHeight] = useState(0);
  const [barHeight, setBarHeight] = useState(0);
  const [fieldsHeight, setFieldsHeight] = useState(0);
  const keyboard = useKeyboardCover(sheetHeight);
  // The keyboard takes the place of the space under the button.
  const lift = Math.max(0, keyboard.covered - insets.bottom);
  const [lifted] = useState(() => new Animated.Value(0));
  const scroll = useRef<React.ComponentRef<typeof ScrollView>>(null);
  const fields = useRef<React.ComponentRef<typeof View>>(null);
  /** Where the fields are scrolled to, or on their way to. */
  const offset = useRef(0);
  const target = useRef<number | null>(null);
  const room = useRef({ room: 0, content: 0 });

  // Scrolls the field with the caret into view: the keyboard and the button take the room
  // under the fields, and nothing else moves a field out from behind them.
  const reveal = useCallback(() => {
    // A frame later, once what changed has been laid out.
    requestAnimationFrame(() => {
      // The web render's text input has no such question.
      const state = TextInput.State;
      const input = state.currentlyFocusedInput ? state.currentlyFocusedInput() : null;
      if (!input || !fields.current) return;
      input.measureLayout(
        fields.current,
        (_x, y, _width, height) => {
          const next = revealOffset({ y, height }, { offset: target.current ?? offset.current, ...room.current });
          if (next === null) return;
          target.current = next;
          scroll.current?.scrollTo({ y: next, animated: true });
        },
        () => {},
      );
    });
  }, []);
  const arrived = () => (target.current = null);

  useEffect(() => {
    room.current = { room: sheetHeight - barHeight - lift, content: fieldsHeight };
    reveal();
  }, [sheetHeight, barHeight, lift, fieldsHeight, reveal]);

  useEffect(() => {
    const animation = Animated.timing(lifted, {
      toValue: -lift,
      duration: keyboard.duration,
      easing: keyboardCurve,
      useNativeDriver: Platform.OS !== 'web',
    });
    animation.start();
    return () => animation.stop();
  }, [lift, keyboard.duration, lifted]);

  // Each failed save is said, also when it fails as the last one did.
  useEffect(() => {
    if (error && failedSaves > 0) AccessibilityInfo.announceForAccessibility(error);
  }, [error, failedSaves]);

  const save = async () => {
    setSaving(true);
    let saved = false;
    try {
      saved = await onSave();
    } finally {
      setSaving(false);
    }
    if (saved) nav.close();
    else setFailedSaves((count) => count + 1);
  };

  return (
    <View style={styles.sheet} onLayout={(event) => setSheetHeight(event.nativeEvent.layout.height)}>
      <ScrollView
        ref={scroll}
        style={styles.fill}
        contentContainerStyle={{ paddingBottom: barHeight + lift }}
        scrollIndicatorInsets={{ bottom: barHeight + lift }}
        keyboardShouldPersistTaps="handled"
        keyboardDismissMode="interactive"
        scrollEventThrottle={16}
        onScroll={(event) => (offset.current = event.nativeEvent.contentOffset.y)}
        onScrollBeginDrag={arrived}
        onMomentumScrollEnd={arrived}
      >
        <View ref={fields} style={styles.fields} onLayout={(event) => setFieldsHeight(event.nativeEvent.layout.height)}>
          <RevealContext.Provider value={reveal}>{children}</RevealContext.Provider>
        </View>
      </ScrollView>
      <Animated.View style={[styles.over, { transform: [{ translateY: lifted }] }]} pointerEvents="box-none">
        {/* Above the button, not over it. */}
        <View pointerEvents="box-none">
          <UndoBanner />
        </View>
        <View
          style={[styles.bar, { paddingBottom: 20 + insets.bottom }]}
          onLayout={(event) => setBarHeight(event.nativeEvent.layout.height)}
        >
          {error ? (
            <Txt font={sans('footnote')} color={palette.error}>
              {error}
            </Txt>
          ) : null}
          <PrimaryButton title={action} wide disabled={!canSave || saving} onPress={save} />
        </View>
        {/* Behind the keyboard, whose rounded corners would show the fields. */}
        <View style={[styles.under, { height: lift }]} />
      </Animated.View>
    </View>
  );
}

/** A labelled field in an editor sheet, with a hint below it when the field needs one. */
export function EditorField({ label, hint, children }: { label: string; hint?: string; children: React.ReactNode }) {
  return (
    <View style={styles.field}>
      <EditorLabel text={label} />
      <EditorBox>{children}</EditorBox>
      {hint ? (
        <Txt font={sans('footnote')} color={palette.muted}>
          {hint}
        </Txt>
      ) : null}
    </View>
  );
}

/** The label over a field in an editor sheet. The field says it to VoiceOver itself. */
export function EditorLabel({ text }: { text: string }) {
  return (
    <Txt
      font={heading('fieldLabel')}
      color={palette.secondary}
      accessibilityElementsHidden
      importantForAccessibility="no"
    >
      {text}
    </Txt>
  );
}

/** The height of a one-line box, around a line that has grown with the text (`EditorBox.height`). */
export function useEditorBoxHeight(): number {
  const { category } = useTextSize();
  return Math.max(44, 20 * growth('subheadline', category) + 22);
}

/** The box around a field in an editor sheet. A box of one line is always the same height. */
export function EditorBox({ children }: { children: React.ReactNode }) {
  return <View style={[styles.box, { minHeight: useEditorBoxHeight() }]}>{children}</View>;
}

/**
 * The text field inside an `EditorBox`: a real `UITextField` in the design's type, with the
 * caret and selection in the accent. `label` is what VoiceOver calls it.
 */
export function EditorInput({
  label,
  style,
  ref,
  ...rest
}: TextInputProps & { label: string; ref?: React.Ref<React.ComponentRef<typeof TextInput>> }) {
  const face = useFaceStyle(sans('subheadline'));
  const reveal = useContext(RevealContext);
  return (
    <TextInput
      ref={ref}
      accessibilityLabel={label}
      placeholderTextColor={palette.muted}
      selectionColor={palette.accent}
      cursorColor={palette.accent}
      maxFontSizeMultiplier={face.maxFontSizeMultiplier}
      {...{ dynamicTypeRamp: face.dynamicTypeRamp }}
      {...rest}
      onFocus={(event) => {
        reveal();
        rest.onFocus?.(event);
      }}
      style={[face.style, styles.input, style]}
    />
  );
}

/** A quiet icon button at the end of a field's box, such as ✕. */
export function EditorBoxButton({
  icon,
  size,
  label,
  onPress,
}: {
  icon: IconName;
  size: number;
  /** What VoiceOver calls it. */
  label: string;
  onPress: () => void;
}) {
  return (
    // A finger-sized target that leaves the box's size alone.
    <Press feel="icon" onPress={onPress} accessibilityLabel={label} style={styles.boxButton}>
      <Icon name={icon} size={size} color={palette.muted} />
    </Press>
  );
}

/** Moves VoiceOver to a view when it appears, as `accessibilityFocused` set in `onAppear`: `<View ref={useFocusOnAppear()}>`. */
export function useFocusOnAppear() {
  const ref = useRef<React.ComponentRef<typeof View>>(null);
  useEffect(() => {
    moveVoiceOverTo(ref.current);
  }, []);
  return ref;
}

const styles = StyleSheet.create({
  fill: { flex: 1 },
  sheet: { flex: 1, backgroundColor: palette.sheet },
  fields: { padding: 20, gap: 18 },
  over: { position: 'absolute', left: 0, right: 0, bottom: 0 },
  under: { position: 'absolute', top: '100%', left: 0, right: 0, backgroundColor: palette.sheet },
  bar: { padding: 20, gap: 12, backgroundColor: palette.sheet },
  field: { gap: 8 },
  box: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 6,
    paddingHorizontal: 12,
    paddingVertical: 11,
    backgroundColor: palette.field,
    borderWidth: 1,
    borderColor: palette.borderStrong,
    borderRadius: corner.control,
    borderCurve: 'continuous',
  },
  input: { flex: 1, minWidth: 0, color: palette.text, paddingVertical: 0 },
  boxButton: {
    width: 44,
    height: 44,
    alignItems: 'center',
    justifyContent: 'center',
    marginVertical: -13,
    marginLeft: -7,
    marginRight: -13,
  },
});
