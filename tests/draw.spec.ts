import { expect, test, type Page } from "@playwright/test";

async function openDraw(page: Page, label: string) {
  await page.addInitScript((label) => {
    const calls: [string, any][] = [];
    const callbacks: ((e: any) => void)[] = [];
    const handlers = new Map<string, number>();
    Object.assign(window, {
      calls,
      emitNative: (event: string, payload: unknown) =>
        callbacks[handlers.get(event)!]({ event, payload }),
      __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
      __TAURI_OS_PLUGIN_INTERNALS__: { platform: "macos" },
      __TAURI_INTERNALS__: {
        metadata: { currentWindow: { label } },
        transformCallback: (fn: (e: any) => void) => callbacks.push(fn) - 1,
        invoke: async (name: string, args: any) => {
          if (name === "plugin:event|listen") {
            handlers.set(args.event, args.handler);
            return args.handler;
          }
          if (name === "get_app_settings")
            return { app_language: "en", theme: "light" };
          if (name.startsWith("draw_")) calls.push([name, args]);
          return null;
        },
      },
    });
  }, label);
  await page.goto("/src/overlay/draw.html");
  await page.waitForFunction(() =>
    (window as any).calls.some(([, args]: any) => args.action === "ready"),
  );
}

const strokes = (page: Page) =>
  page.evaluate(() =>
    (window as any).calls.filter(([cmd]: any) => cmd === "draw_stroke"),
  );

test(
  "lifting the pen waits for capture and a duplicate event never saves twice",
  { tag: "@webkit" },
  async ({ page }) => {
    await page.setViewportSize({ width: 800, height: 600 });
    await openDraw(page, "draw-screen-0");
    const emit = (event: string, payload: unknown = null) =>
      page.evaluate(
        ([event, payload]) => (window as any).emitNative(event, payload),
        [event, payload] as const,
      );
    await emit("draw-session", 4);
    await emit("draw-pen");
    // The layer lets clicks through to the app, which extends its selection.
    await page.mouse.move(200, 150);
    await page.mouse.down();
    await page.mouse.move(400, 300);
    await page.mouse.up();
    // Moving with the shortcut held draws.
    await emit("draw-pointer", [4, 0.25, 0.25, null, 1]);
    await emit("draw-pointer", [4, 0.5, 0.5, 1, 2]);
    await emit("draw-release");
    await emit("draw-release");
    expect(await strokes(page)).toHaveLength(0);
    await emit("draw-capture", [4, 1]);
    await emit("draw-capture", [4, 1]);
    expect(await strokes(page)).toEqual([
      [
        "draw_stroke",
        {
          generation: 4,
          id: 1,
          ink: expect.stringMatching(/^iVBOR/),
        },
      ],
    ]);
  },
);

test("holding the shortcut draws without a click; a tap or a cancel leaves no screenshot", async ({
  page,
}) => {
  await openDraw(page, "draw-screen-1");
  const emit = (event: string, payload: unknown = null) =>
    page.evaluate(
      ([event, payload]) => (window as any).emitNative(event, payload),
      [event, payload] as const,
    );
  await emit("draw-session", 10);
  // Moving without the shortcut held draws nothing.
  await emit("draw-pointer", [10, 0.1, 0.1, null, 1]);
  await emit("draw-pointer", [10, 0.3, 0.3, null, 1]);
  // A tap: the pen goes down and up with the pointer all but still.
  await emit("draw-pen");
  await emit("draw-pointer", [10, 0.3, 0.3, null, 1]);
  await emit("draw-pointer", [10, 0.301, 0.301, null, 1]);
  await emit("draw-release");
  // Typing while it is held cancels the mark.
  await emit("draw-pen");
  await emit("draw-pointer", [10, 0.2, 0.1, null, 1]);
  await emit("draw-pointer", [10, 0.3, 0.2, 1, 2]);
  await emit("draw-cancel");
  await emit("draw-release");
  // A real mark: held and moved.
  await emit("draw-pen");
  await emit("draw-pointer", [10, 0.2, 0.1, null, 1]);
  await emit("draw-pointer", [10, 0.3, 0.2, 1, 2]);
  await emit("draw-release");
  await emit("draw-capture", [10, 1]);
  const sent = await strokes(page);
  expect(sent).toHaveLength(1);
  expect(sent[0][1].generation).toBe(10);
});

