import { useEffect, useState } from "react";
import { listen } from "@tauri-apps/api/event";
import { commands } from "@/bindings";
import type { LicensingStatus } from "@/bindings";

/**
 * Live licensing status: fetched on mount and refreshed whenever the backend
 * announces a change.
 */
export const useLicensing = (): LicensingStatus | null => {
  const [status, setStatus] = useState<LicensingStatus | null>(null);

  useEffect(() => {
    let cancelled = false;
    const refresh = () =>
      void commands
        .getLicensingStatus()
        .then((next) => {
          if (!cancelled) setStatus(next);
        })
        .catch((error) =>
          console.warn("Failed to read licensing status:", error),
        );

    const unlisten = listen("licensing-changed", refresh).then((stop) => {
      if (!cancelled) refresh();
      return stop;
    });
    return () => {
      cancelled = true;
      unlisten.then((fn) => fn());
    };
  }, []);

  return status;
};
