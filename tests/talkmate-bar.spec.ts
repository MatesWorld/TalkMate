import { test, expect, type Locator, type Page } from "@playwright/test";

/** Texts the Clipboard list holds by default, newest first. */
const COPIED = [
  "https://example.com/pull/158",
  "Hi Priya, thanks for the notes from Tuesday. I've folded them into the plan and moved the launch review to Thursday.",
];

/** A mocked backend that records every command, for the bar's page or its
    toast window's page. */
async function mockBackend(
  page: Page,
  {
    shortcuts = true,
    position = "bottom",
    os = "macos",
    clipboard = COPIED,
    screenshots = false,
    dictations = true,
    microphones = ["MacBook Pro Microphone", "AirPods Pro"],
  } = {},
) {
  await page.addInitScript(
    ([
      withShortcuts,
      position,
      os,
      copied,
      withScreenshots,
      microphones,
      withDictations,
    ]) => {
      const now = Math.floor(Date.now() / 1000);
      const entry = (id: number, text: string, cleaned: string | null) => ({
        id,
        file_name: "",
        timestamp: now - id * 60,
        saved: false,
        title: "",
        transcription_text: text,
        post_processed_text: cleaned,
        post_process_prompt: null,
        post_process_requested: cleaned !== null,
        // A Draw dictation, when asked for: two screenshots.
        screenshots:
          withScreenshots && id === 4
            ? [1, 2].map((number) => ({
                id: `s${number}`,
                number,
                path: `shot-${number}.png`,
              }))
            : [],
      });
      let nextId = 1;
      const callbacks = new Map<number, (event: unknown) => void>();
      const listeners = new Map<number, { event: string; handler: number }>();
      const calls: [string, any][] = [];
      Object.assign(window, {
        barTest: { calls, copied, microphone: null, fail: [], presentation: 1 },
        emitNative: (event: string, payload: unknown) => {
          for (const [id, listener] of listeners) {
            if (listener.event === event)
              callbacks.get(listener.handler)?.({ id, event, payload });
          }
        },
        __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
        __TAURI_OS_PLUGIN_INTERNALS__: { os_type: os },
        __TAURI_INTERNALS__: {
          metadata: { currentWindow: { label: "recording_overlay" } },
          convertFileSrc: (path: string) => `/shots/${path}`,
          transformCallback: (callback: (event: unknown) => void) => {
            const id = nextId++;
            callbacks.set(id, callback);
            return id;
          },
          invoke: async (command: string, args: any) => {
            if (command === "plugin:event|listen") {
              const id = nextId++;
              listeners.set(id, args);
              // The native watcher reports the cursor outside the window
              // before the test points it at the bar. Linux has no watcher.
              if (args.event === "bar-pointer" && os !== "linux")
                callbacks.get(args.handler)?.({
                  id,
                  event: args.event,
                  payload: null,
                });
              return id;
            }
            calls.push([command, args]);
            const bar = (window as any).barTest;
            if (bar.fail.includes(command)) throw "Item unavailable";
            if (command.startsWith("plugin:")) return null;
            if (command === "get_app_settings")
              return {
                app_language: "en",
                theme: "light",
                selected_microphone: bar.microphone,
                overlay_position: position,
                bindings: {
                  push_to_talk: { id: "push_to_talk", current_binding: "fn" },
                },
              };
            if (command === "get_overlay_state")
              return {
                visible: false,
                presentation: 0,
                state: "",
                parked: true,
                bar: true,
              };
            if (command === "show_result_toast")
              (window as any).emitNative("show-overlay", {
                visible: true,
                presentation: ++bar.presentation,
                state: args.toast.kind,
                recovery:
                  args.toast.kind === "copy_failed" ? args.toast : undefined,
              });
            if (command === "set_selected_microphone")
              bar.microphone = args.deviceName;
            if (command === "get_available_microphones")
              return [
                { index: "default", name: "Default", is_default: true },
                ...microphones.map((name, index) => ({
                  index: String(index),
                  name,
                  is_default: false,
                })),
              ];
            if (command === "get_history_entries")
              return {
                entries: withDictations
                  ? [
                      entry(1, "raw", "Can we move the review to Thursday?"),
                      entry(2, "", null),
                      entry(
                        3,
                        "Thanks, I'll send the updated numbers by end of day, and we can walk through them on Thursday.",
                        null,
                      ),
                      entry(4, "Remind me to call the bank.", null),
                      entry(5, "Sounds good.", null),
                    ]
                  : [],
                has_more: false,
              };
            if (command === "get_voice_shortcuts")
              return withShortcuts
                ? [
                    {
                      id: "1",
                      abbreviation: "my address",
                      replacement: "1 Example Street, Sydney",
                      createdAt: "",
                      updatedAt: "",
                    },
                  ]
                : [];
            if (command === "get_clipboard_entries")
              return bar.copied.map((text: string, index: number) => ({
                // Clipboard ids can match dictation ids.
                id: String(index + 1),
                text,
                copiedAt: (now - 120 - index * 90) * 1000,
              }));
            return null;
          },
        },
      });
    },
    [
      shortcuts,
      position,
      os,
      clipboard,
      screenshots,
      microphones,
      dictations,
    ] as const,
  );
}

