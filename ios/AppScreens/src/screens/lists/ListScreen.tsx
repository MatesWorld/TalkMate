import { FlatList, StyleSheet, View } from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';

import { palette, readableWidth } from '../../theme';
import { Toast, UndoBanner } from '../../ui';

const none: never[] = [];
const nothing = () => null;

/**
 * A page like `Screen`, for a page with a long list in it: the page scrolls as a virtualised
 * list, so a `CardRows` anywhere inside draws only the rows near the window. Everything else
 * on the page is its children, as in `Screen`.
 */
export function ListScreen({
  gap = 16,
  readable = true,
  onWidth,
  children,
}: {
  gap?: number;
  /** False for a page that uses the whole width, as Home does. */
  readable?: boolean;
  /** Told the page's width inside the safe area, for a layout that depends on it. */
  onWidth?: (width: number) => void;
  children: React.ReactNode;
}) {
  const insets = useSafeAreaInsets();
  return (
    <View
      style={styles.canvas}
      onLayout={onWidth ? (event) => onWidth(event.nativeEvent.layout.width - insets.left - insets.right) : undefined}
    >
      <FlatList
        data={none}
        renderItem={nothing}
        ListHeaderComponent={<View style={[styles.column, readable && styles.readable, { gap }]}>{children}</View>}
        ListHeaderComponentStyle={styles.header}
        contentInsetAdjustmentBehavior="automatic"
        keyboardShouldPersistTaps="handled"
        keyboardDismissMode="interactive"
        contentContainerStyle={styles.content}
      />
      <View style={[styles.banner, { bottom: insets.bottom }]} pointerEvents="box-none">
        <UndoBanner />
        <Toast />
      </View>
    </View>
  );
}

const styles = StyleSheet.create({
  canvas: { flex: 1, backgroundColor: palette.canvas },
  content: { paddingHorizontal: 16, paddingBottom: 24 },
  header: { alignItems: 'center' },
  column: { width: '100%' },
  readable: { maxWidth: readableWidth },
  banner: { position: 'absolute', left: 0, right: 0, height: 0 },
});
