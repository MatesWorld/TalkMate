import { useEffect, useRef, useState } from 'react';
import { Animated, Easing, StyleSheet, View } from 'react-native';

import type { Deletes } from '../../contract/bridge';
import { useBridge, useSnapshot } from '../bridge';
import { useNav } from '../nav';
import { card, corner, moveVoiceOverTo, palette, popupShadow, sans, useReduceMotion } from '../theme';
import { CompactButtonFace } from './buttons';
import { Press } from './Press';
import { Txt } from './Txt';

type Offer = NonNullable<Deletes['offer']>;

/**
 * Offers Undo for the latest delete: what was deleted, then Undo. It floats over the bottom of
 * a screen or a sheet, and goes when the app ends the offer. `Screen` and `EditorSheet` already
 * hold one; a sheet built by hand needs its own, since it covers the banner under it.
 */
export function UndoBanner() {
  const bridge = useBridge();
  const { isFront } = useNav();
  const deletes = useSnapshot('deletes.get', { changed: 'deletes.changed' });
  // Only the route in front shows the banner and takes VoiceOver: on an iPad the pages under a
  // sheet stay in view. A Swift sheet in front has its own banner.
  const offer = isFront && !deletes.data?.covered ? (deletes.data?.offer ?? null) : null;
  // An offer that ended as it was tapped has nothing left to undo, and the banner goes with it.
  const undo = (key: Offer['key']) => void bridge.call('deletes.undo', { key }).catch(() => {});
  return <UndoBannerView offer={offer} onUndo={undo} />;
}

/** The banner itself, for what has the offer already. */
export function UndoBannerView({ offer, onUndo }: { offer: Offer | null; onUndo: (key: Offer['key']) => void }) {
  const reduceMotion = useReduceMotion();
  // The banner stays drawn while it leaves.
  const [leaving, setLeaving] = useState(offer);
  const shown = offer ?? leaving;
  const place = useRef(new Animated.Value(offer ? 1 : 0)).current;
  const banner = useRef<React.ComponentRef<typeof View>>(null);
  const key = offer ? `${offer.key.kind}/${offer.key.id}` : null;

  useEffect(() => {
    if (offer) setLeaving(offer);
    const animation = Animated.timing(place, {
      toValue: offer ? 1 : 0,
      duration: 250,
      easing: Easing.out(Easing.cubic),
      useNativeDriver: true,
    });
    animation.start(({ finished }) => {
      if (finished && !offer) setLeaving(null);
    });
    return () => animation.stop();
    // A new delete replaces the offer: the banner is for the latest one.
    // `offer` is followed through `key`.
  }, [key, place]);

  // VoiceOver goes to the banner when it appears, and is free to leave it.
  useEffect(() => {
    if (key) moveVoiceOverTo(banner.current);
  }, [key]);

  if (!shown) return null;
  return (
    <View style={styles.layer} pointerEvents="box-none">
      <Animated.View
        ref={banner}
        // One button for VoiceOver, so going to it reads the banner once: what was deleted, then Undo.
        accessible
        accessibilityRole="button"
        accessibilityLabel={`${shown.text}, Undo`}
        onAccessibilityTap={() => onUndo(shown.key)}
        style={[
          styles.banner,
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
        <Txt font={sans('subheadline', 'medium')} lines={2} style={styles.text}>
          {shown.text}
        </Txt>
        {/* A finger-sized target around the small button. */}
        <Press
          feel="plain"
          dim={0.8}
          accessible={false}
          onPress={() => onUndo(shown.key)}
          hitSlop={{ top: 8, bottom: 8, left: 12, right: 12 }}
        >
          <CompactButtonFace title="Undo" quiet />
        </Press>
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
  banner: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 12,
    minHeight: 48,
    width: '100%',
    maxWidth: 480,
    paddingLeft: 16,
    paddingRight: 12,
    paddingVertical: 8,
  },
  text: { flex: 1 },
});