/** Opens the overlay page resting as the TalkMate Bar. */
async function mountBar(
  page: Page,
  options: Parameters<typeof mockBackend>[1] = {},
) {
  await mockBackend(page, options);
  await page.goto("/src/overlay/index.html");
}

const calls = (page: Page, command: string) =>
  page.evaluate(
    (command) =>
      (window as any).barTest.calls
        .filter(([name]: [string]) => name === command)
        .map(([, args]: [string, any]) => args),
    command,
  );
/** The emitted events named `event`, by their payloads. */
const emitted = async (page: Page, event: string) =>
  (await calls(page, "plugin:event|emit"))
    .filter((args) => args.event === event)
    .map((args) => args.payload);
/** The open bar's buttons, by name, left to right. */
const buttonNames = (page: Page) =>
  page
    .locator(".bar-row .bar-btn")
    .evaluateAll((buttons) =>
      buttons.map((button) => button.getAttribute("aria-label")),
    );
/** The cursor watcher reports the cursor over `target`'s center, or gone. */
const pointAt = async (page: Page, target: Locator | null) => {
  const box = target && (await target.boundingBox());
  const point = box && {
    x: Math.round(box.x + box.width / 2),
    y: Math.round(box.y + box.height / 2),
  };
  await page.evaluate(
    (point) => (window as any).emitNative("bar-pointer", point),
    point,
  );
  return point;
};

test(
  "the TalkMate Bar opens on hover, switches microphones and pastes shortcuts",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountBar(page);
    const bar = page.locator(".bar");
    await expect(page.locator(".bar-idle")).toBeVisible();
    await expect(bar).not.toHaveClass(/open/);
    // Drawn, so the backend can reveal its window.
    await expect
      .poll(async () => (await calls(page, "reveal_overlay")).length)
      .toBeGreaterThan(0);

    // The window grows before the bar opens.
    await pointAt(page, page.locator(".bar-idle"));
    await expect(bar).toHaveClass(/open/);
    expect(await calls(page, "set_bar_layout")).toEqual([{ layout: "open" }]);
    expect(await buttonNames(page)).toEqual([
      "Microphone",
      "Recent",
      "Shortcuts",
    ]);
    for (const name of ["Microphone", "Recent", "Shortcuts"]) {
      const button = page.getByRole("button", { name, exact: true });
      await expect
        .poll(async () => {
          await pointAt(page, button);
          return page.locator(".bar-hint").allTextContents();
        })
        .toEqual([name]);
    }

    // The microphone menu checks System Default and switches on a pick.
    await page.getByRole("button", { name: "Microphone" }).click();
    const micMenu = page.locator(".bar-menu-mic");
    await expect(micMenu).toHaveClass(/shown/);
    await expect(
      page.getByRole("menuitemradio", { name: "System Default" }),
    ).toHaveAttribute("aria-checked", "true");
    await page.getByRole("menuitemradio", { name: "AirPods Pro" }).click();
    await expect(micMenu).not.toHaveClass(/shown/);
    expect(await calls(page, "set_selected_microphone")).toEqual([
      { deviceName: "AirPods Pro" },
    ]);

    // A Shortcut, the phrase to say first, pastes where the user types.
    await page.getByRole("button", { name: "Shortcuts", exact: true }).click();
    await page
      .getByRole("menuitem", { name: "my address 1 Example Street, Sydney" })
      .click();
    expect(await calls(page, "insert_voice_shortcut")).toEqual([{ id: "1" }]);
    await expect(page.locator(".bar-menu-shortcuts")).not.toHaveClass(/shown/);

    // A pick stays checked when the menu opens again.
    await page.getByRole("button", { name: "Microphone" }).click();
    await expect(
      page.getByRole("menuitemradio", { name: "AirPods Pro" }),
    ).toHaveAttribute("aria-checked", "true");
    await page.getByRole("button", { name: "Microphone" }).click();
    await expect(micMenu).not.toHaveClass(/shown/);

    // A switch in Settings takes precedence without remounting the Bar.
    await page.evaluate(() => {
      (window as any).barTest.microphone = "MacBook Pro Microphone";
    });
    await page.getByRole("button", { name: "Microphone" }).click();
    await expect(
      page.getByRole("menuitemradio", { name: /MacBook/ }),
    ).toHaveAttribute("aria-checked", "true");
    await page.getByRole("button", { name: "Microphone" }).click();

    expect(await calls(page, "toggle_transcription")).toHaveLength(0);

    // Leaving closes it; the watcher has the say, since a click entered the
    // bar but no leave follows in the macOS panel. The window shrinks once
    // the closing transitions have run.
    await pointAt(page, null);
    await expect(bar).not.toHaveClass(/open/);
    await expect
      .poll(async () => (await calls(page, "set_bar_layout")).at(-1))
      .toEqual({ layout: "idle" });
  },
);

