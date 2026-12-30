// What the collection pages (Notes, Vocabulary, Shortcuts) ask the app in the same way.
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { Alert } from 'react-native';
import type { TextInput } from 'react-native';

import { canCoverUndo, useBridge, useSnapshot } from '../../bridge';
import type { Bridge } from '../../bridge';
import { deletionMessage } from './text';

type Input = React.ComponentRef<typeof TextInput>;
type PromoKey = 'notes.promoHidden' | 'vocabulary.promoHidden' | 'shortcuts.promoHidden';

/**
 * Whether a page's promo is closed, as `@AppStorage` keeps it in Swift. `hidden` is undefined
 * until the app has said, so a closed promo never shows for a moment. It stays away when the app
 * could not say.
 */
export function usePromoHidden(key: PromoKey) {
  const bridge = useBridge();
  const saved = useSnapshot('prefs.get', { params: { keys: [key] } });
  const [chosen, setChosen] = useState<boolean | null>(null);
  const hidden = chosen ?? (saved.data ? saved.data.values[key] === true : saved.failed ? true : undefined);
  const set = useCallback(
    (value: boolean) => {
      setChosen(value);
      // A choice the app could not keep is put back.
      bridge.call('prefs.set', { key, value }).catch(() => setChosen(!value));
    },
    [bridge, key],
  );
  return { hidden, set };
}

/**
 * Says that something did not work, with OK. The deletes that wait are taken back first, as
 * for anything that covers the Undo banner, so nothing is deleted behind the alert.
 */
export async function tell(bridge: Bridge, message: string, detail?: string) {
  if (!(await canCoverUndo(bridge))) return;
  Alert.alert(message, detail, [{ text: 'OK', style: 'cancel' }]);
}

/** Deletes with Undo: the item leaves its list and the banner offers Undo for `name`. */
export function useDelete(kind: 'note' | 'word' | 'shortcut', failure: string) {
  const bridge = useBridge();
  return useCallback(
    (id: string, name: string) => {
      const text = deletionMessage(name, kind);
      bridge.call('deletes.delete', { kind, id, text }).catch(() => tell(bridge, failure));
    },
    [bridge, kind, failure],
  );
}

/**
 * Focus for an editor's fields, as SwiftUI's `@FocusState`: `bind(field)` goes on the field's
 * input, `focus(field)` moves the caret there, and `focused()` says where it is.
 */
export function useFocusFields<Field extends string>() {
  const inputs = useRef(new Map<Field, Input>());
  const bound = useRef(new Map<Field, ReturnType<typeof binding>>());
  const current = useRef<Field | null>(null);
  const [wanted, setWanted] = useState<{ field: Field } | null>(null);

  const binding = (field: Field) => ({
    ref: (input: Input | null) => {
      if (input) inputs.current.set(field, input);
      else {
        inputs.current.delete(field);
        bound.current.delete(field);
      }
    },
    onFocus: () => {
      current.current = field;
    },
    onBlur: () => {
      if (current.current === field) current.current = null;
    },
  });

  // After the draw, once a field that was just added is there to take the focus.
  useEffect(() => {
    if (wanted) inputs.current.get(wanted.field)?.focus();
  }, [wanted]);

  return useMemo(
    () => ({
      bind(field: Field) {
        let props = bound.current.get(field);
        if (!props) bound.current.set(field, (props = binding(field)));
        return props;
      },
      focus: (field: Field) => {
        const input = inputs.current.get(field);
        // A field that is there takes the caret at once, so the keyboard stays up when the same
        // change removes the field that had it. A field that is being added waits for the draw.
        if (input) input.focus();
        else setWanted({ field });
      },
      focused: () => current.current,
    }),
    [],
  );
}

export type FocusFields<Field extends string> = ReturnType<typeof useFocusFields<Field>>;
