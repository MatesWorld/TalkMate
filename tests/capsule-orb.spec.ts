import { test, expect } from "@playwright/test";

for (const reducedMotion of ["no-preference", "reduce"] as const) {
  test(
    `capsule ring responds, runs a light while processing, and resets with ${reducedMotion} motion`,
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
            if (event === "overlay-parked") payload = [presentation, false];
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
                  dictation_indicator: "orb",
                  live_transcription: true,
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
      const orb = page.locator("[data-dictation-orb]");
      await expect(orb).toHaveCount(1);
      // Share of the canvas the ring lights: speech bends the loop and pulls
      // its strands apart, so it covers more.
      const spread = () =>
        orb.evaluate((canvas: HTMLCanvasElement) => {
          const { data } = canvas
            .getContext("2d")!
            .getImageData(0, 0, canvas.width, canvas.height);
          let lit = 0;
          for (let i = 3; i < data.length; i += 4) if (data[i] > 64) lit++;
          return lit / (data.length / 4);
        });
      // How much brighter the ring's brightest half is than the half opposite:
      // a running light makes one side outshine the other.
      const lopsided = () =>
        orb.evaluate((canvas: HTMLCanvasElement) => {
          const { width, height } = canvas;
          const { data } = canvas
            .getContext("2d")!
            .getImageData(0, 0, width, height);
          const halves = [0, 0, 0, 0]; // left, right, top, bottom
          for (let y = 0; y < height; y++)
            for (let x = 0; x < width; x++) {
              const alpha = data[(y * width + x) * 4 + 3];
              halves[x < width / 2 ? 0 : 1] += alpha;
              halves[y < height / 2 ? 2 : 3] += alpha;
            }
          const [left, right, top, bottom] = halves.map((sum) => sum + 1);
          return Math.max(
            left / right,
            right / left,
            top / bottom,
            bottom / top,
          );
        });
      const pendingFrames = () =>
        page.evaluate(() => (window as any).pendingFrameCount());
      const speak = () =>
        page.evaluate(() =>
          (window as any).emitNative("mic-level", Array(16).fill(0.8)),
        );
      const still = reducedMotion === "reduce";
      const frames = (count: number) =>
        page.evaluate(async (count) => {
          for (let i = 0; i < count; i++)
            await new Promise((resolve) => requestAnimationFrame(resolve));
        }, count);
      // The bitmap tracks CSS size × DPR, so the orb is never blurry or blank.
      const crisp = () =>
        orb.evaluate(
          (canvas: HTMLCanvasElement) =>
            canvas.width ===
            Math.round(canvas.getBoundingClientRect().width * devicePixelRatio),
        );

      const capsule = await page.locator(".cap").boundingBox();
      expect(capsule?.width).toBe(108);
      expect(capsule?.height).toBe(108);
      await expect.poll(crisp).toBe(true);
      await expect.poll(spread).toBeGreaterThan(0);
      const rest = await spread();
      // The ring keeps moving while shown; reduced motion repaints on demand.
      await expect.poll(pendingFrames).toBe(still ? 0 : 1);

      for (let i = 0; i < 6; i++) await speak();
      // Speech spreads the ring well past rest (~0.10 → ~0.17).
      const loud = rest + 0.05;
      await expect.poll(spread).toBeGreaterThan(loud);

      // A new recording starts at rest at once, even without a hide in between.
      await page.evaluate(() =>
        (window as any).emitNative("show-overlay", "recording"),
      );
      await frames(3);
      expect(await spread()).toBeLessThan(rest + 0.03);

      // Processing gathers the colours into one light that runs round the ring
      // (held still with reduced motion), and late mic events cannot bend it
      // out of its settled shape.
      await page.evaluate(() =>
        (window as any).emitNative("show-overlay", "processing"),
      );
      await frames(3);
      await expect.poll(pendingFrames).toBe(still ? 0 : 1);
      for (let i = 0; i < 6; i++) await speak();
      if (still) expect(await pendingFrames()).toBe(0);
      await frames(10);
      expect(await spread()).toBeLessThan(rest + 0.03);
      // Balanced at rest (~1.05), ~2.5–4.5 while processing.
      expect(await lopsided()).toBeGreaterThan(2);

      await page.evaluate(() =>
        (window as any).emitNative("hide-overlay", null),
      );
      await expect(orb).toHaveCount(0);
      await expect.poll(pendingFrames).toBe(0);
      await page.evaluate(() =>
        (window as any).emitNative("show-overlay", "recording"),
      );
      await expect(orb).toHaveCount(1);
      await expect.poll(spread).toBeLessThan(rest + 0.03);
      expect(await lopsided()).toBeLessThan(1.3);

      // Latching hands-free tucks cancel and accept beside the same ring. ✓ is
      // the strong one, as in the Classic Capsule.
      await page.evaluate(() =>
        (window as any).emitNative("overlay-latched", true),
      );
      const accept = page.getByRole("button", { name: "accept" });
      await expect(accept).toBeVisible();
      expect((await accept.boundingBox())?.width).toBe(28);
      await expect(accept).toHaveCSS("background-color", "rgb(253, 252, 252)");
      await expect(page.getByRole("button", { name: "cancel" })).toHaveCSS(
        "background-color",
        "rgb(32, 29, 29)",
      );
      expect((await orb.boundingBox())?.width).toBe(108);
      expect(await page.locator(".cap").boundingBox()).toMatchObject({
        width: 144,
        height: 108,
      });
      await expect.poll(crisp).toBe(true);
      await page.evaluate(() =>
        (window as any).emitNative("overlay-latched", false),
      );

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
      await expect(orb).toHaveCount(1);
      expect(
        await page.evaluate(() => (window as any).settingsControl.reads),
      ).toBe(readsBefore + 1);
      await page.evaluate(async () => {
        (window as any).emitNative("hide-overlay", null);
        const control = (window as any).settingsControl;
        control.hold = false;
        control.release();
      });
      await expect(orb).toHaveCount(0);
      await expect.poll(pendingFrames).toBe(0);

      await page.evaluate(() =>
        (window as any).emitNative("show-overlay", "recording"),
      );
      await expect(orb).toHaveCount(1);
      for (let i = 0; i < 6; i++) await speak();
      await expect.poll(spread).toBeGreaterThan(loud);

      // Live transcription fills the card beneath the ring, newest words grey,
      // and a new recording starts it empty again.
      const card = page.locator(".live-card");
      await expect(card).toHaveClass(/empty/);
      await page.evaluate(() =>
        (window as any).emitNative("live-transcript", {
          settled: "Hey ",
          tentative: "Sam",
        }),
      );
      await expect(card).toHaveText("Hey Sam");
      await expect(card.locator(".live-tentative")).toHaveText("Sam");
      const orbBox = await orb.boundingBox();
      const cardBox = await card.boundingBox();
      expect(cardBox!.y).toBeGreaterThanOrEqual(orbBox!.y + orbBox!.height);
      await page.evaluate(() =>
        (window as any).emitNative("show-overlay", "recording"),
      );
      await expect(card).toHaveClass(/empty/);

      // Parking remounts the capsule; its ring is drawn before the next hotkey.
      await page.evaluate(() =>
        (window as any).emitNative("hide-overlay", null),
      );
      await expect(orb).toHaveCount(0);
      await page.evaluate(() =>
        (window as any).emitNative("overlay-parked", null),
      );
      await expect(orb).toHaveCount(1);
      await expect.poll(spread).toBeGreaterThan(0);
    },
  );
}