test(
  "separate strokes stay visible and save together without the pen or a connecting line",
  { tag: "@webkit" },
  async ({ page }) => {
    await page.setViewportSize({ width: 800, height: 600 });
    await openDraw(page, "draw-screen-0");
    const result = await page.evaluate(async () => {
      const { emitNative: emit, calls } = window as any;
      const canvas = document.querySelector("canvas")!;
      const samples = (canvas: HTMLCanvasElement) =>
        [
          [200, 150],
          [317, 133],
          [400, 300],
          [600, 450],
        ].map(
          ([x, y]) =>
            canvas
              .getContext("2d")!
              .getImageData(
                (x * canvas.width) / 800,
                (y * canvas.height) / 600,
                1,
                1,
              ).data[3],
        );
      const stroke = (x: number, y: number, id: number) => {
        emit("draw-pen");
        emit("draw-pointer", [4, x, y, null, id]);
        emit("draw-pointer", [4, x + 0.25, y, id, id + 1]);
      };
      const images = () =>
        calls.filter(([name]: string[]) => name === "draw_stroke");
      const saved = async () => {
        const image = new Image();
        image.src = "data:image/png;base64," + images().at(-1)[1].ink;
        await image.decode();
        const copy = document.createElement("canvas");
        copy.width = image.width;
        copy.height = image.height;
        copy.getContext("2d")!.drawImage(image, 0, 0);
        return samples(copy);
      };
      emit("draw-session", 4);
      stroke(0.125, 0.25, 1);
      emit("draw-release");
      const waiting = samples(canvas);
      const flashing = canvas.getAnimations().length;
      // Typing and an accidental tap must discard only the new stroke.
      stroke(0.375, 0.5, 1);
      await new Promise(requestAnimationFrame);
      emit("draw-cancel");
      emit("draw-pen");
      emit("draw-pointer", [4, 0.5, 0.5, null, 1]);
      emit("draw-release");
      stroke(0.625, 0.75, 1);
      await new Promise(requestAnimationFrame);
      const drawing = samples(canvas);
      emit("draw-release");
      emit("draw-capture", [3, 1]);
      const early = images().length;
      emit("draw-capture", [4, 1]);
      const first = await saved();
      stroke(0.375, 0.5, 2);
      emit("draw-release");
      emit("draw-capture", [4, 2]);
      return {
        waiting,
        flashing,
        drawing,
        early,
        first,
        second: await saved(),
        ids: images().map(([, args]: any) => args.id),
      };
    });
    expect(result).toEqual({
      waiting: [255, 0, 0, 0],
      flashing: 0,
      drawing: [255, 0, 0, 255],
      early: 0,
      first: [255, 0, 0, 255],
      second: [0, 0, 255, 0],
      ids: [1, 2],
    });
  },
);

test(
  "the tray previews, expands and removes the selected screenshot, and asks for Screen Recording",
  { tag: "@webkit" },
  async ({ page }) => {
    await page.setViewportSize({ width: 284, height: 208 });
    await openDraw(page, "draw-tray");
    const tray = (payload: object) =>
      page.evaluate(
        (payload) => (window as any).emitNative("draw-tray", payload),
        payload,
      );
    const payload = {
      generation: 7,
      expanded: false,
      failed: false,
      permission: false,
      shots: [
        [3, ""],
        [8, ""],
      ],
    };
    await tray(payload);
    await expect(page.getByRole("button")).toHaveCount(2);
    await expect(page.getByRole("button", { name: "Delete" })).toHaveCount(0);
    await page.getByRole("button", { name: "Preview screenshot 1" }).click();
    await page.setViewportSize({ width: 520, height: 380 });
    await tray({ ...payload, expanded: true });
    await expect(page.getByText("Screenshot 1 of 2")).toBeVisible();
    await page.getByRole("button", { name: "Next screenshot" }).click();
    await expect(page.getByText("Screenshot 2 of 2")).toBeVisible();
    await page.getByRole("button", { name: "Previous screenshot" }).click();
    await page.getByRole("button", { name: "Delete" }).click();
    const actions = await page.evaluate(() =>
      (window as any).calls.slice(1).map(([, args]: any) => args),
    );
    expect(actions).toEqual(
      ["expand", "remove"].map((action) => ({ generation: 7, id: 3, action })),
    );
    // Nothing to drag or close: the dictation pastes them.
    await expect(page.getByRole("button", { name: "Close" })).toHaveCount(0);

    await tray({
      generation: 8,
      expanded: false,
      failed: false,
      permission: true,
      shots: [],
    });
    await expect(
      page.getByText(/Screen Recording|record the screen/),
    ).toBeVisible();
  },
);

