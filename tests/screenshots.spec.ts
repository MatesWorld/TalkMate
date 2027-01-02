import { initWithEvents } from "./nativeEvents";
import { reactBoot } from "./reactBoot";
import { test, expect, type Page } from "@playwright/test";

// A 1×1 PNG, served for every screenshot file.
const PNG = Buffer.from(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
  "base64",
);

const shot = (number: number) => ({
  id: `s${number}`,
  number,
});

/** A mocked backend for a page, recording every command. */
async function mockNative(page: Page, label: string, os = "macos") {
  await page.route("**/shots/**", (route) =>
    route.fulfill({ contentType: "image/png", body: PNG }),
  );
  await initWithEvents(page, { label, os }, (events, { label, os }) => {
    const native = {
      overlay: {
        visible: false,
        presentation: 0,
        state: "recording",
        latched: false,
      },
      calls: [] as { command: string; args: any }[],
      emit: events.emit,
      failCopies: false,
      // A drag ends when the test says so.
      endDrag: () => {},
    };
    Object.assign(window, {
      native,
      __TAURI_OS_PLUGIN_INTERNALS__: { os_type: os, platform: os },
      __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
      __TAURI_INTERNALS__: {
        metadata: { currentWindow: { label } },
        convertFileSrc: (name: string, protocol: string) => {
          if (protocol !== "talkmate-media" || !/^s\d+\.png$/.test(name))
            throw new Error("Expected a screenshot ID");
          return `/shots/${name}`;
        },
        transformCallback: events.transformCallback,
        async invoke(command: string, args: any) {
          if (command === "plugin:event|listen") return events.listen(args);
          native.calls.push({ command, args });
          if (command === "get_app_settings")
            return { app_language: "en", theme: "light" };
          if (command === "get_overlay_state") return native.overlay;
          if (
            command === "cancel_operation" ||
            command === "dismiss_overlay_presentation"
          )
            native.emit("hide-overlay", native.overlay.presentation + 1);
          if (command === "draw_copy" && native.failCopies)
            throw "The clipboard is busy";
          if (command === "show_result_toast") {
            native.overlay = {
              ...native.overlay,
              presentation: native.overlay.presentation + 1,
              ...events.resultToast(args.toast),
            };
            native.emit("show-overlay", native.overlay);
          }
          if (command === "drag_screenshots")
            return new Promise<null>((resolve) => {
              native.endDrag = () => resolve(null);
            });
          if (command === "save_dictation_to_notes")
            return { id: "n1", html: "", createdAt: "", updatedAt: "" };
          return null;
        },
      },
    });
  });
}

const callsTo = (page: Page, command: string) =>
  page.evaluate(
    (command) =>
      (window as any).native.calls
        .filter((call: { command: string }) => call.command === command)
        .map((call: { args: any }) => call.args),
    command,
  );

const TEXT =
  "On mobile, the Checkout button covers the total [image 1]. The promo code field loses focus [image 2: C].";

async function showFallback(
  page: Page,
  screenshots: ReturnType<typeof shot>[],
  os = "macos",
) {
  await mockNative(page, "recording_overlay", os);
  // The window with_shots in overlay.rs.
  await page.setViewportSize({ width: 500, height: 300 });
  await page.goto("/src/overlay/index.html");
  await expect
    .poll(() => callsTo(page, "get_overlay_state"))
    .not.toHaveLength(0);
  await page.evaluate(
    ({ text, screenshots }) => {
      const { native } = window as any;
      native.overlay = {
        visible: true,
        state: "copy_fallback",
        presentation: 1,
        recovery: { kind: "copy_fallback", text, screenshots },
      };
      native.emit("show-overlay", native.overlay);
    },
    { text: TEXT, screenshots },
  );
  await expect
    .poll(() => callsTo(page, "arm_copy_fallback_shortcuts"))
    .toHaveLength(1);
}

