import { ScrollView, StyleSheet, View } from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';

import type { Snapshot } from '../bridge';
import { palette, readableWidth, sans } from '../theme';
import { SecondaryButton } from './buttons';
import { Toast } from './Toast';
import { Txt } from './Txt';
import { UndoBanner } from './UndoBanner';

type Props = {
  /** The space between the page's parts: 16 on a collection page, 24 on a settings page. */
  gap?: number;
  children: React.ReactNode;
};

/**
 * A page: the canvas, a native scroll view that keeps clear of the bars, the content in a
 * readable column (centred on an iPad), and the Undo banner and toasts over the bottom.
 */
export function Screen({ gap = 16, children }: Props) {
  const insets = useSafeAreaInsets();
  return (
    <View style={styles.canvas}>
      <ScrollView
        contentInsetAdjustmentBehavior="automatic"
        keyboardShouldPersistTaps="handled"
        keyboardDismissMode="interactive"
        contentContainerStyle={styles.content}
      >
        <View style={[styles.column, { gap }]}>{children}</View>
      </ScrollView>
      <View style={[styles.banner, { bottom: insets.bottom }]} pointerEvents="box-none">
        <UndoBanner />
        <Toast />
      </View>
    </View>
  );
}

/**
 * The body of a sheet that is not an editor: the sheet's shade, scrolling, with the Undo
 * banner over the bottom. Its route is a `sheet()`, which gives it the title and the close button.
 */
export function Sheet({ gap = 16, children }: Props) {
  const insets = useSafeAreaInsets();
  return (
    <View style={styles.sheet}>
      <ScrollView
        keyboardShouldPersistTaps="handled"
        contentContainerStyle={[styles.sheetContent, { gap, paddingBottom: 24 + insets.bottom }]}
      >
        {children}
      </ScrollView>
      <View style={[styles.banner, { bottom: insets.bottom }]} pointerEvents="box-none">
        <UndoBanner />
      </View>
    </View>
  );
}

/**
 * What a page shows until its first values arrive: the bare canvas, or, when the app did not
 * answer, a plain message with Try again. `if (!settings.data) return <LoadState of={[settings]} />`.
 */
export function LoadState({ of }: { of: Snapshot<unknown>[] }) {
  const failed = of.filter((snapshot) => snapshot.failed);
  if (failed.length === 0) return <View style={styles.canvas} />;
  return <FailureView onRetry={() => failed.forEach((snapshot) => snapshot.retry())} />;
}

/** The plain message for a page that did not load, as `ScreenFailureView` in Swift. */
export function FailureView({ onRetry }: { onRetry: () => void }) {
  return (
    <View style={[styles.canvas, styles.failure]}>
      <Txt font={sans('subheadline')} color={palette.muted} align="center">
        This page didn’t load
      </Txt>
      <SecondaryButton title="Try again" onPress={onRetry} />
    </View>
  );
}

const styles = StyleSheet.create({
  canvas: { flex: 1, backgroundColor: palette.canvas },
  content: { paddingHorizontal: 16, paddingBottom: 24, alignItems: 'center' },
  column: { width: '100%', maxWidth: readableWidth },
  banner: { position: 'absolute', left: 0, right: 0, height: 0 },
  sheet: { flex: 1, backgroundColor: palette.sheet },
  sheetContent: { padding: 16 },
  failure: { alignItems: 'center', justifyContent: 'center', gap: 16, padding: 24 },
});