test(
  "without Shortcuts, the bar offers to add the first",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountBar(page, { shortcuts: false });
    await pointAt(page, page.locator(".bar-idle"));
    await page.getByRole("button", { name: "Shortcuts", exact: true }).click();
    await page.getByRole("menuitem", { name: "Add shortcut" }).click();
    expect(await calls(page, "open_new_voice_shortcut")).toHaveLength(1);
  },
);

test(
  "the middle of the resting pill opens over Recent without another mouse movement",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountBar(page);
    await pointAt(page, page.locator(".bar-idle"));
    await expect(page.locator(".bar-recent")).toHaveCSS("opacity", "1");
    await expect(page.locator(".bar-hint")).toHaveText("Recent");
    await expect(page.locator(".bar-recent")).toHaveAttribute("data-hover");
  },
);

test(
  "scrolling Recent previews the item that moves under the cursor",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountBar(page);
    await pointAt(page, page.locator(".bar-idle"));
    await page.getByRole("button", { name: "Recent", exact: true }).click();
    const menu = page.getByRole("menu");
    await expect(menu).toHaveCSS("transform", "none");
    await pointAt(page, menu.getByRole("menuitem").first());
    const preview = page.locator(".bar-preview.shown");
    await expect(preview).toHaveText("Can we move the review to Thursday?");
    await menu.locator(".bar-menu-scroll").evaluate((list) => {
      list.scrollTop =
        list.querySelector<HTMLElement>(".bar-menu-row")!.offsetHeight;
    });
    await expect(preview).toHaveText(COPIED[0]);
  },
);

test(
  "Recent updates incoming copies and deletions while the menu stays open",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountBar(page, { os: "windows", clipboard: [] });
    await pointAt(page, page.locator(".bar-idle"));
    await page.getByRole("button", { name: "Recent", exact: true }).click();
    const menu = page.getByRole("menu");
    const dictation = menu.getByText("Can we move the review to Thursday?");
    await expect(dictation).toBeVisible();
    const change = (copies: string[]) =>
      page.evaluate((copies) => {
        (window as any).barTest.copied = copies;
        (window as any).emitNative("clipboard-changed", null);
      }, copies);
    await change(["From iPad"]);
    await expect(menu.getByText("From iPad")).toBeVisible();
    await change([]);
    await expect(menu.getByText("From iPad")).toHaveCount(0);
    await expect(dictation).toBeVisible();
  },
);

test("Recent keeps clipboard and dictation actions separate even with matching ids", async ({
  page,
}) => {
  await mountBar(page);
  await pointAt(page, page.locator(".bar-idle"));
  await page.getByRole("button", { name: "Recent", exact: true }).click();
  const menu = page.getByRole("menu");
  const rows = menu.locator(".bar-menu-row");
  const dictation = rows.filter({ hasText: "Can we move" });
  const clipboard = rows.filter({ hasText: COPIED[0] });
  await dictation.getByRole("button", { name: "Delete" }).click();
  await expect(dictation).toHaveCount(0);
  await expect(clipboard).toHaveCount(1);
  expect(await emitted(page, "bar-delete")).toEqual([
    { kind: "dictation", id: "1", title: "Dictation deleted" },
  ]);
  await page.evaluate(() =>
    (window as any).emitNative("bar-delete-kept", { key: "dictation:1" }),
  );
  await expect(dictation).toHaveCount(1);
});

