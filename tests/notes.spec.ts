import { initWithEvents } from "./nativeEvents";
import { reactBoot } from "./reactBoot";
import { test, expect, type Page } from "@playwright/test";

// An in-memory notes backend behind the Tauri IPC bridge, with event emit.
// A command named in `native.held` waits in `native.waiting` until a test
// answers it or fails it, as a slow or failing disk would.
async function mockNative(page: Page, overlay: boolean, os = "macos") {
  await initWithEvents(page, { overlay, os }, (events, { overlay, os }) => {
    let presentation = 0;
    const emit = (event: string, payload: unknown) => {
      if (event === "show-overlay")
        payload = { ...(payload as object), presentation: ++presentation };
      if (event === "hide-overlay") payload = ++presentation;
      events.emit(event, payload);
    };
    const stamp = () => new Date().toISOString();
    const native = {
      calls: [] as { command: string; args: any }[],
      failCopies: 0,
      notes: [
        {
          id: "1",
          html: "<p>Groceries</p><p>Milk and eggs</p>",
          createdAt: stamp(),
          updatedAt: stamp(),
        },
      ],
      emit,
      held: [] as string[],
      waiting: [] as {
        command: string;
        answer: () => void;
        fail: (error: string) => void;
      }[],
    };
    // Like the real bridge, every answer is a copy.
    const answer = (command: string, args: any) => {
      if (command === "plugin:event|listen") return events.listen(args);
      if (command === "get_app_settings")
        return { app_language: "en", theme: "light" };
      if (command === "get_overlay_state")
        return {
          visible: false,
          presentation,
          state: "recording",
          latched: false,
        };
      if (command === "cancel_operation") emit("hide-overlay", null);
      if (command === "dismiss_overlay_presentation")
        emit("hide-overlay", null);
      if (command === "show_result_toast")
        emit("show-overlay", {
          visible: true,
          ...events.resultToast(args.toast),
        });
      if (command === "get_notes")
        return native.notes.map((note) => ({ ...note }));
      if (command === "get_note_screenshots")
        return args.id === "with-image"
          ? [{ id: "picture", number: 1, path: "picture.png" }]
          : [];
      if (command === "create_note" || command === "save_dictation_to_notes") {
        const note = {
          id: String(100 + native.notes.length),
          html: args.html ?? `<p>${args.text}</p>`,
          createdAt: stamp(),
          updatedAt: stamp(),
        };
        native.notes.unshift(note);
        return { ...note };
      }
      if (command === "get_note_versions")
        return [
          { html: "<p>Original</p>", kind: "created", savedAt: stamp() },
          { html: native.notes[0].html, kind: "edited", savedAt: stamp() },
        ];
      if (command === "update_note" || command === "restore_note_version") {
        const note = native.notes.find((n) => n.id === args.id)!;
        note.html = args.version?.html ?? args.html;
        note.updatedAt = stamp();
        return { ...note };
      }
      return null;
    };
    Object.assign(window, {
      native,
      __TAURI_OS_PLUGIN_INTERNALS__: { os_type: os },
      __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
      __TAURI_INTERNALS__: {
        convertFileSrc: () =>
          "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
        metadata: {
          currentWindow: { label: overlay ? "recording_overlay" : "main" },
        },
        transformCallback: events.transformCallback,
        async invoke(command: string, args: any) {
          native.calls.push({ command, args });
          if (
            command === "plugin:clipboard-manager|write_text" &&
            native.failCopies > 0
          ) {
            native.failCopies--;
            throw new Error("Clipboard busy");
          }
          if (!native.held.includes(command)) return answer(command, args);
          return new Promise((resolve, reject) =>
            native.waiting.push({
              command,
              answer: () => resolve(answer(command, args)),
              fail: reject,
            }),
          );
        },
      },
    });
  });
}

const callsTo = (page: Page, command: string) =>
  page.evaluate(
    (command) =>
      (window as any).native.calls.filter(
        (call: { command: string }) => call.command === command,
      ),
    command,
  );