test("an unseen recovery cannot overtake a newer recording or hide", async ({
  page,
}) => {
  await mockNative(page, "recording_overlay");
  await page.goto("/src/overlay/index.html");
  await expect.poll(() => callsTo(page, "get_overlay_state")).toHaveLength(1);
  await page.evaluate(() => {
    const { native } = window as any;
    native.emit("show-overlay", {
      visible: true,
      presentation: 2,
      state: "recording",
    });
    native.emit("show-overlay", {
      visible: true,
      presentation: 1,
      recovery: { kind: "copy_fallback", text: "Stale", screenshots: [] },
    });
  });
  await expect(page.locator(".cap")).toBeVisible();
  await expect(page.locator(".fb-modal")).toHaveCount(0);
  await page.evaluate(() => {
    const { native } = window as any;
    native.emit("hide-overlay", 4);
    native.emit("show-overlay", {
      visible: true,
      presentation: 3,
      recovery: { kind: "transcription_failure", recording_saved: false },
    });
  });
  await expect(page.locator(".cap")).toHaveCount(0);
  await expect(page.locator(".overlay-toast")).toHaveCount(0);
  expect(await callsTo(page, "arm_failure_toast_shortcut")).toHaveLength(0);

  // A late event can also arrive during the pull itself. The newer native
  // snapshot wins, even though the webview saw a show after asking for it.
  await page.evaluate(() => {
    const { native } = window as any;
    native.overlay = { visible: true, presentation: 6, state: "recording" };
    document.dispatchEvent(new Event("visibilitychange"));
    native.emit("show-overlay", {
      visible: true,
      presentation: 5,
      recovery: { kind: "copy_fallback", text: "Stale", screenshots: [] },
    });
  });
  await expect(page.locator(".cap")).toBeVisible();
  await expect(page.locator(".fb-modal")).toHaveCount(0);
});

test("a wake recovers missed copy and retry cards exactly once, even during a fade", async ({
  page,
}) => {
  await showFallback(page, []);
  await page.evaluate(() => {
    const { native } = window as any;
    native.emit("hide-overlay", 2);
    native.overlay = {
      visible: true,
      state: "copy_fallback",
      presentation: 3,
      recovery: {
        kind: "copy_fallback",
        text: "Recovered draft",
        screenshots: [{ id: "s1", number: 1 }],
      },
    };
    document.dispatchEvent(new Event("visibilitychange"));
  });
  await expect(page.locator(".fb-body")).toHaveText("Recovered draft");
  await expect(page.locator(".fb-thumb")).toHaveCount(1);
  await expect
    .poll(() => callsTo(page, "arm_copy_fallback_shortcuts"))
    .toHaveLength(2);
  await page.evaluate(() => {
    const { native } = window as any;
    native.emit("show-overlay", native.overlay);
    native.emit("show-overlay", {
      ...native.overlay,
      presentation: 1,
      recovery: { kind: "copy_fallback", text: "Stale", screenshots: [] },
    });
    document.dispatchEvent(new Event("visibilitychange"));
  });
  await expect.poll(() => callsTo(page, "get_overlay_state")).toHaveLength(3);
  await expect(page.locator(".fb-body")).toHaveText("Recovered draft");
  expect(await callsTo(page, "arm_copy_fallback_shortcuts")).toHaveLength(2);
  await page.evaluate(() => {
    const { native } = window as any;
    native.overlay = {
      visible: true,
      state: "transcription_failure",
      presentation: 4,
      recovery: { kind: "transcription_failure", recording_saved: false },
    };
    document.dispatchEvent(new Event("visibilitychange"));
  });
  await expect(page.getByRole("button", { name: "Try again" })).toBeVisible();
  await expect(page.locator(".overlay-toast-time")).toHaveCount(0);
  await expect(page.locator(".fb-modal")).toHaveCount(0);
  await expect
    .poll(() => callsTo(page, "arm_failure_toast_shortcut"))
    .toHaveLength(1);
});