test("Recent can still show either source if the other is unavailable", async ({
  page,
}) => {
  await mountBar(page);
  await pointAt(page, page.locator(".bar-idle"));
  const button = page.getByRole("button", { name: "Recent", exact: true });
  for (const [unavailable, remaining] of [
    ["get_history_entries", "Clipboard"],
    ["get_clipboard_entries", "Dictation"],
  ]) {
    await page.evaluate((command) => {
      (window as any).barTest.fail = [command];
    }, unavailable);
    await button.click();
    const menu = page.getByRole("menu");
    await expect(menu.getByRole("img", { name: remaining })).toHaveCount(
      remaining === "Clipboard" ? 2 : 4,
    );
    await expect(menu.getByRole("menuitem")).toHaveCount(
      remaining === "Clipboard" ? 2 : 4,
    );
    await button.click();
  }
});

test(
  "Recent mixes both sources by time, previews full text and pastes the right dictation",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountBar(page);
    await pointAt(page, page.locator(".bar-idle"));
    await page.getByRole("button", { name: "Recent", exact: true }).click();
    await expect(page.locator(".bar-menu-recent")).toHaveClass(/shown/);
    expect((await calls(page, "set_bar_layout")).at(-1)).toEqual({
      layout: "recent",
    });

    // Dictation timestamps are seconds and clipboard timestamps milliseconds.
    // Empty transcripts are skipped and cleaned text wins.
    const rows = page.locator(".bar-menu-recent [role=menuitem]");
    await expect(rows.locator(".bar-menu-label")).toHaveText([
      "Can we move the review to Thursday?",
      COPIED[0],
      "Thanks, I'll send the updated numbers by end of day, and we can walk through them on Thursday.",
      COPIED[1],
      "Remind me to call the bank.",
      "Sounds good.",
    ]);
    expect(
      await rows
        .getByRole("img")
        .evaluateAll((icons) =>
          icons.map((icon) => icon.getAttribute("aria-label")),
        ),
    ).toEqual([
      "Dictation",
      "Clipboard",
      "Dictation",
      "Clipboard",
      "Dictation",
      "Dictation",
    ]);

    // Resting on a row shows all of it beside the menu, and highlights it.
    const preview = page.locator(".bar-menu-recent + .bar-preview");
    await pointAt(page, rows.nth(2));
    await expect(
      page.locator(".bar-menu-recent .bar-menu-row").nth(2),
    ).toHaveAttribute("data-hover");
    await expect(preview).toHaveClass(/shown/);
    await expect(preview).toHaveText(
      "Thanks, I'll send the updated numbers by end of day, and we can walk through them on Thursday.",
    );
    await pointAt(page, rows.nth(3));
    await expect(preview).toHaveText(COPIED[1]);
    // Into the preview, it stays; off both, it goes.
    await pointAt(page, preview);
    await page.waitForTimeout(300);
    await expect(preview).toHaveClass(/shown/);
    await pointAt(
      page,
      page.getByRole("button", { name: "Recent", exact: true }),
    );
    await expect(preview).not.toHaveClass(/shown/);

    await rows.nth(4).click();
    expect(await calls(page, "insert_history_entry")).toEqual([{ id: 4 }]);
    await expect(page.locator(".bar-menu-recent")).not.toHaveClass(/shown/);

    // Empty space in its window doesn't hold the bar open.
    await page.evaluate(() =>
      (window as any).emitNative("bar-pointer", { x: 4, y: 4 }),
    );
    await expect(page.locator(".bar")).not.toHaveClass(/open/);
    // Nor reopens it while that window is still shrinking.
    await page.waitForTimeout(400);
    await expect(page.locator(".bar")).not.toHaveClass(/open/);
  },
);