async function mountFallback(page: Page, os = "macos") {
  await mockNative(page, true, os);
  await page.setViewportSize({ width: 500, height: 232 });
  await page.goto("/src/overlay/index.html");
  // The overlay reads its state once all its listeners are on; an event sent
  // sooner is lost.
  await expect
    .poll(() => callsTo(page, "get_overlay_state"))
    .not.toHaveLength(0);
  // The native shortcuts become available after the modal renders.
  const show = async (text: string) => {
    const arms = await callsTo(page, "arm_copy_fallback_shortcuts");
    await page.evaluate((text) => {
      const { native } = window as any;
      native.emit("show-overlay", {
        visible: true,
        recovery: { kind: "copy_fallback", text, screenshots: [] },
      });
    }, text);
    await expect
      .poll(() => callsTo(page, "arm_copy_fallback_shortcuts"))
      .toHaveLength(arms.length + 1);
    await expect(page.getByRole("button", { name: "Copy" })).toBeVisible();
  };

  return show;
}

test("the fallback only copies on an explicit click or copy shortcut", async ({
  page,
}) => {
  const show = await mountFallback(page);
  const writes = () => callsTo(page, "plugin:clipboard-manager|write_text");
  await show("Dismissed");
  await page.evaluate(() => (window as any).native.emit("hide-overlay", null));
  await expect(page.locator(".fallback-card")).toHaveCount(0);
  expect(await writes()).toHaveLength(0);

  await show("From shortcut");
  await page.evaluate(() =>
    (window as any).native.emit("copy-fallback-copy", null),
  );
  // The modal goes at once. A toast in its place says so for a moment.
  const toast = page.locator(".confirm-toast");
  await expect(toast).toHaveText("Copied");
  await expect(page.locator(".fallback-card")).toHaveCount(0);
  await expect(toast).toHaveCount(0);
  await show("From button");
  await page.getByRole("button", { name: "Copy", exact: true }).click();
  await expect(toast).toHaveText("Copied");
  await expect(page.locator(".fallback-card")).toHaveCount(0);
  expect((await writes()).map((call: any) => call.args.text)).toEqual([
    "From shortcut",
    "From button",
  ]);
});

test("a copy that keeps failing keeps the text for Try again", async ({
  page,
}) => {
  const show = await mountFallback(page);
  await show("Try copying again");
  await page.evaluate(() => {
    const { native } = window as any;
    native.failCopies = 6;
    native.emit("copy-fallback-copy", null);
  });
  const toast = page.locator(".confirm-toast");
  await expect(toast).toContainText("Something went wrong");
  await expect(page.locator(".fallback-card")).toHaveCount(0);
  // Escape can close it, and no countdown does.
  await expect
    .poll(() => callsTo(page, "arm_failure_toast_shortcut"))
    .toHaveLength(1);
  const retry = toast.getByRole("button", { name: "Try again" });
  await retry.click();
  await expect(retry).toBeDisabled();
  await expect(retry).toBeEnabled();
  await retry.click();
  await expect(toast).toHaveText("Copied");
  const writes = await callsTo(page, "plugin:clipboard-manager|write_text");
  expect(writes).toHaveLength(7);
  expect(writes.at(-1).args.text).toBe("Try copying again");
});

for (const os of ["macos", "linux"])
  test(`a failed copy ${os === "linux" ? "goes by itself" : "waits"} on ${os}`, async ({
    page,
  }) => {
    await page.clock.install();
    const show = await mountFallback(page, os);
    await show("Clipboard is busy");
    await page.evaluate(() => {
      const { native } = window as any;
      native.failCopies = 3;
      native.emit("copy-fallback-copy", null);
    });
    await page.clock.runFor(1000);
    const toast = page.locator(".confirm-toast");
    await expect(toast).toContainText("Something went wrong");
    // Escape does not reach the toast on Linux.
    await page.clock.runFor(20_000);
    await expect(toast).toHaveCount(os === "linux" ? 0 : 1);
  });

