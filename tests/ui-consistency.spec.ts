import { test, expect, type Page } from "@playwright/test";

async function mount(page: Page, theme = "light") {
  await page.addInitScript(() => {
    Object.assign(window, {
      __TAURI_INTERNALS__: {
        invoke: async (command: string) => {
          if (command === "get_app_settings") return { app_language: "en" };
          if (
            command === "get_personal_vocabulary" ||
            command === "add_personal_vocabulary"
          )
            return [
              {
                id: "1",
                term: "TalkMate",
                aliases: [],
                createdAt: "2026-09-16",
              },
            ];
          return null;
        },
      },
    });
  });
  await page.route("**/ui-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html data-theme="${theme}"><body><div id="root"></div><script type="module">
      import * as RefreshRuntime from '/@react-refresh';
      RefreshRuntime.injectIntoGlobalHook(window);
      window.$RefreshReg$ = () => {};
      window.$RefreshSig$ = () => type => type;
      window.__vite_plugin_react_preamble_installed__ = true;
      const { default: React } = await import('/node_modules/.vite/deps/react.js');
      const { default: ReactDOM } = await import('/node_modules/.vite/deps/react-dom_client.js');
      await import('/src/App.css');
      await import('/src/i18n/index.ts');
      const { PersonalVocabularySettings } = await import('/src/components/settings/personal-vocabulary/PersonalVocabularySettings.tsx');
      const { Dropdown } = await import('/src/components/ui/Dropdown.tsx');
      const { Dialog } = await import('/src/components/ui/Dialog.tsx');
      const { AppToaster } = await import('/src/components/AppToaster.tsx');
      function Harness() {
        const [selected, select] = React.useState('first');
        const [pending, setPending] = React.useState(false);
        window.finishSelection = () => setPending(false);
        const [open, setOpen] = React.useState(false);
        return React.createElement(React.Fragment, null,
          React.createElement('div', { className: 'flex gap-4 p-4' },
            React.createElement(Dropdown, { label: 'Picker', selectedValue: selected, disabled: pending, onSelect: value => { select(value); setPending(true); }, options: [{value: 'first', label: 'First'}, {value: 'disabled', label: 'Disabled', disabled: true}, {value: 'last', label: 'Last'}] }),
            React.createElement('button', {onClick: () => setOpen(true)}, 'Open information')),
          React.createElement(PersonalVocabularySettings),
          React.createElement(Dialog, {open, onOpenChange: setOpen, title: 'Information', closeLabel: 'Close'}, 'Details'),
          React.createElement(AppToaster));
      }
      ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(React.StrictMode, null, React.createElement(Harness)));
    </script></body></html>`,
    }),
  );
  await page.goto("/ui-test");
  await expect(page.getByRole("heading", { name: "Vocabulary" })).toBeVisible();
}

test(
  "menus skip disabled items, retain selection, dismiss and restore focus",
  { tag: "@webkit" },
  async ({ page }) => {
    await mount(page);
    const picker = page.getByRole("combobox", { name: "Picker", exact: true });
    await picker.focus();
    await page.keyboard.press("ArrowDown");
    await expect(page.getByRole("option", { name: "First" })).toBeFocused();
    await page.keyboard.press("ArrowDown");
    await expect(page.getByRole("option", { name: "Last" })).toBeFocused();
    await page.keyboard.press("Enter");
    await expect(picker).toHaveText("Last");
    await expect(picker).toHaveAttribute("aria-disabled", "true");
    await expect(picker).toBeFocused();
    await page.keyboard.press("Enter");
    await expect(page.getByRole("listbox")).toHaveCount(0);
    await page.evaluate(() => (window as any).finishSelection());
    await expect(picker).toHaveAttribute("aria-disabled", "false");
    await expect(picker).toBeFocused();
    await page.keyboard.press("ArrowUp");
    await expect(page.getByRole("option", { name: "Last" })).toHaveAttribute(
      "aria-selected",
      "true",
    );
    await page.keyboard.press("Escape");
    await expect(page.getByRole("listbox")).toHaveCount(0);
    await expect(picker).toBeFocused();
    const sort = page.getByRole("button", { name: "Sort", exact: true });
    await sort.focus();
    await page.keyboard.press("ArrowDown");
    await expect(
      page.getByRole("menuitemradio", { name: "Newest" }),
    ).toBeFocused();
    await page.keyboard.press("End");
    await page.keyboard.press("Enter");
    await sort.click();
    await expect(
      page.getByRole("menuitemradio", { name: "A–Z" }),
    ).toHaveAttribute("aria-checked", "true");
  },
);

for (const theme of ["light", "dark"]) {
  test(
    `editors and information dialogs share styling and contain focus in ${theme}`,
    { tag: "@webkit" },
    async ({ page }) => {
      await mount(page, theme);
      const add = page.getByRole("button", { name: "New word", exact: true });
      await add.focus();
      await page.keyboard.press("Enter");
      const dialog = page.getByRole("dialog");
      await expect(
        page.getByRole("textbox", { name: "Word", exact: true }),
      ).toBeFocused();
      await expect(
        dialog.getByRole("switch", { name: "Correct a misspelling" }),
      ).toBeVisible();
      await page
        .getByRole("textbox", { name: "Word", exact: true })
        .fill("Example");
      await dialog
        .getByRole("button", { name: "Add word", exact: true })
        .focus();
      await page.keyboard.press("Tab");
      await expect(
        dialog.getByRole("textbox", { name: "Word", exact: true }),
      ).toBeFocused();
      await page.keyboard.press("Shift+Tab");
      await expect(
        dialog.getByRole("button", { name: "Add word", exact: true }),
      ).toBeFocused();
      const editorStyle = await dialog.evaluate((el) => ({
        radius: getComputedStyle(el).borderRadius,
        background: getComputedStyle(el).backgroundColor,
      }));
      await page.keyboard.press("Escape");
      await expect(add).toBeFocused();
      const info = page.getByRole("button", { name: "Open information" });
      await info.focus();
      await page.keyboard.press("Enter");
      expect(
        await dialog.evaluate((el) => ({
          radius: getComputedStyle(el).borderRadius,
          background: getComputedStyle(el).backgroundColor,
        })),
      ).toEqual(editorStyle);
      await page.keyboard.press("Tab");
      await expect(dialog.getByRole("button", { name: "Close" })).toBeFocused();
      await page.keyboard.press("Escape");
      await expect(info).toBeFocused();
      // Escape still closes after focus falls out of the dialog.
      await page.keyboard.press("Enter");
      await expect(dialog).toBeFocused();
      await dialog.evaluate((el) => (el as HTMLElement).blur());
      await page.keyboard.press("Escape");
      await expect(info).toBeFocused();
      await page
        .getByRole("button", { name: "Search your vocabulary" })
        .click();
      await page
        .getByRole("textbox", { name: "Search your vocabulary" })
        .fill("not-present");
      await expect(
        page.getByText("No matching words", { exact: true }),
      ).toBeVisible();
      await add.click();
      await page
        .getByRole("textbox", { name: "Word", exact: true })
        .fill("Example");
      await dialog
        .getByRole("button", { name: "Add word", exact: true })
        .click();
      const notifications = page.locator("[data-slot=toast-region]");
      await expect(
        notifications.getByText("Added “Example”", { exact: true }),
      ).toBeVisible();
      expect(
        await notifications.evaluate((el) => getComputedStyle(el).fontFamily),
      ).toContain("Inter");
      // A success toast has 12px corners and a green tick.
      const added = notifications.locator(".toast", {
        hasText: "Added “Example”",
      });
      await expect(added).toHaveCSS("border-top-left-radius", "12px");
      await expect(added.locator("svg").first()).toHaveCSS(
        "color",
        theme === "light" ? "rgb(26, 143, 52)" : "rgb(76, 199, 100)",
      );
      await page.setViewportSize({ width: 700, height: 500 });
      await add.click();
      const box = await dialog.boundingBox();
      expect(box!.y).toBeGreaterThanOrEqual(0);
      expect(box!.y + box!.height).toBeLessThanOrEqual(500);
    },
  );
}

// The approved theme (DESIGN.md, "Colour"): neutral in light, warm in dark.
// A switch that is on has its own colour, apart from the primary action.
const THEMES = {
  light: {
    canvas: "#f5f5f5",
    surface: "#ffffff",
    ink: "#1c1c1c",
    secondary: "rgba(28, 28, 28, 0.68)",
    muted: "#6b6b6b",
    switchOn: "rgb(32, 29, 29)",
    thumbOn: "rgb(253, 252, 252)",
    primaryButton: "rgb(28, 28, 28)",
    scrim: "rgba(0, 0, 0, 0.5)",
  },
  dark: {
    canvas: "#201d1d",
    surface: "#171414",
    ink: "#fdfcfc",
    secondary: "#d4d0d0",
    muted: "#a8a5a5",
    switchOn: "rgb(253, 252, 252)",
    thumbOn: "rgb(32, 29, 29)",
    primaryButton: "rgb(253, 252, 252)",
    scrim: "rgba(0, 0, 0, 0.7)",
  },
};

for (const [theme, want] of Object.entries(THEMES)) {
  test(`the ${theme} palette colours surfaces, switches and the dialog scrim`, async ({
    page,
  }) => {
    await mount(page, theme);
    const token = (name: string) =>
      page.evaluate(
        (name) =>
          getComputedStyle(document.documentElement)
            .getPropertyValue(name)
            .trim(),
        name,
      );
    expect(await token("--color-canvas")).toBe(want.canvas);
    expect(await token("--color-surface")).toBe(want.surface);
    expect(await token("--color-text-primary")).toBe(want.ink);
    expect(await token("--color-text-secondary")).toBe(want.secondary);
    expect(await token("--color-text-muted")).toBe(want.muted);

    await page.getByRole("button", { name: "New word", exact: true }).click();
    const dialog = page.getByRole("dialog");
    await expect(page.locator(".modal-backdrop")).toHaveCSS(
      "background-color",
      want.scrim,
    );
    await page
      .getByRole("textbox", { name: "Word", exact: true })
      .fill("Example");
    await expect(
      dialog.getByRole("button", { name: "Add word", exact: true }),
    ).toHaveCSS("background-color", want.primaryButton);
    const toggle = dialog.getByRole("switch", {
      name: "Correct a misspelling",
    });
    await toggle.click();
    await expect(toggle).toBeChecked();
    await expect(toggle).toHaveCSS("background-color", want.switchOn);
    await expect(toggle.locator(".bg-switch-thumb-off")).toHaveCSS(
      "background-color",
      want.thumbOn,
    );
  });
}

test(
  "a closed dialog leaves a lifeless copy to fade out, unless motion is reduced",
  { tag: "@webkit" },
  async ({ page }) => {
    await mount(page);
    const info = page.getByRole("button", { name: "Open information" });
    // Closes the dialog once it has faded in, and reports the copies present
    // right after.
    const close = () =>
      page.evaluate(async () => {
        await Promise.all(
          document
            .querySelector(".modal-backdrop")!
            .getAnimations({ subtree: true })
            .map((animation) => animation.finished),
        );
        document
          .querySelector<HTMLElement>("[role=dialog] [aria-label=Close]")!
          .click();
        await new Promise((resolve) => setTimeout(resolve));
        return Array.from(
          document.querySelectorAll("[data-leaving]"),
          (copy) => ({
            text: copy.textContent,
            hidden: copy.getAttribute("aria-hidden"),
            dialogs: copy.querySelectorAll("[role=dialog]").length,
          }),
        );
      });

    await info.focus();
    await page.keyboard.press("Enter");
    // One copy of the backdrop, one of the panel.
    expect(await close()).toEqual([
      { text: "", hidden: "true", dialogs: 0 },
      { text: "InformationDetails", hidden: "true", dialogs: 0 },
    ]);
    await expect(info).toBeFocused();
    await expect(page.locator("[data-leaving]")).toHaveCount(0);

    await page.emulateMedia({ reducedMotion: "reduce" });
    await info.focus();
    await page.keyboard.press("Enter");
    expect(await close()).toEqual([]);
  },
);