test(
  "a recent dictation with screenshots shows their count, previews them to drag, and pastes all on click",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountBar(page, { screenshots: true });
    await pointAt(page, page.locator(".bar-idle"));
    await page.getByRole("button", { name: "Recent", exact: true }).click();
    const rows = page.locator(".bar-menu-recent .bar-menu-row");
    const row = rows.filter({ hasText: "Remind me" });
    await expect(row.locator(".bar-menu-label")).toHaveText(
      "Remind me to call the bank.",
    );
    // The same height as a row without screenshots.
    const heights = await rows.evaluateAll((all) =>
      all.map((one) => (one as HTMLElement).offsetHeight),
    );
    expect(new Set(heights).size).toBe(1);
    await expect(row.locator(".bar-menu-shots")).toHaveText("2");
    await expect(row.locator(".bar-menu-shots")).toHaveAttribute(
      "aria-label",
      "2 screenshots",
    );

    await row.scrollIntoViewIfNeeded();
    await pointAt(page, row);
    const preview = page.locator(".bar-menu-recent + .bar-preview");
    await expect(preview).toHaveClass(/shown/);
    await expect(preview.locator(".bar-preview-shot")).toHaveCount(2);
    // Both fit.
    expect(
      await preview
        .locator(".bar-preview-shots")
        .evaluate((node) => node.scrollWidth <= node.clientWidth),
    ).toBe(true);
    const shot = (await preview
      .locator(".bar-preview-shot")
      .nth(1)
      .boundingBox())!;
    await page.mouse.move(shot.x + 10, shot.y + 10);
    await page.mouse.down();
    await page.mouse.move(shot.x + 30, shot.y + 20);
    await page.mouse.up();
    expect(await calls(page, "drag_screenshots")).toEqual([{ ids: ["s2"] }]);

    // A click pastes it all, the backend never sending it.
    await row.getByRole("menuitem").click();
    expect(await calls(page, "insert_history_entry")).toEqual([{ id: 4 }]);
  },
);

test(
  "a menu's text uses the whole row, and makes room for its buttons on hover",
  { tag: "@webkit" },
  async ({ page }) => {
    const clipboard = Array.from(
      { length: 7 },
      (_, index) => `Copied text ${index} that is much too long for one row`,
    );
    await mountBar(page, { clipboard });
    await pointAt(page, page.locator(".bar-idle"));
    await page.getByRole("button", { name: "Recent", exact: true }).click();
    const menu = page.locator(".bar-menu-recent");
    await expect(menu).toHaveClass(/shown/);
    const row = menu
      .locator(".bar-menu-row")
      .filter({ hasText: "Copied text 0" });
    const label = row.locator(".bar-menu-label");
    // Layout sizes, unaffected by the menu's opening scale.
    const width = () => label.evaluate((node) => node.offsetWidth);
    const rowWidth = await row.evaluate((node) => node.offsetWidth);
    // 30px for the source icon and its spacing, 8px on the other side.
    expect(await width()).toBe(rowWidth - 38);
    await pointAt(page, row);
    const copy = row.getByRole("button", { name: "Copy" });
    await expect
      .poll(async () => {
        const text = (await label.boundingBox())!;
        return text.x + text.width - (await copy.boundingBox())!.x;
      })
      .toBeLessThanOrEqual(0);

    // A longer list is cut inside a row and fades out, until its end.
    const list = menu.locator(".bar-menu-scroll");
    await expect(list).toHaveAttribute("data-more");
    expect(
      await list.evaluate(
        (node) =>
          node.clientHeight %
          node.querySelector<HTMLElement>(".bar-menu-row")!.offsetHeight,
      ),
    ).toBeGreaterThan(10);
    await list.evaluate((node) => node.scrollTo(0, node.scrollHeight));
    await expect(list).not.toHaveAttribute("data-more");
  },
);

test(
  "on Windows, a microphone shows its device's name, unless two inputs share it",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountBar(page, {
      os: "windows",
      microphones: [
        "Microphone (Realtek(R) Audio)",
        "Microphone (Dock)",
        "Line In (Dock)",
        "Shure MV7+",
      ],
    });
    await pointAt(page, page.locator(".bar-idle"));
    await page.getByRole("button", { name: "Microphone" }).click();
    await expect(page.getByRole("menuitemradio")).toHaveText([
      "System Default",
      "Realtek(R) Audio",
      "Microphone (Dock)",
      "Line In (Dock)",
      "Shure MV7+",
    ]);
    await page.getByRole("menuitemradio", { name: "Realtek(R) Audio" }).click();
    expect(await calls(page, "set_selected_microphone")).toEqual([
      { deviceName: "Microphone (Realtek(R) Audio)" },
    ]);
  },
);