test("the Copy Fallback Modal has Copy alone; its save shortcut saves to Notes", async ({
  page,
}) => {
  const show = await mountFallback(page);
  await show("Call Priya at noon");
  const card = page.locator(".fallback-card");
  // The mark, the title, the close button with its countdown, the text and Copy.
  await expect(card.getByRole("button")).toHaveCount(2);
  await expect(card.locator(".fb-ring")).toBeVisible();
  await expect(card.locator(".fb-msg")).toHaveText("Couldn't paste here");
  await expect(card.getByRole("button", { name: "Save to Notes" })).toHaveCount(
    0,
  );
  await expect(card).toHaveAttribute("aria-keyshortcuts", "Meta+S");

  await page.evaluate(() =>
    (window as any).native.emit("copy-fallback-save", null),
  );
  // The modal goes, and a toast in its place says it was saved.
  await expect(page.locator(".confirm-toast")).toHaveText("Saved to Notes");
  await expect(card).toHaveCount(0);
  expect(
    (await callsTo(page, "save_dictation_to_notes")).map(
      (call: any) => call.args.text,
    ),
  ).toEqual(["Call Priya at noon"]);
});

test("a failed save keeps the fallback open, and says so", async ({ page }) => {
  const show = await mountFallback(page);
  await show("Book the venue");
  await page.evaluate(() => {
    const { native } = window as any;
    native.held.push("save_dictation_to_notes");
    native.emit("copy-fallback-save", null);
  });
  await expect
    .poll(() => page.evaluate(() => (window as any).native.waiting.length))
    .toBe(1);
  await page.evaluate(() =>
    (window as any).native.waiting.shift().fail("The disk is full"),
  );
  await expect
    .poll(async () =>
      (await callsTo(page, "plugin:event|emit")).map((call: any) => call.args),
    )
    .toEqual([expect.objectContaining({ event: "save-to-notes-failed" })]);
  await expect(page.locator(".fallback-card")).toBeVisible();
  await expect(page.getByRole("button", { name: "Copy" })).toBeVisible();
});

test("the toast window says when the save shortcut failed", async ({
  page,
}) => {
  await mockNative(page, false);
  await page.goto("/src/overlay/toast.html");
  await expect
    .poll(() => callsTo(page, "plugin:event|listen"))
    .not.toHaveLength(0);
  await page.evaluate(() =>
    (window as any).native.emit("save-to-notes-failed", null),
  );
  await expect(
    page.getByLabel("Notifications").getByText("Couldn't save"),
  ).toBeVisible();
});

