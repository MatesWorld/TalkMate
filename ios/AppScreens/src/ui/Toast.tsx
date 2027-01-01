import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState } from 'react';
import { AccessibilityInfo, Animated, Easing, StyleSheet, View } from 'react-native';

import { useSnapshot } from '../bridge';
import { useNav } from '../nav';
import { card, corner, palette, popupShadow, sans, useReduceMotion } from '../theme';
import { Icon } from './Icon';
import { Txt } from './Txt';

/** How long a toast shows, as on the desktop. */
const showsFor = 2000;
/** One no page could show by then, such as behind a Swift sheet, is dropped. */
const staleAfter = 3000;

/** `id` tells two toasts with the same words apart. */
type Message = { id: number; text: string; at: number };

/** Apart from the message, so what shows a toast is not drawn again with each one. */
const ShowContext = createContext<(text: string) => void>(() => {});
const MessageContext = createContext<{ message: Message | null; clear: (id: number) => void }>({
  message: null,
  clear: () => {},
});

/** Holds a surface's toast, so a sheet can show one on the page it closes over. */
export function ToastProvider({ children }: { children: React.ReactNode }) {
  const [message, setMessage] = useState<Message | null>(null);
  const ids = useRef(0);
  const show = useCallback((text: string) => {
    setMessage({ id: ++ids.current, text, at: Date.now() });
    // Queued: VoiceOver finishes what it says about the button, or the sheet that closes.
    // The web render has no such call.
    AccessibilityInfo.announceForAccessibilityWithOptions?.(text, { queue: true });
  }, []);
  const clear = useCallback((id: number) => setMessage((now) => (now?.id === id ? null : now)), []);
  const value = useMemo(() => ({ message, clear }), [message, clear]);
  return (
    <ShowContext.Provider value={show}>
      <MessageContext.Provider value={value}>{children}</MessageContext.Provider>
    </ShowContext.Provider>
  );
}

/** `useToast()('Copied')` says that what the user asked for is done. */
export const useToast = () => useContext(ShowContext);

/**
 * Where a page shows its surface's toast: over the bottom, where the Undo banner shows, or over
 * that banner. `Screen` and `ListScreen` already hold one.
 */
export function Toast() {
  const { message, clear } = useContext(MessageContext);
  const { isFront } = useNav();
  const deletes = useSnapshot('deletes.get', { changed: 'deletes.changed' });
  const shown = isFront && message && Date.now() - message.at < staleAfter ? message : null;
  const id = shown?.id;
  // The time starts once a page shows it: a sheet may still be closing.
  useEffect(() => {
    if (id === undefined) return;
    const timer = setTimeout(() => clear(id), showsFor);
    return () => clearTimeout(timer);
  }, [id, clear]);
  return <ToastView text={shown?.text ?? null} raised={!!deletes.data?.offer && !deletes.data.covered} />;
}

/** The toast itself: a tick and a word or two. It takes no taps. */
export function ToastView({ text, raised = false }: { text: string | null; raised?: boolean }) {
  const reduceMotion = useReduceMotion();
  // The toast stays drawn while it leaves.
  const [leaving, setLeaving] = useState(text);
  const shown = text ?? leaving;
  const place = useRef(new Animated.Value(text ? 1 : 0)).current;
  const showing = text !== null;

  useEffect(() => {
    if (text) setLeaving(text);
  }, [text]);

  useEffect(() => {
    const animation = Animated.timing(place, {
      toValue: showing ? 1 : 0,
      duration: 250,
      easing: Easing.out(Easing.cubic),
      useNativeDriver: true,
    });
    animation.start(({ finished }) => {
      if (finished && !showing) setLeaving(null);
    });
    return () => animation.stop();
  }, [showing, place]);

  if (!shown) return null;
  return (
    // VoiceOver hears the announcement instead.
    <View
      style={[styles.layer, raised && styles.raised]}
      pointerEvents="none"
      accessibilityElementsHidden
      importantForAccessibility="no-hide-descendants"
    >
      <Animated.View
        style={[
          styles.toast,
          card(corner.banner),
          popupShadow,
          {
            opacity: place,
            transform: [
              { translateY: reduceMotion ? 0 : place.interpolate({ inputRange: [0, 1], outputRange: [64, 0] }) },
            ],
          },
        ]}
      >
        <Icon name="checkmark" size={17} color={palette.success} />
        <Txt font={sans('subheadline', 'medium')} lines={1} style={styles.text}>
          {shown}
        </Txt>
      </Animated.View>
    </View>
  );
}

const styles = StyleSheet.create({
  layer: {
    position: 'absolute',
    left: 0,
    right: 0,
    bottom: 0,
    alignItems: 'center',
    paddingHorizontal: 16,
    paddingBottom: 8,
  },
  // Over the Undo banner.
  raised: { bottom: 56 },
  toast: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 10,
    minHeight: 48,
    maxWidth: 480,
    paddingLeft: 16,
    paddingRight: 20,
    paddingVertical: 8,
  },
  text: { flexShrink: 1 },
});