async function hoverLinuxBar(page: Page) {
  await mountBar(page, { os: "linux" });
  const bar = page.locator(".bar");
  // Chromium can place the cursor inside the full-window bar on first paint.
  // Wait for that paint before simulating a leave and a fresh hover.
  await expect
    .poll(async () => (await calls(page, "reveal_overlay")).length)
    .toBeGreaterThan(0);
  await bar.dispatchEvent("pointerout");
  await expect(bar).not.toHaveClass(/open/);
  await page.locator(".bar-zone").hover();
  await expect(bar).toHaveClass(/open/);
  return bar;
}

test(
  "without a cursor watcher, the page's own hover opens the bar",
  { tag: "@webkit" },
  async ({ page }) => {
    const bar = await hoverLinuxBar(page);
    await bar.dispatchEvent("pointerout");
    await expect(bar).not.toHaveClass(/open/);
  },
);

test("hiding and showing the bar dismisses its menu and restores the resting pill", async ({
  page,
}) => {
  await mountBar(page);
  const idle = page.locator(".bar-idle");
  await pointAt(page, idle);
  await page.getByRole("button", { name: "Recent", exact: true }).click();
  await expect(page.getByRole("menuitem").first()).toBeVisible();
  await page.evaluate(() =>
    (window as any).emitNative("overlay-parked", [1, false]),
  );
  await expect(page.locator(".bar")).toHaveCount(0);
  await pointAt(page, null);
  await page.evaluate(() => {
    (window as any).emitNative("overlay-parked", [2, true]);
    (window as any).emitNative("overlay-parked", [1, false]);
  });
  await expect(idle).toBeVisible();
  await expect(page.locator(".bar")).not.toHaveClass(/open/);
  await expect(page.getByRole("menu")).toHaveCount(0);
  await pointAt(page, idle);
  await page.getByRole("button", { name: "Recent", exact: true }).click();
  await expect(page.getByRole("menuitem")).toHaveCount(6);
});

test("a dictation takes the bar's place", async ({ page }) => {
  await mountBar(page);
  await expect(page.locator(".bar-idle")).toBeVisible();
  await page.evaluate(() =>
    (window as any).emitNative("show-overlay", {
      visible: true,
      presentation: 1,
      state: "recording",
    }),
  );
  await expect(page.locator(".bar")).toHaveCount(0);
  await expect(page.locator(".cap")).toBeVisible();

  // The window finished parking before the webview received the earlier hide.
  await page.evaluate(() => {
    (window as any).emitNative("overlay-parked", [3, true]);
    (window as any).emitNative("hide-overlay", 2);
  });
  await expect(page.locator(".bar-idle")).toBeVisible();
  await expect(page.locator(".cap")).toHaveCount(0);
});

for (const position of ["bottom", "top", "left", "right"]) {
  test(
    `the bar at the ${position} centers Recent and points each menu at its button`,
    { tag: "@webkit" },
    async ({ page }) => {
      const vertical = position === "left" || position === "right";
      await page.setViewportSize(
        vertical ? { width: 560, height: 360 } : { width: 786, height: 300 },
      );
      await mountBar(page, { position });
      const idle = page.locator(".bar-idle");
      await expect(idle).toHaveCSS("width", vertical ? "8px" : "40px");
      await pointAt(page, idle);
      const row = page.locator(".bar-row");
      await expect(row).toHaveCSS(vertical ? "height" : "width", "96px");
      for (const [index, name] of [
        "Microphone",
        "Recent",
        "Shortcuts",
      ].entries()) {
        const button = page.getByRole("button", { name, exact: true });
        await button.click();
        await expect(button).toHaveAttribute("aria-expanded", "true");
        const menu = page.getByRole("menu");
        await expect(menu).toHaveCSS("transform", "none");
        const center = await button.evaluate((el, vertical) => {
          const r = el.getBoundingClientRect();
          return vertical ? r.y + r.height / 2 : r.x + r.width / 2;
        }, vertical);
        expect(center).toBeCloseTo(
          (vertical ? 180 : 393) + (index - 1) * 34,
          0,
        );
        const geometry = await menu.evaluate((el, vertical) => {
          const r = el.getBoundingClientRect();
          const tail = getComputedStyle(el, "::after");
          return {
            x: r.x,
            y: r.y,
            right: r.right,
            bottom: r.bottom,
            point:
              (vertical
                ? r.y + parseFloat(tail.top)
                : r.x + parseFloat(tail.left)) + 1,
          };
        }, vertical);
        expect(geometry.point).toBeCloseTo(center, 0);
        if (position === "bottom") expect(geometry.bottom).toBe(252);
        if (position === "top") expect(geometry.y).toBe(48);
        if (position === "left") expect(geometry.x).toBe(48);
        if (position === "right") expect(geometry.right).toBe(512);
      }
    },
  );
}

