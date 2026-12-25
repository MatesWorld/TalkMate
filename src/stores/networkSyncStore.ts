import { create } from "zustand";
import { commands, events } from "@/bindings";
import type { NetworkSyncStatus } from "@/bindings";

interface NetworkSyncStore {
  /** Everything Settings › Devices shows, as the app last told it. Null
      until it first answers after the window starts. */
  status: NetworkSyncStatus | null;
}

export const useNetworkSyncStore = create<NetworkSyncStore>(() => ({
  status: null,
}));

let following = false;

/**
 * Keeps the store in step with network sync from now on. Called once when
 * a window starts, so Settings opens with the status already there.
 */
export function followNetworkSync() {
  if (following) return;
  following = true;
  const show = (status: NetworkSyncStatus) =>
    useNetworkSyncStore.setState({ status });
  void events.networkSyncStatus.listen((event) => show(event.payload));
  // The status so far. One that came since is newer.
  void commands.getNetworkSync().then((status) => {
    if (!useNetworkSyncStore.getState().status) show(status);
  });
}