test(
  "the Copy Fallback Modal shows text, then screenshots, then Copy alone, and saves both to Notes",
  { tag: "@webkit" },
  async ({ page }) => {
    await showFallback(page, [shot(1), shot(2)]);
    const card = page.locator(".fallback-card");
    await expect(card).toHaveClass(/with-shots/);
    await expect(card.locator(".fb-chip")).toHaveText([
      "[image 1]",
      "[image 2: C]",
    ]);
    await expect(card.locator(".fb-thumb")).toHaveCount(2);
    await expect(card.locator(".fb-badge")).toHaveText(["1", "2"]);
    // It says why it shows, centred in the card.
    const title = card.getByRole("heading", { name: "Couldn't paste here" });
    await expect(title).toBeVisible();
    // Copy alone, beside the screenshots at the end of the card, measured
    // once its entrance has settled.
    await expect(card.getByRole("button")).toHaveCount(2);
    await card.evaluate((node) =>
      Promise.all(node.getAnimations().map((animation) => animation.finished)),
    );
    const copy = (await card
      .getByRole("button", { name: "Copy" })
      .boundingBox())!;
    const shots = (await card.locator(".fb-shots").boundingBox())!;
    const box = (await card.boundingBox())!;
    const words = await title.evaluate((node) => {
      const range = document.createRange();
      range.selectNodeContents(node);
      const { x, width } = range.getBoundingClientRect();
      return x + width / 2;
    });
    expect(Math.abs(words - (box.x + box.width / 2))).toBeLessThan(1);
    expect(copy.y + copy.height).toBeCloseTo(shots.y + shots.height, 0);
    expect(copy.x).toBeGreaterThan(shots.x + shots.width);
    expect(box.x + box.width - (copy.x + copy.width)).toBeCloseTo(17, 0);
    // Layout size, unaffected by the card's pop-in scale.
    expect(await card.evaluate((element) => element.offsetWidth)).toBe(440);
    // It fits its window, shadow and all.
    expect(await card.evaluate((element) => element.offsetHeight)).toBeLessThan(
      300 - 30 - 20,
    );

    // ⌘S saves the dictation with its screenshots. A toast says so, and the
    // modal closes.
    await page.evaluate(() =>
      (window as any).native.emit("copy-fallback-save", null),
    );
    await expect
      .poll(() => callsTo(page, "save_dictation_to_notes"))
      .toEqual([{ text: TEXT, screenshots: ["s1", "s2"] }]);
    await expect(card).toHaveCount(0);
    await expect(page.locator(".confirm-toast")).toHaveText("Saved to Notes");
  },
);

test(
  "the Copy Fallback Modal shows six lines, then fades and scrolls, and Copy fits its label",
  { tag: "@webkit" },
  async ({ page }) => {
    await showFallback(page, []);
    const card = page.locator(".fallback-card");
    const body = card.locator(".fb-body");
    await expect(body).not.toHaveAttribute("data-more");

    const long = Array(20).fill("Thanks for the notes from Tuesday.").join(" ");
    await page.evaluate(
      (text) =>
        (window as any).native.emit("show-overlay", {
          visible: true,
          presentation: 2,
          recovery: { kind: "copy_fallback", text, screenshots: [] },
        }),
      long,
    );
    await expect(body).toHaveAttribute("data-more");
    expect(await body.evaluate((node) => node.clientHeight)).toBe(6 * 22);
    // The whole card fits its window, with room for its shadow.
    expect(
      await card.evaluate((node) => node.offsetTop),
    ).toBeGreaterThanOrEqual(16);
    // At its end, nothing fades.
    await body.evaluate((node) => node.scrollTo(0, node.scrollHeight));
    await expect(body).not.toHaveAttribute("data-more");

    const copy = card.getByRole("button", { name: "Copy" });
    expect(await copy.evaluate((node) => node.offsetWidth)).toBe(72);
    await copy.click();
    expect(await callsTo(page, "plugin:clipboard-manager|write_text")).toEqual([
      expect.objectContaining({ text: long }),
    ]);
  },
);

