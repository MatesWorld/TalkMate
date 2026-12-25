import { test, expect, type Page } from "@playwright/test";

/** Mounts Settings on General with both settings off, and records the
    commands it sends. */
async function openSettings(page: Page) {
  await page.addInitScript(() => {
    const calls: [string, unknown][] = [];
    Object.assign(window, {
      formattingTest: { calls },
      __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
      __TAURI_OS_PLUGIN_INTERNALS__: { platform: "macos" },
      __TAURI_INTERNALS__: {
        transformCallback: () => 0,
        invoke: async (command: string, args: unknown) => {
          calls.push([command, args]);
          return null;
        },
      },
    });
  });
  await page.route("**/formatting-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html><body><div id="root"></div><script type="module">
      import * as RefreshRuntime from '/@react-refresh';
      RefreshRuntime.injectIntoGlobalHook(window);
      window.$RefreshReg$ = () => {};
      window.$RefreshSig$ = () => type => type;
      window.__vite_plugin_react_preamble_installed__ = true;
      const { default: React } = await import('/node_modules/.vite/deps/react.js');
      const { default: ReactDOM } = await import('/node_modules/.vite/deps/react-dom_client.js');
      await import('/src/App.css');
      await import('/src/i18n/index.ts');
      const { useSettingsStore } = await import('/src/stores/settingsStore.ts');
      useSettingsStore.setState({ isLoading: false, settings: { app_language: 'en', overlay_style: 'minimal', spoken_formatting: false, stop_phrase_enabled: false, stop_phrase: 'over and out' } });
      const { SettingsModal } = await import('/src/components/settings/SettingsModal.tsx');
      const Harness = () => {
        const [category, setCategory] = React.useState('general');
        return React.createElement(SettingsModal, { category, onCategoryChange: setCategory, onClose() {} });
      };
      ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(Harness));
    </script></body></html>`,
    }),
  );
  await page.goto("/formatting-test");
  await expect(page.getByRole("heading", { name: "General" })).toBeVisible();
}

/** The commands sent so far named `command`, with their arguments. */
async function sent(page: Page, command: string) {
  const calls: [string, unknown][] = await page.evaluate(
    () => (window as any).formattingTest.calls,
  );
  return calls.filter(([name]) => name === command).map(([, args]) => args);
}

test("Spoken formatting is off by default and saves when turned on", async ({
  page,
}) => {
  await openSettings(page);
  await page.getByRole("combobox", { name: "Search settings" }).fill("hashtag");
  await page.keyboard.press("Enter");
  await expect(
    page.getByRole("heading", { name: "Dictation", exact: true }),
  ).toBeVisible();

  const toggle = page.getByRole("switch", { name: "Spoken formatting" });
  await expect(toggle).not.toBeChecked();
  await toggle.click();
  await expect(toggle).toBeChecked();
  expect(await sent(page, "change_spoken_formatting_setting")).toEqual([
    { enabled: true },
  ]);
});

test("the Stop phrase saves its switch and a tidied phrase", async ({
  page,
}) => {
  await openSettings(page);
  await page.getByRole("button", { name: "Hotkeys", exact: true }).click();

  const toggle = page.getByRole("switch", { name: "Stop phrase" });
  const field = page.getByRole("textbox", { name: "Stop phrase" });
  await expect(toggle).not.toBeChecked();
  await expect(field).toBeHidden();

  await toggle.click();
  await expect(toggle).toBeChecked();
  expect(await sent(page, "change_stop_phrase_enabled_setting")).toEqual([
    { enabled: true },
  ]);
  await expect(field).toHaveValue("over and out");

  // Enter saves, with extra spaces collapsed.
  await field.fill("  that is   all ");
  await field.press("Enter");
  await expect(field).toHaveValue("that is all");
  expect(await sent(page, "change_stop_phrase_setting")).toEqual([
    { phrase: "that is all" },
  ]);

  // An emptied field puts the saved phrase back.
  await field.fill("   ");
  await field.blur();
  await expect(field).toHaveValue("that is all");

  // Escape drops an edit: nothing more is saved.
  await field.fill("never saved");
  await field.press("Escape");

  await expect(field).toHaveValue("that is all");
  expect(await sent(page, "change_stop_phrase_setting")).toHaveLength(1);
});
