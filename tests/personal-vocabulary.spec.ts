import { test, expect, type Page } from "@playwright/test";

// An in-memory Vocabulary behind the Tauri IPC bridge.
async function mount(page: Page) {
  await page.addInitScript(() => {
    const native = {
      calls: [] as { command: string; args: any }[],
      entries: [] as any[],
    };
    Object.assign(window, {
      native,
      __TAURI_INTERNALS__: {
        invoke: async (command: string, args: any) => {
          native.calls.push({ command, args });
          if (command === "get_app_settings") return { app_language: "en" };
          if (command === "add_personal_vocabulary")
            native.entries.push({
              id: String(native.entries.length + 1),
              term: args.term,
              aliases: args.aliases,
              createdAt: "2026-11-03",
            });
          if (command === "update_personal_vocabulary")
            Object.assign(
              native.entries.find((entry) => entry.id === args.id),
              { term: args.term, aliases: args.aliases },
            );
          if (command.endsWith("_personal_vocabulary"))
            return structuredClone(native.entries);
          return null;
        },
      },
    });
  });
  await page.route("**/vocabulary-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html data-theme="light"><body><div id="root"></div><script type="module">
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
      ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(PersonalVocabularySettings));
    </script></body></html>`,
    }),
  );
  await page.goto("/vocabulary-test");
}

const savedWith = (page: Page, command: string) =>
  page.evaluate(
    (command) =>
      (window as any).native.calls
        .filter((call: { command: string }) => call.command === command)
        .map(({ args }: any) => ({ term: args.term, aliases: args.aliases })),
    command,
  );

test(
  "the misspelling switch splits the word into misspellings → correct spelling",
  { tag: "@webkit" },
  async ({ page }) => {
    await mount(page);
    await page.getByRole("button", { name: "New word", exact: true }).click();
    const dialog = page.getByRole("dialog");
    await expect(dialog).toHaveAccessibleName("Add word");
    const word = dialog.getByRole("textbox", { name: "Word", exact: true });
    await expect(word).toBeFocused();
    await word.fill("Sarah");

    await dialog.getByRole("switch", { name: "Correct a misspelling" }).click();
    // The word moves to the right; the misspelling is next to fill in.
    const boxes = dialog.getByRole("textbox", { name: "Misspelling" });
    await expect(boxes.first()).toBeFocused();
    await expect(word).toHaveValue("Sarah");
    await expect(dialog.getByRole("button", { name: /^Remove/ })).toHaveCount(
      0,
    );
    await dialog.getByRole("button", { name: "Add word" }).click();
    await expect(dialog.getByText("Enter a misspelling first")).toBeVisible();

    // Each misspelling gets its own box; an empty last box is reused.
    const addAnother = dialog.getByRole("button", {
      name: "Add another misspelling",
    });
    await boxes.first().fill("sara");
    const place = (await word.boundingBox())!;
    await addAnother.click();
    await expect(boxes.nth(1)).toBeFocused();
    await addAnother.click();
    await expect(boxes).toHaveCount(2);
    // The word keeps its place as boxes come and go.
    expect((await word.boundingBox())!.y).toBeCloseTo(place.y, 0);
    // A comma inside one box still separates two misspellings.
    await boxes.nth(1).fill("sera, serah");
    await boxes.nth(1).press("Enter");
    expect(await savedWith(page, "add_personal_vocabulary")).toEqual([
      { term: "Sarah", aliases: ["sara", "sera", "serah"] },
    ]);
    await expect(
      page.getByText("sara, sera, serah", { exact: true }),
    ).toBeVisible();
    await page.getByRole("button", { name: "Search your vocabulary" }).click();
    await page
      .getByRole("textbox", { name: "Search your vocabulary" })
      .fill("sera");
    await expect(page.getByText("Sarah", { exact: true })).toBeVisible();

    // Editing opens one box per misspelling; removing one keeps the rest.
    await page.getByText("Sarah", { exact: true }).click();
    await expect(boxes).toHaveCount(3);
    await dialog.getByRole("button", { name: "Remove “sara”" }).click();
    await expect(boxes).toHaveCount(2);
    await expect(boxes.first()).toHaveValue("sera");
    await expect(boxes.first()).toBeFocused();
    await dialog.getByRole("button", { name: "Save changes" }).click();

    // Turning the switch off and saving clears the misspellings.
    await page.getByText("Sarah", { exact: true }).click();
    await dialog.getByRole("switch", { name: "Correct a misspelling" }).click();
    await expect(word).toBeFocused();
    await expect(word).toHaveValue("Sarah");
    await dialog.getByRole("button", { name: "Save changes" }).click();
    expect(await savedWith(page, "update_personal_vocabulary")).toEqual([
      { term: "Sarah", aliases: ["sera", "serah"] },
      { term: "Sarah", aliases: [] },
    ]);
    await page
      .getByRole("textbox", { name: "Search your vocabulary" })
      .fill("");
    await expect(page.getByText("Sarah", { exact: true })).toBeVisible();
    await expect(page.getByText("sera, serah", { exact: true })).toHaveCount(0);
  },
);
