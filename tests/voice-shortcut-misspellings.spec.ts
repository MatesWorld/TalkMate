import { test, expect, type Page } from "@playwright/test";

// In-memory Shortcuts behind the Tauri IPC bridge.
async function mount(page: Page) {
  await page.addInitScript(() => {
    const handlers = new Map<string, number>();
    const callbacks: ((event: unknown) => void)[] = [];
    const native = {
      emit(event: string, payload: unknown) {
        callbacks[handlers.get(event)!]({ payload });
      },
      calls: [] as { command: string; args: any }[],
      shortcuts: [] as any[],
    };
    Object.assign(window, {
      native,
      __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
      __TAURI_INTERNALS__: {
        transformCallback: (callback: (event: unknown) => void) =>
          callbacks.push(callback) - 1,
        invoke: async (command: string, args: any) => {
          native.calls.push({ command, args });
          if (command === "plugin:event|listen") {
            handlers.set(args.event, args.handler);
            return args.handler;
          }
          if (command === "get_app_settings") return { app_language: "en" };
          if (command === "add_voice_shortcut")
            native.shortcuts.push({
              id: String(native.shortcuts.length + 1),
              ...args,
              createdAt: "2026-11-09",
            });
          if (command === "update_voice_shortcut")
            Object.assign(
              native.shortcuts.find((shortcut) => shortcut.id === args.id),
              args,
            );
          if (
            command.endsWith("_voice_shortcut") ||
            command.endsWith("_voice_shortcuts")
          )
            return structuredClone(native.shortcuts);
          return null;
        },
      },
    });
  });
  await page.route("**/shortcuts-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html data-theme="dark"><body><div id="root"></div><script type="module">
      import * as RefreshRuntime from '/@react-refresh';
      RefreshRuntime.injectIntoGlobalHook(window);
      window.$RefreshReg$ = () => {};
      window.$RefreshSig$ = () => type => type;
      window.__vite_plugin_react_preamble_installed__ = true;
      const { default: React } = await import('/node_modules/.vite/deps/react.js');
      const { default: ReactDOM } = await import('/node_modules/.vite/deps/react-dom_client.js');
      await import('/src/App.css');
      await import('/src/i18n/index.ts');
      const { VoiceShortcutsSettings } = await import('/src/components/settings/voice-shortcuts/VoiceShortcutsSettings.tsx');
      ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(VoiceShortcutsSettings));
    </script></body></html>`,
    }),
  );
  await page.goto("/shortcuts-test");
}

const newShortcut = (page: Page) =>
  page.getByRole("button", { name: "New shortcut", exact: true }).click();
const dialog = (page: Page) => page.getByRole("dialog");
// The keyboard icon at the end of the phrase, there once it has text.
const typeShorter = (page: Page) =>
  dialog(page).getByRole("button", { name: "Type something shorter" });
const stored = (page: Page) =>
  page.evaluate(() => (window as any).native.shortcuts);

test(
  "misspellings and a shorter typed version stay out of the way until asked for",
  { tag: "@webkit" },
  async ({ page }) => {
    await mount(page);
    await newShortcut(page);
    const editor = dialog(page);
    await expect(editor).toHaveAccessibleName("Add shortcut");
    await expect(editor.getByRole("textbox")).toHaveCount(2);

    // The keyboard icon shows once there is a phrase to shorten.
    const phrase = editor.getByLabel("When I say", { exact: true });
    const either = editor.getByLabel("When I say or type");
    await expect(either).toBeFocused();
    await expect(typeShorter(page)).toHaveCount(0);
    await either.fill("my email");
    await typeShorter(page).click();
    const typed = editor.getByLabel("When I type");
    await expect(typed).toBeFocused();
    await expect(typeShorter(page)).toHaveCount(0);
    await expect(phrase).toHaveValue("my email");
    await editor.getByRole("button", { name: "Remove typed version" }).click();
    await expect(either).toBeFocused();
    await typeShorter(page).click();
    await typed.fill("mag");

    const toggle = editor.getByRole("switch", {
      name: "Correct a misspelling",
    });
    await toggle.click();
    const boxes = editor.getByRole("textbox", { name: "Misspelling" });
    await expect(boxes).toBeFocused();
    await editor.getByLabel("Insert this instead").fill("sam@example.com");
    await editor.getByRole("button", { name: "Add shortcut" }).click();
    await expect(editor.getByRole("alert")).toHaveText(
      "Enter a misspelling first",
    );
    await boxes.fill(" my e mail, , my mail ");
    await expect(editor.getByRole("alert")).toHaveCount(0);
    await editor.getByRole("button", { name: "Add shortcut" }).click();
    await expect(page.getByText("mag", { exact: true })).toBeVisible();
    expect(await stored(page)).toMatchObject([
      {
        abbreviation: "my email",
        replacement: "sam@example.com",
        aliases: ["my e mail", "my mail"],
        typedVersion: "mag",
      },
    ]);

    await page.getByRole("button", { name: "Search your shortcuts" }).click();
    const search = page.getByRole("textbox", { name: "Search your shortcuts" });
    await search.fill("MAG");
    await page.getByText("my email", { exact: true }).click();
    await expect(editor).toHaveAccessibleName("Edit shortcut");
    await expect(typed).toHaveValue("mag");
    await expect(boxes).toHaveCount(2);
    await expect(boxes.nth(1)).toHaveValue("my mail");
    await editor.getByRole("button", { name: "Remove typed version" }).click();
    await toggle.click();
    await expect(either).toHaveValue("my email");
    await expect(editor.getByRole("textbox")).toHaveCount(2);
    await editor.getByRole("button", { name: "Save changes" }).click();
    await expect(page.getByText("No matching shortcuts")).toBeVisible();
    expect(await stored(page)).toMatchObject([
      { typedVersion: null, aliases: [] },
    ]);
  },
);

test("a shortcut removed from the Bar disappears from open Settings", async ({
  page,
}) => {
  await mount(page);
  const editor = dialog(page);
  await newShortcut(page);
  await editor.getByLabel("When I say or type").fill("my address");
  await editor.getByLabel("Insert this instead").fill("Sydney");
  await editor.getByRole("button", { name: "Add shortcut" }).click();
  const phrase = page.getByText("my address", { exact: true });
  await expect(phrase).toBeVisible();
  await page.evaluate(() => {
    const native = (window as any).native;
    native.shortcuts = [];
    native.emit("voice-shortcut-removed", "1");
  });
  await expect(phrase).toHaveCount(0);
});

test("a shortcut shares its phrase by default and rejects clashing typed versions without losing edits", async ({
  page,
}) => {
  await mount(page);
  const editor = dialog(page);
  await newShortcut(page);
  await editor.getByLabel("When I say or type").fill("running late");
  await editor.getByLabel("Insert this instead").fill("I'll be there soon.");
  await editor.getByRole("button", { name: "Add shortcut" }).click();
  await expect(editor).toHaveCount(0);
  expect(await stored(page)).toMatchObject([{ typedVersion: null }]);

  await newShortcut(page);
  await editor.getByLabel("When I say or type").fill("my email");
  await editor.getByLabel("Insert this instead").fill("sam@example.com");
  await typeShorter(page).click();
  const typed = editor.getByLabel("When I type");
  await typed.fill("Running   late");
  await typed.press("Enter");
  await expect(editor.getByRole("alert")).toHaveText(
    "“Running late” is already used by the shortcut running late.",
  );
  await expect(editor.getByLabel("Insert this instead")).toHaveValue(
    "sam@example.com",
  );
  await typed.fill(" MY EMAIL  ");
  await typed.press("Enter");
  await expect(editor).toHaveCount(0);
  expect(await stored(page)).toMatchObject([
    { typedVersion: null },
    { typedVersion: null },
  ]);
});

test(
  "long spoken and typed phrases leave the expansion aligned with other rows",
  { tag: "@webkit" },
  async ({ page }) => {
    await page.setViewportSize({ width: 820, height: 760 });
    await mount(page);
    await page.evaluate(() => {
      document.documentElement.dataset.theme = "light";
    });
    const phrase = "an introduction for new colleagues";
    const version = "introductory-greeting";
    const editor = dialog(page);
    await newShortcut(page);
    await editor.getByLabel("When I say or type").fill(phrase);
    await typeShorter(page).click();
    await editor.getByLabel("When I type").fill(version);
    await editor.getByLabel("Insert this instead").fill("Hi there!");
    await editor.getByRole("button", { name: "Add shortcut" }).click();
    await newShortcut(page);
    await editor.getByLabel("When I say or type").fill("sign off");
    await editor.getByLabel("Insert this instead").fill("Best regards");
    await editor.getByRole("button", { name: "Add shortcut" }).click();
    await expect(editor).toHaveCount(0);
    for (const text of [phrase, version]) {
      const clipped = await page
        .getByText(text, { exact: true })
        .evaluate(
          (el) =>
            getComputedStyle(el).textOverflow === "ellipsis" &&
            el.scrollWidth > el.clientWidth,
        );
      expect(clipped).toBe(true);
    }
    const column = (text: string) =>
      page
        .getByText(text, { exact: true })
        .and(page.locator('[aria-hidden="true"]'))
        .evaluate((el) => el.getBoundingClientRect().x);
    expect(await column("Hi there!")).toEqual(await column("Best regards"));
  },
);
