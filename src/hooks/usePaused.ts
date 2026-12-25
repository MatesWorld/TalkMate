import { useCallback, useEffect, useState } from "react";
import { listen } from "@tauri-apps/api/event";
import { commands } from "@/bindings";

/** Sent by the backend (`pause.rs`) with the new state. */
const PAUSED_CHANGED_EVENT = "talkmate-paused-changed";

/** Whether TalkMate is paused (from the tray), and how to resume it. */
export function usePaused() {
  const [paused, setPaused] = useState(false);

  useEffect(() => {
    let disposed = false;
    let changed = false;
    // Subscribe before reading, so a change during mount is not missed. A
    // change is newer than the read, so a slow read does not undo it.
    const subscription = listen<boolean>(PAUSED_CHANGED_EVENT, (event) => {
      changed = true;
      if (!disposed) setPaused(event.payload);
    });
    void subscription
      .then(() => commands.getPaused())
      .then((next) => {
        if (!disposed && !changed) setPaused(next);
      })
      .catch((error) => console.warn("Failed to read the pause:", error));
    return () => {
      disposed = true;
      void subscription.then(
        (unlisten) => unlisten(),
        () => {},
      );
    };
  }, []);

  const resume = useCallback(async () => {
    const result = await commands.setPaused(false);
    if (result.status === "error") {
      console.warn("Failed to resume TalkMate:", result.error);
    }
  }, []);

  return { paused, resume };
}