test("macOS Copy includes every screenshot, HTML and text", async ({
  page,
}) => {
  await showFallback(page, [shot(1), shot(2)]);
  await page.evaluate(() =>
    (window as any).native.emit("copy-fallback-copy", null),
  );
  await expect.poll(() => callsTo(page, "draw_copy")).toHaveLength(1);
  const [write] = await callsTo(page, "draw_copy");
  expect(write.text).toBe(TEXT);
  expect(write.ids).toEqual(["s1", "s2"]);
  expect(write.html.match(/<img src="data:image\/png;base64,/g)).toHaveLength(
    2,
  );
  expect(write.html).toContain('alt="[image 2: C]"');
  expect(await callsTo(page, "plugin:clipboard-manager|write_text")).toEqual(
    [],
  );
});

test("Windows Copy includes native screenshots, HTML and text in one write", async ({
  page,
}) => {
  await showFallback(page, [shot(1), shot(2)], "windows");
  await page.getByRole("button", { name: "Copy" }).click();
  await expect
    .poll(() => callsTo(page, "draw_copy"))
    .toEqual([
      {
        text: TEXT,
        ids: ["s1", "s2"],
        html: expect.stringContaining('alt="[image 2: C]"'),
      },
    ]);
  expect(await callsTo(page, "plugin:clipboard-manager|write_text")).toEqual(
    [],
  );
  expect(await callsTo(page, "plugin:clipboard-manager|write_html")).toEqual(
    [],
  );
  // Ctrl+V can start while the "Copied" toast shows. Neither the modal nor
  // the toast may cancel the remaining pictures or the transcript as it goes.
  await expect(page.locator(".confirm-toast")).toHaveText("Copied");
  await expect(page.locator(".fallback-card")).toHaveCount(0);
  await expect
    .poll(() => callsTo(page, "dismiss_overlay_presentation"))
    .toHaveLength(1);
  expect(await callsTo(page, "cancel_operation")).toEqual([]);
});

test(
  "a dragged screenshot leaves its slot empty until the drag ends",
  { tag: "@webkit" },
  async ({ page }) => {
    await showFallback(page, [shot(1), shot(2)]);
    const second = page.locator(".fb-thumb").nth(1);
    const box = (await second.boundingBox())!;
    await page.mouse.move(box.x + 20, box.y + 20);
    await page.mouse.down();
    await page.mouse.move(box.x + 40, box.y + 30);
    await expect(page.locator(".fb-thumb.slot")).toHaveCount(1);
    expect(await callsTo(page, "drag_screenshots")).toEqual([{ ids: ["s2"] }]);
    await page.mouse.up();
    await page.evaluate(() => (window as any).native.endDrag());
    await expect(page.locator(".fb-thumb.slot")).toHaveCount(0);
    await expect(page.locator(".fb-thumb")).toHaveCount(2);
  },
);

test(
  "dragging a screenshot pauses the countdown until the drag ends, off the card too",
  { tag: "@webkit" },
  async ({ page }) => {
    await page.clock.install();
    await showFallback(page, [shot(1), shot(2)]);
    const first = page.locator(".fb-thumb").first();
    const box = (await first.boundingBox())!;
    await page.mouse.move(box.x + 20, box.y + 20);
    await page.mouse.down();
    await page.mouse.move(box.x + 40, box.y + 30);
    await expect(page.locator(".fb-thumb.slot")).toHaveCount(1);
    // The system owns the drag now, wherever the pointer goes.
    await page.mouse.move(2, 300);
    // The countdown uses elapsed time. Advance one frame across the deadline,
    // without forcing WebKit to render hundreds of intermediate frames.
    await page.clock.fastForward(10_000);
    await expect(page.locator(".fb-thumb.slot")).toHaveCount(1);
    expect(await callsTo(page, "cancel_operation")).toEqual([]);
    await page.mouse.up();
    await page.evaluate(() => (window as any).native.endDrag());
    await expect(page.locator(".fb-thumb.slot")).toHaveCount(0);
    await page.clock.fastForward(10_000);
    await expect.poll(() => callsTo(page, "cancel_operation")).toHaveLength(1);
  },
);

test("after a paste stopped partway, Copy still takes the whole text and every screenshot", async ({
  page,
}) => {
  // The backend sends every screenshot again, pasted or not.
  await showFallback(page, [shot(1), shot(2)]);
  await expect(page.locator(".fb-thumb")).toHaveCount(2);
  await page.getByRole("button", { name: "Copy" }).click();
  await expect.poll(() => callsTo(page, "draw_copy")).toHaveLength(1);
  const [write] = await callsTo(page, "draw_copy");
  expect(write.ids).toEqual(["s1", "s2"]);
  expect(write.html.match(/<img /g)).toHaveLength(2);
  expect(write.text).toBe(TEXT);
  await expect(page.locator(".confirm-toast")).toHaveText("Copied");
});

test(
  "eight screenshots scroll, with an arrow only at a hovered faded edge",
  { tag: "@webkit" },
  async ({ page }) => {
    await showFallback(
      page,
      Array.from({ length: 8 }, (_, index) => shot(index + 1)),
    );
    const strip = page.locator(".fb-strip");
    await expect(strip).toBeVisible();
    expect(
      await page
        .locator(".fb-thumb")
        .first()
        .evaluate((thumb) => [thumb.offsetWidth, thumb.offsetHeight]),
    ).toEqual([96, 60]);
    await expect(page.locator(".fb-fade.right")).toBeVisible();
    await expect(page.locator(".fb-fade.left")).toHaveCount(0);
    await expect(page.locator(".fb-chev")).toHaveCount(0);

    // The backend reports the pointer at the right edge of the row.
    const card = (await page.locator(".fallback-card").boundingBox())!;
    const row = (await strip.boundingBox())!;
    await page.evaluate(
      (point) => (window as any).native.emit("modal-pointer", point),
      [
        Math.round(row.x + row.width - 10 - card.x),
        Math.round(row.y + row.height / 2 - card.y),
      ],
    );
    const next = page.getByRole("button", { name: "Next screenshot" });
    await expect(next).toBeVisible();
    expect(
      await next.evaluate((button) => [
        button.offsetWidth,
        button.offsetHeight,
      ]),
    ).toEqual([28, 28]);
    await next.click();
    await expect
      .poll(() => page.locator(".fb-rail").evaluate((rail) => rail.scrollLeft))
      .toBeGreaterThan(0);
    await expect(page.locator(".fb-fade.left")).toBeVisible();
  },
);

test(
  "screenshot arrows reach both edges inside a right-to-left card",
  { tag: "@webkit" },
  async ({ page }) => {
    await showFallback(page, [shot(1), shot(2), shot(3), shot(4)]);
    const card = page.locator(".fallback-card");
    await card.evaluate((node) => node.setAttribute("dir", "rtl"));
    await card.evaluate((node) =>
      Promise.all(node.getAnimations().map((a) => a.finished)),
    );
    const strip = page.locator(".fb-strip");
    const box = (await strip.boundingBox())!;
    await strip.hover({ position: { x: box.width - 10, y: box.height / 2 } });
    await page.locator(".fb-chev.right").click();
    await expect(page.locator(".fb-fade.right")).toHaveCount(0);
    await strip.hover({ position: { x: 10, y: box.height / 2 } });
    const back = page.locator(".fb-chev.left");
    await expect(back.locator("svg")).toHaveCSS(
      "transform",
      "matrix(-1, 0, 0, -1, 0, 0)",
    );
    await back.click();
    await expect(page.locator(".fb-fade.left")).toHaveCount(0);
    await expect(page.locator(".fb-fade.right")).toBeVisible();
  },
);

test("history shows a dictation's screenshots, opens the viewer at a marker, and copies one", async ({
  page,
}) => {
  await mockNative(page, "main");
  await page.route("**/screenshots-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html><body><div id="root"></div><script type="module">
  ${reactBoot}
  const { TranscriptList } = await import('/src/components/home/TranscriptList.tsx');
  const { CopyToaster } = await import('/src/components/CopyToaster.tsx');
  const entries = [{ id: 1, file_name: 'a.wav', timestamp: 1788000000, saved: false, title: '',
    transcription_text: ${JSON.stringify(TEXT)}, post_processed_text: null, post_process_prompt: null,
    post_process_requested: false, screenshots: ${JSON.stringify([shot(1), shot(2)])} }];
  ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(React.Fragment, null,
    React.createElement(CopyToaster), React.createElement(TranscriptList, {
    entries, searchQuery: '', onSearchChange: () => {}, isSearching: false,
    sentinelRef: { current: null }, onDelete: async () => {} })));
</script></body></html>`,
    }),
  );
  await page.goto("/screenshots-test");
  const stack = page.getByRole("button", { name: "2 screenshots" });
  await expect(stack).toBeVisible();

  // The More menu, in order.
  await page.getByRole("button", { name: "More options" }).click();
  await expect(
    page.locator("[role=menu][data-open] [role=menuitem]"),
  ).toHaveText([
    "Re-transcribe",
    "Play audio",
    "Save to Notes",
    "Delete transcript",
  ]);
  await page
    .locator("[role=menu][data-open]")
    .getByRole("menuitem", { name: "Save to Notes" })
    .click();
  await expect
    .poll(() => callsTo(page, "save_dictation_to_notes"))
    .toEqual([{ text: TEXT, screenshots: ["s1", "s2"] }]);

  // Copy keeps its icon. A toast at the bottom centre says how it went, and
  // one that failed waits for Try again or Escape.
  const copyButton = page.getByRole("button", { name: "Copy transcript" });
  const icon = await copyButton.innerHTML();
  // Not one that is fading out.
  const toast = page.locator(".confirm-toast:not([inert])");
  await page.evaluate(() => ((window as any).native.failCopies = true));
  await copyButton.click();
  await expect(toast).toContainText("Something went wrong");
  await page.keyboard.press("Escape");
  await expect(toast).toHaveCount(0);
  await copyButton.click();
  await toast.getByRole("button", { name: "Try again" }).click();
  await expect.poll(() => callsTo(page, "draw_copy")).toHaveLength(3);
  await expect(toast).toContainText("Something went wrong");
  await page.evaluate(() => ((window as any).native.failCopies = false));
  await toast.getByRole("button", { name: "Try again" }).click();
  await expect(toast).toHaveText("Copied");
  expect(await copyButton.innerHTML()).toBe(icon);
  // Measured once it has slid in.
  const view = page.viewportSize()!;
  await expect
    .poll(async () => {
      const box = (await toast.boundingBox())!;
      return [
        Math.round(box.x + box.width / 2 - view.width / 2),
        Math.round(view.height - box.y - box.height),
        box.height,
      ];
    })
    .toEqual([0, 45, 40]);
  await expect(toast).toHaveCount(0);

  // A marker opens the viewer at its screenshot.
  await page.getByRole("button", { name: "Screenshot 2" }).first().click();
  const viewer = page.getByRole("dialog");
  await expect(viewer.getByText("Screenshot 2 of 2")).toBeVisible();
  await page.keyboard.press("ArrowLeft");
  await expect(viewer.getByText("Screenshot 1 of 2")).toBeVisible();
  await expect(
    viewer.getByRole("button", { name: "Screenshot 1" }).first(),
  ).toHaveClass(/font-semibold/);
  // Use the shortcut of the mocked Mac, independent of the host running Playwright.
  await page.keyboard.press("Meta+c");
  await expect
    .poll(() => callsTo(page, "copy_screenshot"))
    .toEqual([{ id: "s1" }]);
  await expect(toast).toHaveText("Copied");
  await page.keyboard.press("Escape");
  await expect(viewer).toHaveCount(0);

  // The stack opens it at the first.
  await stack.click();
  await expect(
    page.getByRole("dialog").getByText("Screenshot 1 of 2"),
  ).toBeVisible();
});