test("native positions draw without webview hover and ignore older sessions", async ({
  page,
}) => {
  await openDraw(page, "draw-screen-0");
  await page.evaluate(() => {
    const emit = (window as any).emitNative;
    emit("draw-session", 55);
    emit("draw-pen", null);
    // The only current sample arrived at release. A stale point must
    // neither complete the line nor cause an unmarked desktop to be saved.
    emit("draw-pointer", [54, 0.1, 0.1, null, 1]);
    emit("draw-pointer", [55, 0.3, 0.2, 1, 2]);
    emit("draw-release", null);
    emit("draw-capture", [55, 1]);
    emit("draw-pen", null);
    emit("draw-pointer", [55, 0.25, 0.5, null, 1]);
    emit("draw-pointer", [55, 0.5, 0.75, 1, 2]);
    emit("draw-release", null);
    emit("draw-capture", [55, 1]);
  });
  expect(await strokes(page)).toEqual([
    [
      "draw_stroke",
      {
        generation: 55,
        id: 1,
        ink: expect.stringMatching(/^iVBOR/),
      },
    ],
  ]);
});

test("cancelling a dictation clears the pending picture and its deadline", async ({
  page,
}) => {
  await openDraw(page, "draw-screen-0");
  const alpha = await page.evaluate(() => {
    const emit = (window as any).emitNative;
    const canvas = document.querySelector("canvas")!;
    const mark = () =>
      canvas
        .getContext("2d")!
        .getImageData(canvas.width / 2, canvas.height / 2, 1, 1).data[3];
    emit("draw-session", 10);
    emit("draw-pen");
    emit("draw-pointer", [10, 0.3, 0.5, null, 1]);
    emit("draw-pointer", [10, 0.7, 0.5, 1, 2]);
    emit("draw-release");
    const before = mark();
    emit("draw-session", null);
    const cleared = mark();
    emit("draw-session", 11);
    emit("draw-capture", [10, 1]);
    return [before, cleared, mark()];
  });
  expect(alpha).toEqual([255, 0, 0]);
  expect(await strokes(page)).toHaveLength(0);
});

test(
  "five latest screenshots stack above the bottom edge with access to older marks",
  { tag: "@webkit" },
  async ({ page }) => {
    await page.setViewportSize({ width: 168, height: 546 });
    await openDraw(page, "draw-tray");
    await page.evaluate(() =>
      (window as any).emitNative("draw-tray", {
        generation: 7,
        failed: false,
        permission: false,
        expanded: false,
        shots: Array.from({ length: 7 }, (_, i) => [i + 1, ""]),
      }),
    );
    const thumbs = page.getByRole("button", { name: /Preview screenshot/ });
    await expect(thumbs).toHaveCount(5);
    await expect(thumbs.first()).toHaveAccessibleName("Preview screenshot 3");
    await expect(thumbs.last()).toHaveAccessibleName("Preview screenshot 7");
    expect(
      await thumbs
        .last()
        .evaluate((e) => [
          (e as HTMLElement).offsetWidth,
          (e as HTMLElement).offsetHeight,
          (e as HTMLElement).offsetTop,
        ]),
    ).toEqual([144, 90, 444]);
    await page.getByRole("button", { name: "+2 more" }).click();
    await expect(thumbs).toHaveCount(2);
    await expect(thumbs.first()).toHaveAccessibleName("Preview screenshot 1");
    await page.getByRole("button", { name: "Next screenshot" }).click();
    await expect(thumbs).toHaveCount(5);
  },
);

