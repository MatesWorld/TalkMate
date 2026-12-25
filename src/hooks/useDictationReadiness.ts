import { useEffect, useRef, useState } from "react";
import { listen } from "@tauri-apps/api/event";
import { commands, type DictationReadiness } from "@/bindings";

/** Subscribe before reading so a load finishing during mount cannot be missed. */
export function useDictationReadiness() {
  const [status, setStatus] = useState<DictationReadiness>("preparing");
  const refreshRef = useRef<() => Promise<void>>(async () => {});

  useEffect(() => {
    let disposed = false;
    let revision = 0;
    const refresh = async () => {
      const request = ++revision;
      try {
        const next = await commands.getDictationReadiness();
        if (!disposed && request === revision) setStatus(next);
      } catch {
        if (!disposed && request === revision) setStatus("failed");
      }
    };
    refreshRef.current = refresh;
    const subscription = listen("model-readiness-changed", refresh);
    void subscription.then(refresh, () => {
      if (!disposed) setStatus("failed");
    });
    const onVisible = () => {
      if (document.visibilityState === "visible") void refresh();
    };
    document.addEventListener("visibilitychange", onVisible);
    return () => {
      disposed = true;
      document.removeEventListener("visibilitychange", onVisible);
      void subscription.then(
        (unlisten) => unlisten(),
        () => {},
      );
    };
  }, []);

  const retry = async () => {
    setStatus("preparing");
    try {
      await commands.retryDictationModels();
      await refreshRef.current();
    } catch {
      setStatus("failed");
    }
  };

  return { status, retry };
}
