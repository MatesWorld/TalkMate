import { initWithEvents } from "./nativeEvents";
import { expect, type Page } from "@playwright/test";

export async function openIndicator(
  page: Page,
  indicator: "orb" | "capsule",
  reducedMotion: "reduce" | "no-preference",
) {
  await page.emulateMedia({ reducedMotion });
  await initWithEvents(page, indicator, (events, indicator) => {
    const pendingFrames = new Set<number>();
    const requestFrame = window.requestAnimationFrame.bind(window);
    const cancelFrame = window.cancelAnimationFrame.bind(window);
    window.requestAnimationFrame = (callback) => {
      const id = requestFrame((time) => {
        pendingFrames.delete(id);
        callback(time);
      });
      pendingFrames.add(id);
      return id;
    };
    window.cancelAnimationFrame = (id) => {
      pendingFrames.delete(id);
      cancelFrame(id);
    };
    let presentation = 0;
    const settingsControl = {
      reads: 0,
      hold: false,
      release: undefined as (() => void) | undefined,
    };
    Object.assign(window, {
      settingsControl,
      pendingFrameCount: () => pendingFrames.size,
      emitNative: (event: string, payload: unknown) => {
        if (event === "show-overlay")
          payload = {
            visible: true,
            presentation: ++presentation,
            state: payload,
          };
        if (event === "hide-overlay") payload = ++presentation;
        if (event === "overlay-parked") payload = [presentation, false];
        events.emit(event, payload);
      },
      __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
      __TAURI_INTERNALS__: {
        metadata: { currentWindow: { label: "overlay" } },
        transformCallback: events.transformCallback,
        invoke: async (command: string, args: any) => {
          if (command === "plugin:event|listen") return events.listen(args);
          if (command === "plugin:event|unlisten")
            events.unlisten(args.eventId);
          if (command === "get_app_settings") {
            settingsControl.reads++;
            if (settingsControl.hold)
              await new Promise<void>((resolve) => {
                settingsControl.release = resolve;
              });
            return {
              app_language: "en",
              theme: "dark",
              push_to_talk: true,
              dictation_indicator: indicator,
              ...(indicator === "orb" && { live_transcription: true }),
            };
          }
          if (command === "get_overlay_state")
            return {
              visible: true,
              presentation,
              state: "recording",
              latched: false,
            };
          return null;
        },
      },
    });
  });
  await page.goto("/src/overlay/index.html");

  return () => page.evaluate(() => (window as any).pendingFrameCount());
}

export async function hideDuringSettingsRead(
  page: Page,
  checkVisible: () => Promise<void>,
) {
  // State changes share one settings read, and a delayed read cannot reveal
  // the capsule again after the backend has hidden it.
  const readsBefore = await page.evaluate(() => {
    const control = (window as any).settingsControl;
    control.hold = true;
    return control.reads;
  });
  await page.evaluate(() => {
    (window as any).emitNative("show-overlay", "transcribing");
    (window as any).emitNative("show-overlay", "processing");
  });
  await checkVisible();
  expect(await page.evaluate(() => (window as any).settingsControl.reads)).toBe(
    readsBefore + 1,
  );
  await page.evaluate(async () => {
    (window as any).emitNative("hide-overlay", null);
    const control = (window as any).settingsControl;
    control.hold = false;
    control.release();
  });
}
