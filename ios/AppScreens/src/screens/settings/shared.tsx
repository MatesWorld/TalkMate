// What the API keys, Devices, Computer and Usage pages do in the same way.
import { useEffect, useRef } from 'react';
import { ActionSheetIOS, AppState, Platform, StyleSheet, View } from 'react-native';
import type { ColorValue } from 'react-native';

import { useSnapshot } from '../../bridge';
import { palette } from '../../theme';
import type { TypeFace } from '../../theme';
import { Txt } from '../../ui';

/** What the app said about the device, once it has: "iPhone" or "iPad", and whether it scans codes. */
export function useDevice() {
  const hello = useSnapshot('app.hello');
  return { hello, device: hello.data?.device ?? 'iPhone', canScan: hello.data?.canScanCodes ?? false };
}

/**
 * Asks before something that cannot be taken back, as SwiftUI's `confirmationDialog` with its
 * title showing: the one red action, and Cancel. Answers whether the action was chosen.
 */
export function confirm({ title, message, action }: { title: string; message: string; action: string }) {
  return new Promise<boolean>((resolve) => {
    // The web render has no action sheet, and nothing there may be removed by a click.
    if (Platform.OS !== 'ios') return resolve(false);
    ActionSheetIOS.showActionSheetWithOptions(
      {
        title,
        message,
        options: [action, 'Cancel'],
        destructiveButtonIndex: 0,
        cancelButtonIndex: 1,
        tintColor: palette.accent,
      },
      (chosen) => resolve(chosen === 0),
    );
  });
}

/**
 * Runs `action` when the page shows and each time TalkMate comes back to the front, as
 * SwiftUI's `.task(id: scenePhase)` that checks for `.active`.
 */
export function useWhenActive(action: () => void) {
  const latest = useRef(action);
  latest.current = action;
  useEffect(() => {
    if (AppState.currentState === 'active') latest.current();
    const subscription = AppState.addEventListener('change', (state) => {
      if (state === 'active') latest.current();
    });
    return () => subscription.remove();
  }, []);
}

/** A title at the leading edge and what it stands at, at the other: SwiftUI's `LabeledContent`. */
export function LabeledRow({
  label,
  value,
  font,
  valueColor = palette.muted,
  tabular,
}: {
  label: string;
  value?: string | null;
  font?: TypeFace;
  valueColor?: ColorValue;
  tabular?: boolean;
}) {
  return (
    <View style={styles.labeled} accessible>
      <Txt font={font} tabular={tabular} style={styles.label}>
        {label}
      </Txt>
      {value ? (
        <Txt font={font} tabular={tabular} color={valueColor} align="right" style={styles.value}>
          {value}
        </Txt>
      ) : null}
    </View>
  );
}

const styles = StyleSheet.create({
  labeled: { flexDirection: 'row', alignItems: 'center', gap: 12 },
  label: { flex: 1 },
  value: { flexShrink: 1 },
});
