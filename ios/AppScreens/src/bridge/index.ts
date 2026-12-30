import { createBridge } from './client';
import { appTransport } from './transport';

export { BridgeError, canCoverUndo } from './client';
export type { Bridge } from './client';
export { ask, SurfaceContext, useBridge, useSnapshot, useSurface } from './snapshot';
export type { Snapshot } from './snapshot';

/** The one bridge to the app, shared by every surface. */
export const bridge = createBridge(appTransport);