test(
  "Recent pastes, copies and deletes clipboard entries with Undo",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountBar(page);
    await pointAt(page, page.locator(".bar-idle"));
    await page.getByRole("button", { name: "Recent", exact: true }).click();
    const menu = page.locator(".bar-menu-recent");
    await expect(menu).toHaveClass(/shown/);
    expect((await calls(page, "set_bar_layout")).at(-1)).toEqual({
      layout: "recent",
    });

    const rows = menu.locator(".bar-menu-row").filter({
      has: page.getByRole("img", { name: "Clipboard" }),
    });
    await expect(rows).toHaveCount(2);
    await expect(rows.nth(0).locator(".bar-menu-label")).toHaveText(COPIED[0]);
    await expect(rows.nth(0).locator(".bar-menu-detail")).toHaveText(
      "2 min. ago",
    );

    // Delete hides the row and asks the toast window; its Undo shows it again.
    // The row that slides under the cursor takes the hover. WebKit can
    // scroll the list when the button gets focus.
    const remove = rows.nth(1).getByRole("button", { name: "Delete" });
    const point = (await pointAt(page, remove))!;
    await remove.click();
    await expect(rows).toHaveCount(1);
    await expect
      .poll(() =>
        page.evaluate(({ x, y }) => {
          const row = document.elementFromPoint(x, y)?.closest(".bar-menu-row");
          return (
            !!row &&
            row ===
              document
                .querySelector(".bar-menu [data-hover]")
                ?.closest(".bar-menu-row")
          );
        }, point),
      )
      .toBe(true);
    expect(await emitted(page, "bar-delete")).toEqual([
      { kind: "clipboard", id: "2", title: "Deleted from Clipboard" },
    ]);
    await page.evaluate(() =>
      (window as any).emitNative("bar-delete-kept", { key: "clipboard:2" }),
    );
    await expect(rows).toHaveCount(2);

    // A click pastes it where the user is typing.
    await rows.nth(0).getByRole("menuitem").click();
    expect(await calls(page, "insert_clipboard_entry")).toEqual([{ id: "1" }]);
    await expect(menu).not.toHaveClass(/shown/);
  },
);

test(
  "Recent shows an empty state when neither source has entries",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountBar(page, { clipboard: [], dictations: false });
    await pointAt(page, page.locator(".bar-idle"));
    await page.getByRole("button", { name: "Recent", exact: true }).click();
    await expect(page.locator(".bar-menu-recent")).toContainText(
      "Nothing recent yet",
    );
  },
);

test(
  "Linux keeps the three buttons and only loads dictations in Recent",
  { tag: "@webkit" },
  async ({ page }) => {
    await hoverLinuxBar(page);
    expect(await buttonNames(page)).toEqual([
      "Microphone",
      "Recent",
      "Shortcuts",
    ]);
    await page.getByRole("button", { name: "Recent", exact: true }).click();
    await expect(page.getByRole("menuitem")).toHaveCount(4);
    expect(await calls(page, "get_clipboard_entries")).toEqual([]);
  },
);

test("unavailable Bar entries report failed pastes and leave the menu open", async ({
  page,
}) => {
  await mountBar(page, { clipboard: ["Clip"] });
  await expect(page.locator(".bar-idle")).toBeVisible();
  await pointAt(page, page.locator(".bar-idle"));
  await page.evaluate(() => {
    (window as any).barTest.fail = [
      "insert_history_entry",
      "insert_clipboard_entry",
      "insert_voice_shortcut",
    ];
  });
  let failures = 0;
  for (const name of ["Recent", "Clipboard", "Shortcuts"]) {
    // Once the first dictation is removed, the clipboard row is first.
    if (name !== "Clipboard")
      await page.getByRole("button", { name, exact: true }).click();
    const menu = page.getByRole("menu");
    await menu.getByRole("menuitem").first().click();
    failures++;
    await expect
      .poll(() => emitted(page, "bar-paste-failed"))
      .toHaveLength(failures);
    await expect(menu).toBeVisible();
    if (name === "Recent") {
      await page.evaluate(() =>
        (window as any).emitNative("history-update-payload", {
          action: "deleted",
          id: 1,
        }),
      );
      await expect(menu.getByText(/move the review/)).toHaveCount(0);
      await expect(menu.getByRole("menuitem").first()).toContainText("Clip");
    } else if (name === "Shortcuts") {
      await page.evaluate(() =>
        (window as any).emitNative("voice-shortcut-removed", "1"),
      );
      await expect(menu.getByText("my address")).toHaveCount(0);
    }
  }
});

