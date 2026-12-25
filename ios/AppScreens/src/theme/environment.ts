// What a screen reads from the device: the user's text size, the window's width, Reduce Motion.
import { useEffect, useState } from 'react';
import { AccessibilityInfo, I18nManager, Platform, useWindowDimensions } from 'react-native';

import { categoryFor, firstAccessibilityCategory, growth } from './type';
import { defaultCategory, textCategories } from './values';
import type { TextCategory } from './values';

/** The web render has no text size setting, so its harness sets one here (`index.web.js`). */
let webCategory = defaultCategory;
/** The web render stands in for an iPad from this width. */
const webPadWidth = 700;

export function setWebTextCategory(category: TextCategory) {
  webCategory = textCategories.indexOf(category);
}

export type TextSize = {
  /** The text size's place among the twelve, 3 being the default. */
  category: number;
  /** True from the first accessibility size, where rows stack and buttons lose their words. */
  accessibility: boolean;
  /**
   * A length that grows with the text, as SwiftUI's `@ScaledMetric`. `cap` stops it at a text
   * size, as `.dynamicTypeSize(...cap)`.
   */
  scaled(length: number, cap?: TextCategory): number;
};

/** The user's text size. A screen redraws when it changes. */
export function useTextSize(): TextSize {
  const { fontScale } = useWindowDimensions();
  const category = Platform.OS === 'web' ? webCategory : categoryFor(fontScale);
  return {
    category,
    accessibility: category >= firstAccessibilityCategory,
    scaled: (length, cap) => length * growth('body', cap ? Math.min(category, textCategories.indexOf(cap)) : category),
  };
}

/** True where a SwiftUI screen would have a compact width: an iPhone, or a narrow iPad window. */
export function useCompactWidth(): boolean {
  return useWindowDimensions().width < 600;
}

/** `UIDevice.current.userInterfaceIdiom == .pad`. */
export function useIsPad(): boolean {
  const { width } = useWindowDimensions();
  return Platform.OS === 'web' ? width >= webPadWidth : Platform.OS === 'ios' && Platform.isPad;
}

/** Whether the user asked for less motion. Animations that move things check it first. */
export function useReduceMotion(): boolean {
  const [reduce, setReduce] = useState(false);
  useEffect(() => {
    let alive = true;
    void AccessibilityInfo.isReduceMotionEnabled().then((on) => {
      if (alive) setReduce(on);
    });
    const subscription = AccessibilityInfo.addEventListener('reduceMotionChanged', setReduce);
    return () => {
      alive = false;
      subscription.remove();
    };
  }, []);
  return reduce;
}

/** True in a right-to-left language. */
export const isRTL = () => I18nManager.isRTL;

/** Moves VoiceOver to a view, as SwiftUI's `accessibilityFocused`. The web render has none. */
export function moveVoiceOverTo(view: Parameters<typeof AccessibilityInfo.sendAccessibilityEvent>[0] | null) {
  if (view && Platform.OS !== 'web') AccessibilityInfo.sendAccessibilityEvent(view, 'focus');
}