async function mountNotes(
  page: Page,
  more: { id: string; html: string }[] = [],
) {
  await mockNative(page, false);
  await page.addInitScript((more) => {
    const stamp = new Date().toISOString();
    for (const note of more)
      (window as any).native.notes.push({
        ...note,
        createdAt: stamp,
        updatedAt: stamp,
      });
  }, more);
  await page.route("**/notes-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html data-theme="light"><body><div id="root"></div><script type="module">
      ${reactBoot}
      const { NotesScreen } = await import('/src/components/notes/NotesScreen.tsx');
      const { AppToaster } = await import('/src/components/AppToaster.tsx');
      const root = ReactDOM.createRoot(document.getElementById('root'));
      window.showNotes = visible => root.render(
        React.createElement('div', { style: { height: '600px' } }, [visible && React.createElement(NotesScreen, { key: 'screen' }), React.createElement(AppToaster, { key: 'toaster' })]));
      window.showNotes(true);
    </script></body></html>`,
    }),
  );
  await page.goto("/notes-test");
}

test("imported notes keep formatting but discard active content", async ({
  page,
}) => {
  await mountNotes(page, [
    {
      id: "import",
      html: '<h1>Imported note</h1><p><strong>Keep this</strong><a href="javascript:window.ran=1">link</a><img src="missing" onerror="window.ran=1"></p><script>window.ran=1</script>',
    },
  ]);
  await page.getByText("Imported note", { exact: true }).click();
  const editor = page.locator(".ProseMirror");
  await expect(editor.locator("strong")).toHaveText("Keep this");
  await expect(editor.locator("script, img, [onerror], a[href]")).toHaveCount(
    0,
  );
  expect(await page.evaluate(() => "ran" in window)).toBe(false);
});

test(
  "a new note is created once on first text, then edited in place",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountNotes(page);
    await expect(page.getByText("Milk and eggs")).toBeVisible();

    await page.getByRole("button", { name: "New note" }).click();
    const editor = page.locator(".ProseMirror");
    await expect(editor).toBeFocused();
    await page.keyboard.type("Pack for the trip");
    await expect.poll(() => callsTo(page, "create_note")).toHaveLength(1);
    await page.keyboard.type(" on Friday");
    await expect
      .poll(async () =>
        (await callsTo(page, "update_note")).map((call: any) => call.args.html),
      )
      .toContain("<p>Pack for the trip on Friday</p>");
    expect(await callsTo(page, "create_note")).toHaveLength(1);

    await page.getByRole("button", { name: "All notes" }).click();
    await expect(page.getByText("Pack for the trip on Friday")).toBeVisible();
  },
);

test(
  "a promo starter opens a new note with its title, saved with the first text",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountNotes(page);
    await page.getByRole("button", { name: "Meeting", exact: true }).click();
    await expect(page.locator(".ProseMirror h1")).toHaveText("Meeting");
    await expect(page.locator(".ProseMirror")).toBeFocused();
    expect(await callsTo(page, "create_note")).toHaveLength(0);
    await page.keyboard.type("Budget");
    await expect
      .poll(async () =>
        (await callsTo(page, "create_note")).map((call: any) => call.args.html),
      )
      .toEqual(["<h1>Meeting</h1><p>Budget</p>"]);
  },
);

test(
  "the formatting bar applies and reflects marks",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountNotes(page);
    await page.getByRole("button", { name: "Edit" }).click();
    await page.getByRole("button", { name: "Formatting" }).click();
    const bold = page.getByRole("button", { name: "Bold" });
    // The editor takes focus a frame after it opens; keys sent sooner miss it.
    await expect(page.locator(".ProseMirror")).toBeFocused();
    await page.keyboard.press("ControlOrMeta+a");
    await bold.click();
    await expect(bold).toHaveAttribute("aria-pressed", "true");
    await expect(page.locator(".ProseMirror strong")).toHaveCount(2);
    await expect
      .poll(async () =>
        (await callsTo(page, "update_note")).map((call: any) => call.args.html),
      )
      .toContain(
        "<p><strong>Groceries</strong></p><p><strong>Milk and eggs</strong></p>",
      );
  },
);

test(
  "editing note text keeps screenshot attachments out of the editor and in the copy",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountNotes(page, [
      { id: "with-image", html: "<p>Checkout [image 1]</p>" },
    ]);
    await page.getByText("Checkout [image 1]").click();
    const screenshot = page.getByRole("img", { name: "Screenshot 1" });
    await expect(screenshot).toBeVisible();
    await expect(page.locator(".ProseMirror")).toBeFocused();
    await page.keyboard.type(" needs fixing");
    await expect.poll(() => callsTo(page, "update_note")).toHaveLength(1);
    const [update] = await callsTo(page, "update_note");
    expect(update.args.html).toBe("<p>Checkout [image 1] needs fixing</p>");
    await page.getByRole("button", { name: "Copy", exact: true }).click();
    await expect
      .poll(() => callsTo(page, "plugin:clipboard-manager|write_html"))
      .toHaveLength(1);
    const [copy] = await callsTo(page, "plugin:clipboard-manager|write_html");
    expect(copy.args.html).toContain('src="data:image/png;base64,');
    expect(copy.args.altText).toContain("needs fixing");
    await page.getByRole("button", { name: "All notes" }).click();
    await page.getByText("Checkout [image 1] needs fixing").click();
    await expect(screenshot).toBeVisible();
  },
);

test(
  "switching notes right after typing keeps the typed text",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountNotes(page);
    // Clicking anywhere on a row opens the note.
    await page.getByText("Milk and eggs").click();
    await expect(page.locator(".ProseMirror")).toBeFocused();
    await page.keyboard.type(" and bread");
    // Leave before the typing pause saves, then come straight back.
    await page.getByRole("button", { name: "All notes" }).click();
    await page.getByText("Groceries").click();
    await expect(page.locator(".ProseMirror")).toContainText(
      "Milk and eggs and bread",
    );
  },
);

test("a row's delete button removes the note at once, with Undo", async ({
  page,
}) => {
  await page.clock.install();
  await mountNotes(page);
  await page.getByRole("button", { name: "Delete", exact: true }).click();
  // Gone from the list at once, and not yet deleted: Undo shows it again.
  await expect(page.getByText("Groceries", { exact: true })).toBeHidden();
  await expect(
    page.getByLabel("Notifications").getByText("Deleted “Groceries”"),
  ).toBeVisible();
  expect(await callsTo(page, "delete_note")).toHaveLength(0);
  const undo = page.getByRole("button", { name: "Undo" });
  await undo.click();
  await expect(page.getByText("Groceries", { exact: true })).toBeVisible();

  // Without Undo the note is deleted when the toast ends.
  await page.getByRole("button", { name: "Delete", exact: true }).click();
  await expect(page.getByText("Groceries", { exact: true })).toBeHidden();
  await page.clock.fastForward(6000);
  await expect
    .poll(async () =>
      (await callsTo(page, "delete_note")).map((call: any) => call.args.id),
    )
    .toEqual(["1"]);
  await expect(page.getByText("Groceries", { exact: true })).toBeHidden();
  // Deleting from the list does not open the note.
  await expect(page.locator(".ProseMirror")).toHaveCount(0);
});

/** Makes later calls to these commands wait for `settle`. */
const hold = (page: Page, ...commands: string[]) =>
  page.evaluate(
    (commands) => (window as any).native.held.push(...commands),
    commands,
  );

/** How many calls to `command` wait for their answer. */
const waitingFor = (page: Page, command: string) =>
  page.evaluate(
    (command) =>
      (window as any).native.waiting.filter(
        (call: { command: string }) => call.command === command,
      ).length,
    command,
  );

/** Answers the oldest waiting call to `command`, or fails it with `error`. */
async function settle(page: Page, command: string, error?: string) {
  await expect.poll(() => waitingFor(page, command)).toBeGreaterThan(0);
  await page.evaluate(
    ([command, error]) => {
      const { waiting } = (window as any).native;
      const index = waiting.findIndex(
        (call: { command: string }) => call.command === command,
      );
      const [call] = waiting.splice(index, 1);
      if (error) call.fail(error);
      else call.answer();
    },
    [command, error] as const,
  );
}

const htmlsSent = async (page: Page, command: string) =>
  (await callsTo(page, command)).map((call: any) => call.args.html);

const storedHtml = (page: Page, id: string) =>
  page.evaluate(
    (id) =>
      (window as any).native.notes.find(
        (note: { id: string }) => note.id === id,
      )?.html,
    id,
  );

const BREAD = "<p>Groceries</p><p>Milk and eggs and bread</p>";

test(
  "a synced deletion leaves local typing available without retrying the deleted note",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountNotes(page);
    await hold(page, "update_note");
    await page.getByText("Milk and eggs").click();
    await expect(page.locator(".ProseMirror")).toBeFocused();
    await page.keyboard.type(" and bread");
    await expect.poll(() => waitingFor(page, "update_note")).toBe(1);
    await page.evaluate(() => {
      const { native } = window as any;
      native.notes = [];
      native.emit("notes-changed");
    });
    await expect(page.locator(".ProseMirror")).toHaveCount(0);
    await settle(page, "update_note", "That note no longer exists.");
    await page.getByText("Milk and eggs and bread").click();
    await expect(page.locator(".ProseMirror")).toContainText("and bread");
    await expect(page.getByText("Couldn't save this note")).toHaveCount(0);
    expect(await callsTo(page, "create_note")).toHaveLength(0);
    expect(await callsTo(page, "update_note")).toHaveLength(1);
  },
);

test(
  "a failed save stops offering retry when deletion finishes off the Notes page",
  { tag: "@webkit" },
  async ({ page }) => {
    await page.clock.install();
    await mountNotes(page);
    await hold(page, "update_note");
    await page.getByText("Milk and eggs").click();
    await expect(page.locator(".ProseMirror")).toBeFocused();
    await page.keyboard.type(" and bread");
    await page.getByRole("button", { name: "All notes" }).click();
    await settle(page, "update_note", "Disk full");
    const retry = page.getByRole("button", { name: "Try again" });
    await expect(retry).toBeVisible();
    await page.getByRole("button", { name: "Delete", exact: true }).click();
    await expect(page.getByRole("button", { name: "Undo" })).toBeVisible();
    await page.evaluate(() => (window as any).showNotes(false));
    await expect(page.getByRole("heading", { name: "Notes" })).toHaveCount(0);
    await expect(retry).toBeVisible();
    await page.clock.fastForward(6000);
    await expect.poll(() => callsTo(page, "delete_note")).toHaveLength(1);
    await expect(retry).toBeHidden();
  },
);

test(
  "leaving a note while its save is slow opens the next one at once, and its text comes back",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountNotes(page, [
      { id: "2", html: "<p>Packing</p><p>Passport</p>" },
    ]);
    await hold(page, "update_note");
    await page.getByText("Milk and eggs").click();
    const editor = page.locator(".ProseMirror");
    await expect(editor).toBeFocused();
    await page.keyboard.type(" and bread");
    await expect.poll(() => waitingFor(page, "update_note")).toBe(1);
    // Typed while that write is still running.
    await page.keyboard.type(" and jam");

    const sidebar = page.locator("aside");
    await sidebar.getByText("Packing").click();
    await expect(editor).toContainText("Passport");
    await sidebar.getByText("Groceries").click();
    await expect(editor).toContainText("Milk and eggs and bread and jam");
    // The next write waits for the one that runs.
    expect(await htmlsSent(page, "update_note")).toEqual([BREAD]);

    await settle(page, "update_note");
    await settle(page, "update_note");
    const jam = "<p>Groceries</p><p>Milk and eggs and bread and jam</p>";
    await expect.poll(() => storedHtml(page, "1")).toBe(jam);
    expect(await htmlsSent(page, "update_note")).toEqual([BREAD, jam]);
    await expect(editor).toContainText("Milk and eggs and bread and jam");
  },
);

test(
  "a new note left during its first save stays listed, opens again with all its text, and is created once",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountNotes(page);
    await hold(page, "create_note", "update_note");
    await page.getByRole("button", { name: "New note" }).click();
    const editor = page.locator(".ProseMirror");
    await expect(editor).toBeFocused();
    await page.keyboard.type("Call the bank");
    await expect.poll(() => waitingFor(page, "create_note")).toBe(1);
    await page.keyboard.type(" today");

    // Another new note opens at once, and the first is in the list with all
    // its text while it is still being created.
    await page.getByRole("button", { name: "New note" }).click();
    await expect(editor).toHaveText("");
    const sidebar = page.locator("aside");
    await sidebar.getByText("Call the bank today").click();
    await expect(editor).toHaveText("Call the bank today");

    // Created, it keeps one row. The empty note left has none.
    await settle(page, "create_note");
    await expect.poll(() => waitingFor(page, "update_note")).toBe(1);
    await page.getByRole("button", { name: "All notes" }).click();
    await expect(page.getByText("Call the bank today")).toHaveCount(1);
    await expect(page.getByText("Empty note")).toHaveCount(0);

    // The text typed during the first write goes to the same note after it.
    await settle(page, "update_note");
    await expect
      .poll(() => htmlsSent(page, "update_note"))
      .toEqual(["<p>Call the bank today</p>"]);
    expect(await htmlsSent(page, "create_note")).toEqual([
      "<p>Call the bank</p>",
    ]);
  },
);

test(
  "a new note whose first save failed stays listed, opens with its text, and Try again creates it",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountNotes(page);
    await hold(page, "create_note");
    await page.getByRole("button", { name: "New note" }).click();
    const editor = page.locator(".ProseMirror");
    await expect(editor).toBeFocused();
    await page.keyboard.type("Buy milk");
    await expect.poll(() => waitingFor(page, "create_note")).toBe(1);
    await page.getByRole("button", { name: "All notes" }).click();
    await settle(page, "create_note", "Disk full");

    const toasts = page.getByLabel("Notifications");
    await expect(toasts.getByText("Couldn't save this note")).toBeVisible();
    await page.getByText("Buy milk").click();
    await expect(editor).toHaveText("Buy milk");

    await toasts.getByRole("button", { name: "Try again" }).click();
    await settle(page, "create_note");
    await expect(toasts.getByText("Couldn't save this note")).toBeHidden();
    await expect(page.locator("aside").getByText("Buy milk")).toHaveCount(1);
    expect(await htmlsSent(page, "create_note")).toEqual([
      "<p>Buy milk</p>",
      "<p>Buy milk</p>",
    ]);
  },
);

test(
  "a failed save keeps the typed text, says so, and Try again stores it",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountNotes(page);
    await hold(page, "update_note");
    await page.getByText("Milk and eggs").click();
    const editor = page.locator(".ProseMirror");
    await expect(editor).toBeFocused();
    await page.keyboard.type(" and bread");
    await expect.poll(() => waitingFor(page, "update_note")).toBe(1);
    await page.getByRole("button", { name: "All notes" }).click();
    // The list shows what was typed, while it is written and after it failed.
    const row = page.getByText("Milk and eggs and bread");
    await expect(row).toBeVisible();
    await settle(page, "update_note", "Disk full");

    const toasts = page.getByLabel("Notifications");
    await expect(toasts.getByText("Couldn't save this note")).toBeVisible();
    await row.click();
    await expect(editor).toContainText("Milk and eggs and bread");
    expect(await storedHtml(page, "1")).toBe(
      "<p>Groceries</p><p>Milk and eggs</p>",
    );

    await toasts.getByRole("button", { name: "Try again" }).click();
    await settle(page, "update_note");
    await expect.poll(() => storedHtml(page, "1")).toBe(BREAD);
    await expect(toasts.getByText("Couldn't save this note")).toBeHidden();
    expect(await htmlsSent(page, "update_note")).toEqual([BREAD, BREAD]);
  },
);

test("a failed save blocks History and keeps the draft for retry", async ({
  page,
}) => {
  await mountNotes(page);
  await hold(page, "update_note");
  await page.getByText("Milk and eggs").click();
  const editor = page.locator(".ProseMirror");
  await expect(editor).toBeFocused();
  await page.keyboard.type(" and bread");
  const history = page.getByRole("button", { name: "History" });
  await history.click();
  await settle(page, "update_note", "Disk full");
  await expect(
    page.getByLabel("Notifications").getByText("Couldn't save this note"),
  ).toBeVisible();
  expect(await callsTo(page, "get_note_versions")).toHaveLength(0);
  await expect(editor).toContainText("and bread");
  await history.click();
  await settle(page, "update_note");
  await page.getByRole("menuitem", { name: /Created/ }).click();
  await expect(editor).toHaveText("Original");
  expect(await htmlsSent(page, "update_note")).toEqual([BREAD, BREAD]);
});

test(
  "typing while restoring survives leaving and reopening the note",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountNotes(page);
    await hold(page, "restore_note_version");
    await page.getByText("Milk and eggs").click();
    await page.getByRole("button", { name: "History" }).click();
    await page.getByRole("menuitem", { name: /Created/ }).click();
    await expect.poll(() => waitingFor(page, "restore_note_version")).toBe(1);
    const editor = page.locator(".ProseMirror");
    await editor.press("ControlOrMeta+End");
    await page.keyboard.type(" and bread");
    await page.getByRole("button", { name: "All notes" }).click();
    await page.getByText("Groceries").click();
    expect(await callsTo(page, "update_note")).toHaveLength(0);
    await settle(page, "restore_note_version");
    await expect.poll(() => storedHtml(page, "1")).toBe(BREAD);
    await expect(editor).toContainText("and bread");
  },
);

test("Restore stops if edits made while opening History fail to save", async ({
  page,
}) => {
  await mountNotes(page);
  await hold(page, "get_note_versions", "update_note");
  await page.getByText("Milk and eggs").click();
  await page.getByRole("button", { name: "History" }).click();
  await expect.poll(() => waitingFor(page, "get_note_versions")).toBe(1);
  const editor = page.locator(".ProseMirror");
  await editor.press("ControlOrMeta+End");
  await page.keyboard.type(" and bread");
  await settle(page, "get_note_versions");
  await page.getByRole("menuitem", { name: /Created/ }).click();
  await settle(page, "update_note", "Disk full");
  await expect(
    page.getByLabel("Notifications").getByText("Couldn't save this note"),
  ).toBeVisible();
  expect(await callsTo(page, "restore_note_version")).toHaveLength(0);
  await expect(editor).toContainText("and bread");
});

test("Shift+Enter separates words in the plain copy and in search", async ({
  page,
}) => {
  await mountNotes(page);
  await page.getByText("Milk and eggs").click();
  await expect(page.locator(".ProseMirror")).toBeFocused();
  await page.keyboard.press("Shift+Enter");
  await page.keyboard.type("Bread");
  await page.getByRole("button", { name: "Copy", exact: true }).click();
  const [copy] = await callsTo(page, "plugin:clipboard-manager|write_html");
  expect(copy.args.altText).toBe("Groceries\nMilk and eggs\nBread");
  await page.getByRole("button", { name: "All notes" }).click();
  await page.getByRole("button", { name: "Search notes" }).click();
  await page.getByRole("textbox").fill("eggs bread");
  await expect(page.getByText("Groceries")).toBeVisible();
});

test(
  "Delete saves the typed text first, and keeps the note open when that fails",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountNotes(page);
    await hold(page, "update_note");
    await page.getByText("Milk and eggs").click();
    const editor = page.locator(".ProseMirror");
    await expect(editor).toBeFocused();
    await page.keyboard.type(" and bread");
    const remove = page.getByRole("button", { name: "Delete", exact: true });
    await remove.click();
    await settle(page, "update_note", "Disk full");

    const toasts = page.getByLabel("Notifications");
    await expect(toasts.getByText("Couldn't save this note")).toBeVisible();
    await expect(editor).toContainText("Milk and eggs and bread");
    await expect(editor).toHaveAttribute("contenteditable", "true");

    // Delete again tries the save again, then deletes with Undo.
    await remove.click();
    await settle(page, "update_note");
    await expect(editor).toHaveCount(0);
    await expect(toasts.getByText("Deleted “Groceries”")).toBeVisible();
    await expect(toasts.getByText("Couldn't save this note")).toBeHidden();
    expect(await htmlsSent(page, "update_note")).toEqual([BREAD, BREAD]);
  },
);

test(
  "a Delete that ends after leaving the note leaves the next note open",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountNotes(page, [
      { id: "2", html: "<p>Packing</p><p>Passport</p>" },
    ]);
    await hold(page, "update_note");
    await page.getByText("Milk and eggs").click();
    const editor = page.locator(".ProseMirror");
    await expect(editor).toBeFocused();
    await page.keyboard.type(" and bread");
    await page.getByRole("button", { name: "Delete", exact: true }).click();
    await page.locator("aside").getByText("Packing").click();
    await expect(editor).toContainText("Passport");

    await settle(page, "update_note");
    await expect(
      page.getByLabel("Notifications").getByText("Deleted “Groceries”"),
    ).toBeVisible();
    await expect(editor).toContainText("Passport");
  },
);

test(
  "a long list draws its rows as they are reached, and search covers them all",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountNotes(
      page,
      Array.from({ length: 299 }, (_, index) => ({
        id: `long-${index}`,
        html: `<p>Entry ${index}.</p><p>Body</p>`,
      })),
    );
    const edits = page.getByRole("button", { name: "Edit", exact: true });
    const last = page.getByText("Entry 298.", { exact: true });
    await expect(page.getByText("300 notes")).toBeVisible();
    await expect(edits).toHaveCount(60);

    // Search looks at every note, drawn or not.
    await page.getByRole("button", { name: "Search notes" }).click();
    await page.getByRole("textbox").fill("entry 298.");
    await expect(last).toBeVisible();
    await expect(edits).toHaveCount(1);
    await page.keyboard.press("Escape");

    // Focus on the last drawn row draws more, so Tab never runs out of rows.
    await expect(edits).toHaveCount(60);
    await edits.last().focus();
    await expect(edits).toHaveCount(120);
    await expect(edits.nth(59)).toBeFocused();
    await edits.last().focus();
    await expect(edits).toHaveCount(240);
    await edits.last().focus();
    await expect(edits).toHaveCount(300);

    // The open note's column does the same, and stays put when a note opens.
    await last.click();
    const rows = page.locator("aside button[aria-current]");
    await expect(rows).toHaveCount(60);
    for (const count of [120, 240, 300]) {
      await rows.last().scrollIntoViewIfNeeded();
      await expect(rows).toHaveCount(count);
    }
    const row = page.locator("aside").getByText("Entry 200.");
    await row.scrollIntoViewIfNeeded();
    const place = (await row.boundingBox())!;
    await row.click();
    await expect(page.locator(".ProseMirror")).toContainText("Entry 200.");
    expect((await row.boundingBox())!.y).toBeCloseTo(place.y, 0);
    await expect(rows).toHaveCount(300);
  },
);