test("Copy in a Bar menu closes it, and a toast says how it went", async ({
  page,
}) => {
  await mountBar(page, { clipboard: COPIED });
  const toast = page.locator(".confirm-toast");
  const copyFirst = async (menu: string) => {
    await expect(page.locator(".bar-idle")).toBeVisible();
    await pointAt(page, page.locator(".bar-idle"));
    await page.getByRole("button", { name: menu, exact: true }).click();
    await page
      .getByRole("menu")
      .getByRole("button", { name: "Copy" })
      .first()
      .click();
  };
  await copyFirst("Recent");
  await expect(toast).toHaveText("Copied");
  await expect(page.locator(".bar, .bar-menu")).toHaveCount(0);
  // The toast goes by itself, and the bar rests in its place again.
  await expect
    .poll(() => calls(page, "dismiss_overlay_presentation"))
    .toHaveLength(1);
  await page.evaluate(() => {
    const { barTest, emitNative } = window as any;
    emitNative("hide-overlay", ++barTest.presentation);
    emitNative("overlay-parked", [barTest.presentation, true]);
    barTest.fail = ["plugin:clipboard-manager|write_text"];
  });

  await copyFirst("Shortcuts");
  await expect(toast).toContainText("Something went wrong");
  await expect(page.locator(".bar, .bar-menu")).toHaveCount(0);
  await page.evaluate(() => ((window as any).barTest.fail = []));
  await toast.getByRole("button", { name: "Try again" }).click();
  await expect(toast).toHaveText("Copied");
  const texts = (await calls(page, "plugin:clipboard-manager|write_text")).map(
    (args) => args.text,
  );
  expect(new Set(texts.slice(1)).size).toBe(1);
  expect(texts.length).toBe(5);
});

test("the toast window explains a failed Bar paste", async ({ page }) => {
  await mockBackend(page);
  await page.goto("/src/overlay/toast.html");
  await page.evaluate(() =>
    (window as any).emitNative("bar-paste-failed", null),
  );
  await expect(
    page.getByLabel("Notifications").getByText("Failed to Paste Text"),
  ).toBeVisible();
});

test("the toast window deletes for real once Undo's time is over", async ({
  page,
}) => {
  // Only advance the fade and Undo timers when the test asks.
  await page.clock.install({ time: new Date("2026-01-01T11:59:00Z") });
  await page.clock.pauseAt(new Date("2026-01-01T12:00:00Z"));
  await mockBackend(page);
  await page.goto("/src/overlay/toast.html");
  const deleteItem = (id: string) =>
    page.evaluate(
      (id) =>
        (window as any).emitNative("bar-delete", {
          kind: "clipboard",
          id,
          title: "Deleted from Clipboard",
        }),
      id,
    );

  // Undo: nothing is deleted, the bar shows the row again, and the window
  // hides once the toast has gone.
  await deleteItem("c1");
  const undo = page.getByRole("button", { name: "Undo" });
  await expect(undo).toBeVisible();
  expect(await calls(page, "set_bar_toast_shown")).toEqual([{ shown: true }]);
  await undo.click();
  expect(await emitted(page, "bar-delete-kept")).toEqual([
    { key: "clipboard:c1" },
  ]);
  await page.clock.runFor(500);
  expect((await calls(page, "set_bar_toast_shown")).at(-1)).toEqual({
    shown: false,
  });

  // Without Undo, it is deleted after six seconds.
  await deleteItem("c2");
  await expect(undo).toBeVisible();
  await page.clock.runFor(7000);
  await expect
    .poll(() => calls(page, "delete_clipboard_entry"))
    .toEqual([{ id: "c2" }]);
  await expect(undo).toHaveCount(0);
  expect(await emitted(page, "bar-delete-kept")).toHaveLength(1);
});