test(
  "capture flashes a frame around the mark and saves only the outline and letter",
  { tag: "@webkit" },
  async ({ page }) => {
    await page.emulateMedia({ reducedMotion: "no-preference" });
    await page.setViewportSize({ width: 800, height: 600 });
    await openDraw(page, "draw-screen-0");
    const { flash, duration, pixels } = await page.evaluate(async () => {
      const emit = (window as any).emitNative;
      emit("draw-session", 6);
      emit("draw-pen");
      emit("draw-pointer", [6, 0.4, 0.5, null, 2]);
      emit("draw-pointer", [6, 0.5, 0.5, 2, 3]);
      emit("draw-release");
      emit("draw-capture", [6, 2]);
      const live = document.querySelector("canvas")!;
      // Top edge of the 240 by 150 flash centred on the stroke.
      const flash = Array.from(
        live
          .getContext("2d")!
          .getImageData(360 * devicePixelRatio, 226 * devicePixelRatio, 1, 1)
          .data,
      );
      const duration = live.getAnimations()[0]?.effect?.getTiming().duration;
      const { ink } = (window as any).calls.find(
        ([cmd]: string[]) => cmd === "draw_stroke",
      )[1];
      const image = new Image();
      image.src = "data:image/png;base64," + ink;
      await image.decode();
      const canvas = document.createElement("canvas");
      canvas.width = image.width;
      canvas.height = image.height;
      const ctx = canvas.getContext("2d")!;
      ctx.drawImage(image, 0, 0);
      const pixel = (x: number, y: number) =>
        Array.from(
          ctx.getImageData(
            Math.round(x * devicePixelRatio),
            Math.round(y * devicePixelRatio),
            1,
            1,
          ).data,
        );
      return {
        flash,
        duration,
        pixels: [
          pixel(360, 300),
          pixel(360, 303),
          pixel(305, 285),
          pixel(417, 283),
          pixel(360, 226),
        ],
      };
    });
    expect(flash.slice(0, 3)).toEqual([255, 255, 255]);
    expect(flash[3]).toBeGreaterThan(0);
    expect(duration).toBeGreaterThan(0);
    expect(pixels[0]).toEqual([85, 154, 0, 255]);
    expect(pixels[1][0]).toBeGreaterThan(210);
    expect(pixels[2][3]).toBe(255);
    expect(pixels[3][3]).toBe(0);
    expect(pixels[4][3]).toBe(0);
  },
);

test(
  "small pointer wobbles leave a smooth outline on screen and in the Screenshot",
  { tag: "@webkit" },
  async ({ page }) => {
    await page.setViewportSize({ width: 800, height: 600 });
    await openDraw(page, "draw-screen-0");
    const { live, saved } = await page.evaluate(async () => {
      const emit = (window as any).emitNative;
      emit("draw-session", 6);
      emit("draw-pen");
      for (let i = 0; i <= 80; i++) {
        const y = i % 2 ? 298 : 302;
        emit("draw-pointer", [6, (100 + 6 * i) / 800, y / 600, 1, 2]);
        if (i % 8 === 0) await new Promise(requestAnimationFrame);
      }
      // Check both edges along the middle of the line, away from the ends.
      const samples = (ctx: CanvasRenderingContext2D) => {
        const scale = ctx.canvas.width / innerWidth;
        const row = (y: number) => {
          const data = ctx.getImageData(
            140 * scale,
            y * scale,
            400 * scale,
            1,
          ).data;
          return Array.from(data).filter((_, i) => i % 4 === 3);
        };
        return {
          outside: Math.max(...row(295), ...row(304)),
          inside: Math.min(...row(299), ...row(300)),
        };
      };
      const live = samples(document.querySelector("canvas")!.getContext("2d")!);
      emit("draw-release");
      emit("draw-capture", [6, 1]);
      const { ink } = (window as any).calls.find(
        ([cmd]: string[]) => cmd === "draw_stroke",
      )[1];
      const image = new Image();
      image.src = "data:image/png;base64," + ink;
      await image.decode();
      const canvas = document.createElement("canvas");
      canvas.width = image.width;
      canvas.height = image.height;
      const ctx = canvas.getContext("2d")!;
      ctx.drawImage(image, 0, 0);
      return { live, saved: samples(ctx) };
    });
    for (const { outside, inside } of [live, saved]) {
      expect(outside).toBeLessThan(100);
      expect(inside).toBe(255);
    }
  },
);

test("a small movement repaints only near the pen and preserves crossed ink", async ({
  page,
}) => {
  await page.setViewportSize({ width: 800, height: 600 });
  await openDraw(page, "draw-screen-0");
  const result = await page.evaluate(async () => {
    const emit = (window as any).emitNative;
    emit("draw-session", 6);
    emit("draw-pen");
    const move = (x: number, y: number) =>
      emit("draw-pointer", [6, x / 800, y / 600, 1, 2]);
    for (let x = 100; x <= 700; x += 4) move(x, 300);
    move(700, 100);
    move(400, 100);
    for (let y = 104; y <= 280; y += 4) move(400, y);
    await new Promise(requestAnimationFrame);
    const canvas = document.querySelector("canvas")!;
    const ctx = canvas.getContext("2d")!;
    const clear = ctx.clearRect.bind(ctx);
    let cleared = 0;
    ctx.clearRect = (x, y, w, h) => {
      cleared += w * h;
      clear(x, y, w, h);
    };
    for (let y = 284; y <= 340; y += 4) {
      move(400, y);
      await new Promise(requestAnimationFrame);
    }
    const scale = canvas.width / innerWidth;
    const pixel = (x: number, y: number) =>
      Array.from(ctx.getImageData(x * scale, y * scale, 1, 1).data);
    return {
      cleared: cleared / (canvas.width * canvas.height),
      ink: pixel(200, 300),
      crossing: [pixel(395, 300), pixel(400, 300), pixel(405, 300)],
      oldTip: pixel(417, 263),
      newTip: pixel(417, 323),
    };
  });
  // Even together, these updates should cost less than one full clear.
  expect(result.cleared).toBeLessThan(1);
  expect(result.ink[3]).toBe(255);
  expect(result.crossing).toEqual(Array(3).fill(result.ink));
  expect(result.oldTip[3]).toBe(0);
  expect(result.newTip[3]).toBe(255);
});

