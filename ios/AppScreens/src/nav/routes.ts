// A surface's pages and sheets. Each surface has its own native stack, so pushes, the swipe
// back and sheets with detents are UIKit's.
import { createContext, useContext } from 'react';
import type { ComponentType } from 'react';

/** Each route's name and what it is opened with: `{ list: undefined; editor: { id: string } }`. */
export type Params = Record<string, object | undefined>;

type Options<P> = {
  /** The navigation bar's title. A function reads it from what the route was opened with. */
  title?: string | ((params: P) => string);
  /** False hides the navigation bar, for a page that draws its own title (`PageTitle`). */
  header?: boolean;
};

export type Route<P> = Options<P> & { component: ComponentType<any>; presentation: 'push' | 'sheet' };

export type Routes<R extends Params> = { [K in keyof R]: Route<R[K]> };

/** A page, pushed onto the stack. Its component's props are what it was opened with. */
export function page<P extends object | undefined = undefined>(
  component: ComponentType<any>,
  options: Options<P> = {},
): Route<P> {
  return { ...options, component, presentation: 'push' };
}

/** A sheet at half height that drags to full, with a title and a close button. */
export function sheet<P extends object | undefined = undefined>(
  component: ComponentType<any>,
  options: Options<P> = {},
): Route<P> {
  return { ...options, component, presentation: 'sheet' };
}

export type Nav<R extends Params = Params> = {
  /** Opens a route: a page is pushed, a sheet is presented. */
  open<K extends keyof R & string>(name: K, ...params: R[K] extends undefined ? [] : [R[K]]): void;
  /** Goes back from this page, or closes this sheet. */
  close(): void;
  /** Makes this sheet full height, or half height again. */
  setTall(tall: boolean): void;
  /** Whether this route is the one in front. Only the front route shows the Undo banner. */
  isFront: boolean;
  /** Whether this route is a sheet. */
  isSheet: boolean;
};

export const NavContext = createContext<Nav | null>(null);

/** The stack a page or sheet is in: `const nav = useNav<Routes>()`. */
export function useNav<R extends Params = Params>(): Nav<R> {
  const nav = useContext(NavContext);
  if (!nav) throw new Error('useNav needs a Stack above it');
  return nav as unknown as Nav<R>;
}

export type Entry = { key: string; name: string; params: object | undefined };

export function titleOf(route: Route<any>, params: object | undefined): string | undefined {
  return typeof route.title === 'function' ? route.title(params) : route.title;
}
