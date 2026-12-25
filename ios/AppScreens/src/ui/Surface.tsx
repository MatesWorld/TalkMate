import { Component, useEffect, useMemo, useState } from 'react';
import { StyleSheet, View } from 'react-native';
import { SafeAreaProvider } from 'react-native-safe-area-context';

import type { Method } from '../../contract/bridge';
import { bridge, SurfaceContext } from '../bridge';
import type { Bridge } from '../bridge';
import { Stack } from '../nav';
import type { Params, Routes } from '../nav';
import { palette } from '../theme';
import { FailureView } from './Screen';

/** When this JavaScript started, for the time a surface took to draw. */
const started = Date.now();

/** What the app gives each surface (`ScreenHost.firstProps` in Swift). */
type SurfaceProps = {
  /**
   * One JSON text: the answers to the requests the surface begins with, by method, such as
   * `{"settings.get": {…}}`. With them the first frame needs no round trip.
   */
  first?: string;
  /** The page to open over the first, if any: `dictation`, or `computer/models` for two. */
  route?: string;
};

function firstValues(first: string | undefined): Partial<Record<Method, unknown>> {
  if (!first) return {};
  try {
    return JSON.parse(first) as Partial<Record<Method, unknown>>;
  } catch {
    return {};
  }
}

/**
 * Makes the component the app shows for one tab: `settings: surface('settings', routes, 'overview')`
 * in `index.js`. Everything a surface owes the app is handled here: it reads its first values,
 * holds the native stack and opens the page the app asked for, says `app.ready` once it has
 * drawn, and keeps a failure inside this surface, with Try again.
 */
export function surface<R extends Params>(
  name: string,
  routes: Routes<R>,
  root: keyof R & string,
  over: Bridge = bridge,
) {
  return function Surface({ first, route }: SurfaceProps) {
    const value = useMemo(() => ({ bridge: over, name, initial: firstValues(first) }), [first]);
    const opened = useMemo(() => (route ?? '').split('/').filter((part) => part in routes), [route]);
    return (
      <SafeAreaProvider>
        <SurfaceContext.Provider value={value}>
          <View style={styles.canvas}>
            <SurfaceBoundary name={name} bridge={over}>
              <Ready name={name} bridge={over} />
              <Stack routes={routes} root={root} opened={opened} />
            </SurfaceBoundary>
          </View>
        </SurfaceContext.Provider>
      </SafeAreaProvider>
    );
  };
}

/** Tells the app the surface has drawn. Without it, the app shows its own failure message. */
function Ready({ name, bridge: over }: { name: string; bridge: Bridge }) {
  useEffect(() => {
    void over.call('app.ready', { surface: name, ms: Date.now() - started }).catch(() => {});
  }, [name, over]);
  return null;
}

type BoundaryProps = { name: string; bridge: Bridge; children: React.ReactNode };

/**
 * A screen that throws takes down only its own surface: a plain message with Try again, which
 * starts the surface afresh. The other tabs, dictation and the keyboard carry on. The error
 * goes to the device log through `app.jsError`.
 */
class SurfaceBoundary extends Component<BoundaryProps, { failed: boolean; attempt: number }> {
  state = { failed: false, attempt: 0 };

  static getDerivedStateFromError() {
    return { failed: true };
  }

  componentDidCatch(error: unknown) {
    const message = error instanceof Error ? `${error.name}: ${error.message}` : String(error);
    // Not fatal: the app and this surface's Try again both still work.
    void this.props.bridge
      .call('app.jsError', { surface: this.props.name, message: message.slice(0, 500), fatal: false })
      .catch(() => {});
  }

  render() {
    if (this.state.failed) {
      return <FailureView onRetry={() => this.setState(({ attempt }) => ({ failed: false, attempt: attempt + 1 }))} />;
    }
    return <Attempt key={this.state.attempt}>{this.props.children}</Attempt>;
  }
}

/** Remounted by its key, so Try again starts everything under it afresh. */
function Attempt({ children }: { children: React.ReactNode }) {
  // The state exists only so the key change is what remounts the subtree.
  useState(null);
  return <>{children}</>;
}

const styles = StyleSheet.create({ canvas: { flex: 1, backgroundColor: palette.canvas } });
