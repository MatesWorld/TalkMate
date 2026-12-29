import { useCallback, useEffect, useRef, useState } from "react";
import { listen } from "@tauri-apps/api/event";
import { commands, type WindowPresentation } from "@/bindings";
import { unwrapCommand } from "@/lib/commandResult";

/** Subscribe before reading the snapshot so opening a window cannot lose a request. */
export function useWindowPresentation(
  onRequest?: (request: WindowPresentation) => void,
) {
  const [presentation, setPresentation] = useState<WindowPresentation | null>(
    null,
  );
  const latest = useRef<WindowPresentation | null>(null);
  const callback = useRef(onRequest);
  callback.current = onRequest;

  useEffect(() => {
    let cancelled = false;
    let unlisten: (() => void) | undefined;
    const accept = (request: WindowPresentation) => {
      if (cancelled || (latest.current && request.id <= latest.current.id))
        return;
      latest.current = request;
      callback.current?.(request);
      setPresentation(request);
    };
    void (async () => {
      unlisten = await listen<WindowPresentation>(
        "window-presentation",
        ({ payload }) => accept(payload),
      );
      if (cancelled) {
        unlisten();
        return;
      }
      accept(await commands.getWindowPresentation());
    })().catch(console.warn);
    return () => {
      cancelled = true;
      unlisten?.();
    };
  }, []);

  const isCurrent = useCallback((id: number) => latest.current?.id === id, []);
  // Both windows start hidden. Retry a failed reveal only while this
  // presentation still owns the window.
  const id = presentation?.id;
  const contentReady = useCallback(async () => {
    if (id === undefined || !isCurrent(id)) return;
    const reveal = () => commands.windowContentReady(id).then(unwrapCommand);
    try {
      await reveal();
    } catch (error) {
      console.warn("Failed to show window:", error);
      if (isCurrent(id)) await reveal().catch(console.warn);
    }
  }, [id, isCurrent]);
  return { presentation, isCurrent, contentReady };
}
