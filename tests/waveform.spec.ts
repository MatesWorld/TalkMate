import { test, expect } from "@playwright/test";

for (const reducedMotion of ["no-preference", "reduce"] as const) {
  test(
    `capsule waveform responds, rolls a wave while processing, and resets with ${reducedMotion} motion`,
    { tag: "@webkit" },
    async ({ page }) => {
      await page.emulateMedia({ reducedMotion });
      await page.addInitScript(() => {
        let nextId = 1;
        const callbacks = new Map<number, (event: unknown) => void>();
        const listeners = new Map<number, { event: string; handler: number }>();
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
            for (const [id, listener] of listeners) {
              if (listener.event === event)
                callbacks.get(listener.handler)?.({ id, event, payload });
            }
          },
          __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
          __TAURI_INTERNALS__: {
            metadata: { currentWindow: { label: "overlay" } },
            transformCallback: (callback: (event: unknown) => void) => {
              const id = nextId++;
              callbacks.set(id, callback);
              return id;
            },
            invoke: async (command: string, args: any) => {
              if (command === "plugin:event|listen") {
                const id = nextId++;
                listeners.set(id, args);
                return id;
              }
              if (command === "plugin:event|unlisten")
                listeners.delete(args.eventId);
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
                  dictation_indicator: "capsule",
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
      const bars = page.locator("[data-audio-waveform] > i");
      await expect(bars).toHaveCount(10);
      const tallestBar = () =>
        bars.evaluateAll((elements) =>
          Math.max(
            ...elements.map(
              (element) => element.getBoundingClientRect().height,
            ),
          ),
        );
      await expect.poll(tallestBar).toBe(3);
      const pendingFrames = () =>
        page.evaluate(() => (window as any).pendingFrameCount());
      await expect.poll(pendingFrames).toBe(0);
      await page.evaluate(() =>
        (window as any).emitNative("mic-level", Array(16).fill(0.8)),
      );
      await expect.poll(tallestBar).toBeGreaterThan(8);
      const capsule = await page.locator(".cap").boundingBox();
      expect(capsule?.width).toBe(71);
      expect(capsule?.height).toBe(28);

      // Processing rolls a crest from the first bar to the last, so the bars go
      // lopsided; listening's ripple stays symmetric about the center.
      await page.evaluate(() =>
        (window as any).emitNative("show-overlay", "processing"),
      );
      const heights = () =>
        bars.evaluateAll((elements) =>
          elements.map((element) => element.getBoundingClientRect().height),
        );
      if (reducedMotion === "reduce") {
        // Reduced motion holds the wave still at half height.
        await expect.poll(tallestBar).toBeCloseTo(3 + 0.5 * 0.45 * 17, 1);
        await expect.poll(pendingFrames).toBe(0);
      } else {
        const lopsided = async () => {
          const h = await heights();
          return Math.max(
            ...h.map((v, i) => Math.abs(v - h[h.length - 1 - i])),
          );
        };
        await expect.poll(lopsided).toBeGreaterThan(1);
        expect(await pendingFrames()).toBeGreaterThan(0);
      }
      expect(await page.locator(".cap").boundingBox()).toMatchObject({
        width: 71,
        height: 28,
      });
      const before = await heights();
      // Late microphone events must not pull the bars back to listening.
      for (let i = 0; i < 5; i++)
        await page.evaluate(() =>
          (window as any).emitNative("mic-level", Array(16).fill(0.8)),
        );
      await page.waitForTimeout(300);
      expect(await tallestBar()).toBeLessThan(13);
      if (reducedMotion === "reduce") {
        expect(await heights()).toEqual(before);
        expect(await pendingFrames()).toBe(0);
      }
      await page.evaluate(() =>
        (window as any).emitNative("hide-overlay", null),
      );
      await expect(bars).toHaveCount(0);
      await page.evaluate(() =>
        (window as any).emitNative("show-overlay", "recording"),
      );
      await expect(bars).toHaveCount(10);
      await expect.poll(tallestBar).toBe(3);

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
      await expect.poll(tallestBar).toBeGreaterThan(4);
      expect(
        await page.evaluate(() => (window as any).settingsControl.reads),
      ).toBe(readsBefore + 1);
      await page.evaluate(async () => {
        (window as any).emitNative("hide-overlay", null);
        const control = (window as any).settingsControl;
        control.hold = false;
        control.release();
      });
      await expect(bars).toHaveCount(0);
      await expect.poll(pendingFrames).toBe(0);

      await page.evaluate(() =>
        (window as any).emitNative("show-overlay", "recording"),
      );
      await expect(bars).toHaveCount(10);
      await page.evaluate(() =>
        (window as any).emitNative("mic-level", Array(16).fill(0.8)),
      );
      await expect.poll(tallestBar).toBeGreaterThan(8);
    },
  );
}
