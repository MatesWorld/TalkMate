import { useMemo, useRef } from 'react';
import { StyleSheet, View } from 'react-native';
import { ScreenStack, ScreenStackItem } from 'react-native-screens';
import type { SheetCommands } from 'react-native-screens';

import { palette } from '../theme';
import { NavContext, titleOf } from './routes';
import type { Entry, Nav, Params, Route, Routes } from './routes';
import { useEntries } from './useEntries';

type Props<R extends Params> = {
  routes: Routes<R>;
  root: keyof R & string;
  /** Routes to start with over the root, as the app's `route` asks. */
  opened?: readonly string[];
};

/**
 * A surface's native stack: `UINavigationController` pages with the swipe back, and form sheets
 * at half height that drag to full. The app styles the bars' titles (`BarFonts`).
 */
export function Stack<R extends Params>({ routes, root, opened }: Props<R>) {
  const { entries, open, closeFrom } = useEntries(root, opened);
  const front = entries[entries.length - 1]!.key;
  return (
    <ScreenStack style={styles.fill}>
      {entries.map((entry) => (
        <Item
          key={entry.key}
          entry={entry}
          route={(routes as Record<string, Route<any>>)[entry.name]!}
          isFront={entry.key === front}
          open={open}
          closeFrom={closeFrom}
        />
      ))}
    </ScreenStack>
  );
}

function Item({
  entry,
  route,
  isFront,
  open,
  closeFrom,
}: {
  entry: Entry;
  route: Route<any>;
  isFront: boolean;
  open: (name: string, params?: object) => void;
  closeFrom: (key: string) => void;
}) {
  const isSheet = route.presentation === 'sheet';
  const sheetRef = useRef<SheetCommands>(null);
  const nav = useMemo<Nav>(
    () => ({
      open,
      close: () => closeFrom(entry.key),
      setTall: (tall) => sheetRef.current?.selectDetent(tall ? 'last' : 0),
      isFront,
      isSheet,
    }),
    [open, closeFrom, entry.key, isFront, isSheet],
  );
  const Component = route.component;
  return (
    <ScreenStackItem
      screenId={entry.key}
      activityState={2}
      style={StyleSheet.absoluteFill}
      stackPresentation={isSheet ? 'formSheet' : 'push'}
      sheetAllowedDetents={isSheet ? [0.5, 1] : undefined}
      sheetGrabberVisible={isSheet}
      sheetRef={isSheet ? sheetRef : undefined}
      contentStyle={{ backgroundColor: isSheet ? palette.sheet : palette.canvas }}
      // A swipe back, or a sheet dragged away: UIKit has already closed it.
      onDismissed={() => closeFrom(entry.key)}
      headerConfig={{
        title: titleOf(route, entry.params),
        hidden: route.header === false,
        largeTitle: false,
        color: palette.accent,
        titleColor: palette.text,
        headerLeftBarButtonItems: isSheet
          ? [
              {
                type: 'button',
                icon: { type: 'sfSymbol', name: 'xmark' },
                accessibilityLabel: 'Close',
                onPress: nav.close,
              },
            ]
          : undefined,
      }}
    >
      <NavContext.Provider value={nav}>
        {isSheet ? (
          <SheetContent>
            <Component {...entry.params} />
          </SheetContent>
        ) : (
          <Component {...entry.params} />
        )}
      </NavContext.Provider>
    </ScreenStackItem>
  );
}

/**
 * Keeps a sheet's scroll view where react-native-screens does not find it. In a form sheet the
 * library gives the first scroll view it finds a frame of its own, and under a title bar that
 * frame is wrong: a sheet's fields ended up below its bottom edge. It looks among the content's
 * own children, then down each view's first child. So the content sits one view down, after an
 * empty first child, and both views stay real.
 */
function SheetContent({ children }: { children: React.ReactNode }) {
  return (
    <View style={styles.fill} collapsable={false}>
      <View collapsable={false} />
      {children}
    </View>
  );
}

const styles = StyleSheet.create({ fill: { flex: 1 } });