test("reduced motion skips the flash but still saves the Screenshot", async ({
  page,
}) => {
  await page.emulateMedia({ reducedMotion: "reduce" });
  await openDraw(page, "draw-screen-0");
  const animations = await page.evaluate(() => {
    const emit = (window as any).emitNative;
    emit("draw-session", 6);
    emit("draw-pen");
    emit("draw-pointer", [6, 0.4, 0.5, null, 1]);
    emit("draw-pointer", [6, 0.5, 0.5, 1, 2]);
    emit("draw-release");
    emit("draw-capture", [6, 1]);
    return document.querySelector("canvas")!.getAnimations().length;
  });
  expect(animations).toBe(0);
  expect(await strokes(page)).toHaveLength(1);
});

test.describe("Draw on a scaled display", () => {
  test.use({ deviceScaleFactor: 1.5 });

  test(
    "the live and saved outlines stay on the same targets as the overlay resizes",
    { tag: "@webkit" },
    async ({ page }) => {
      await page.setViewportSize({ width: 800, height: 450 });
      await openDraw(page, "draw-screen-0");
      const beforeMoving = await page.evaluate(async () => {
        const emit = (window as any).emitNative;
        emit("draw-session", 9);
        emit("draw-pen");
        emit("draw-pointer", [9, 0.625, 0.25, null, 1]);
        await new Promise(requestAnimationFrame);
        const ctx = document.querySelector("canvas")!.getContext("2d")!;
        // Just behind the tip should be clear until the pointer moves.
        const alpha = ctx.getImageData(
          497 * devicePixelRatio,
          112 * devicePixelRatio,
          1,
          1,
        ).data[3];
        // Paint enough of the top edge to cache it at the original size.
        for (let i = 1; i <= 64; i++) {
          emit("draw-pointer", [9, 0.625 + i / 256, 0.25, 1, 2]);
          if (i % 8 === 0) await new Promise(requestAnimationFrame);
        }
        return alpha;
      });
      expect(beforeMoving).toBe(0);
      await page.setViewportSize({ width: 1600, height: 900 });
      const result = await page.evaluate(async () => {
        const emit = (window as any).emitNative;
        emit("draw-pointer", [9, 0.875, 0.75, 1, 2]);
        emit("draw-pointer", [9, 0.625, 0.75, 1, 2]);
        await new Promise(requestAnimationFrame);
        emit("draw-pointer", [9, 0.625, 0.25, 1, 2]);
        await new Promise(requestAnimationFrame);
        const samples = (canvas: HTMLCanvasElement) => {
          const ctx = canvas.getContext("2d")!;
          return [
            [0.75, 0.25],
            [0.875, 0.5],
            [0.75, 0.75],
            [0.625, 0.5],
            [0.75, 0.5],
            [0.375, 0.125],
            [0, 0],
          ].map(
            ([x, y]) =>
              ctx.getImageData(x * canvas.width, y * canvas.height, 1, 1)
                .data[3],
          );
        };
        const live = samples(document.querySelector("canvas")!);
        emit("draw-release");
        emit("draw-capture", [9, 1]);
        const { ink } = (window as any).calls.find(
          ([cmd]: string[]) => cmd === "draw_stroke",
        )[1];
        const image = new Image();
        image.src = "data:image/png;base64," + ink;
        await image.decode();
        const saved = document.createElement("canvas");
        saved.width = image.width;
        saved.height = image.height;
        saved.getContext("2d")!.drawImage(image, 0, 0);
        return {
          live,
          saved: samples(saved),
          size: [image.width, image.height],
        };
      });
      expect(result.size).toEqual([2048, 1152]);
      expect(result.live).toEqual([255, 255, 255, 255, 0, 0, 0]);
      expect(result.saved).toEqual(result.live);
    },
  );
});
