import { test, expect, type Page } from "@playwright/test";

/** Mounts What's New for app version 1.0.29 with mocked natives and stand-in
 * tours for 1.0.27, 1.0.28 (three cards) and 1.0.30. `gate` adds props. */
async function launch(
  page: Page,
  settings: Record<string, unknown>,
  gate: Record<string, unknown> = {},
) {
  await page.addInitScript(
    ([settings, gate]) => {
      const calls: { command: string; args: any }[] = [];
      Object.assign(window, {
        calls,
        gateProps: gate,
        __TAURI_OS_PLUGIN_INTERNALS__: { os_type: "macos" },
        __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
        __TAURI_INTERNALS__: {
          metadata: { currentWindow: { label: "main" } },
          transformCallback: () => 0,
          async invoke(command: string, args: any) {
            calls.push({ command, args });
            if (command === "plugin:app|version") return "1.0.29";
            if (command === "get_app_settings")
              return { app_language: "en", ...settings };
            if (command === "get_dictation_readiness") return "preparing";
            return null;
          },
        },
      });
    },
    [settings, gate],
  );
  await page.route("**/whats-new-test", (route) =>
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
      const { WhatsNewGate } = await import('/src/components/whats-new/WhatsNewGate.tsx');
      const { openWhatsNew } = await import('/src/components/whats-new/index.ts');
      const { UpdateSetupGate } = await import('/src/components/update-setup/index.ts');
      const { useAiModelsStore } = await import('/src/stores/aiModelsStore.ts');
      window.tours = await import('/src/components/whats-new/tours.tsx');
      const card = (title) => ({
        title,
        detail: title + " detail",
        backdrop: "/src/assets/backdrops/backdrop-home.png",
        Illustration: () => null,
      });
      window.standIns = {
        "1.0.27": [card("Tour 27")],
        "1.0.28": [card("Tour 28"), card("Tour 28, second"), card("Tour 28, third")],
        "1.0.30": [card("Tour 30")],
      };
      window.openWhatsNew = openWhatsNew;
      const model = (id, kind) => ({ id, name: id, kind, installed: false, downloading: null });
      window.offer = (...new_models) => useAiModelsStore.setState({ status: {
        new_models, linked: false, unreachable: false, speech: null, cleanup: null, text: [],
        models: [model('Speech 2', 'speech'), model('Cleanup 2', 'text')],
      } });
      const { models = [], setup, ...props } = window.gateProps;
      window.offer(...models);
      const Harness = () => {
        const [settled, setSettled] = React.useState(!setup);
        return React.createElement(React.Fragment, null,
          setup && React.createElement(UpdateSetupGate, { revealed: true, versions: props.setupVersions, onSettled: () => setSettled(true) }),
          React.createElement(WhatsNewGate, { revealed: settled, tours: window.standIns, ...props }));
      };
      ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(Harness));
    </script></body></html>`,
    }),
  );
  await page.goto("/whats-new-test");
}

const calls = (page: Page, command: string) =>
  page.evaluate(
    (command) =>
      (window as any).calls
        .filter((call: { command: string }) => call.command === command)
        .map((call: { args: any }) => call.args),
    command,
  );

test("after an update, the newest tour at or below the installed version opens once", async ({
  page,
}) => {
  await launch(page, {
    show_whats_new_on_update: true,
    whats_new_last_seen_version: "1.0.27",
  });
  const dialog = page.getByRole("dialog", { name: "What’s new" });
  await expect(dialog).toBeVisible({ timeout: 15000 });
  // The cards behind the front one, furthest first, show how many are left.
  const behind = dialog.locator(":scope > div[aria-hidden]");
  for (const [count, title, opacities] of [
    ["1 of 3", "Tour 28", ["0.55", "0.8"]],
    ["2 of 3", "Tour 28, second", ["0", "0.8"]],
    ["3 of 3", "Tour 28, third", ["0", "0"]],
  ] as const) {
    if (count !== "1 of 3")
      await dialog.getByRole("button", { name: "Next" }).click();
    await expect(dialog.getByText(count)).toBeVisible();
    await expect(dialog.getByRole("heading")).toHaveText(title);
    await expect(behind.nth(0)).toHaveCSS("opacity", opacities[0]);
    await expect(behind.nth(1)).toHaveCSS("opacity", opacities[1]);
    // The one button keeps focus from card to card, which Safari doesn't
    // do by itself after a click.
    await expect(
      dialog.getByRole("button", {
        name: count === "3 of 3" ? "Got it" : "Next",
      }),
    ).toBeFocused();
  }
  // Close and Got it are the only controls: no Back and no dots.
  await expect(dialog.getByRole("button")).toHaveCount(2);
  await dialog.getByRole("button", { name: "Got it" }).click();
  await expect(page.getByRole("dialog")).toHaveCount(0);
  expect(
    await calls(page, "change_whats_new_last_seen_version_setting"),
  ).toEqual([{ version: "1.0.28" }]);
  // Seen now, so it stays closed while that saves.
  await page.waitForTimeout(300);
  await expect(page.getByRole("dialog")).toHaveCount(0);
});

for (const { name, settings, gate } of [
  {
    name: "a tour already seen",
    settings: {
      show_whats_new_on_update: true,
      whats_new_last_seen_version: "1.0.28",
    },
  },
  {
    name: "a fresh install, which starts with its own version seen",
    settings: {
      show_whats_new_on_update: true,
      whats_new_last_seen_version: "1.0.29",
    },
  },
  {
    name: "What's New turned off",
    settings: {
      show_whats_new_on_update: false,
      whats_new_last_seen_version: "1.0.27",
    },
  },
  {
    // 1.0.28's tour would open (see the first test), but setup comes first.
    name: "a release that opens update setup",
    settings: {
      show_whats_new_on_update: true,
      whats_new_last_seen_version: "1.0.27",
    },
    gate: { setupVersions: ["1.0.29"] },
  },
]) {
  test(`no tour opens for ${name}`, async ({ page }) => {
    await launch(page, settings, gate);
    // The gate has decided once it has the version and the settings, which
    // the settings store loads before it starts listening for changes.
    await expect
      .poll(
        async () =>
          (await calls(page, "plugin:app|version")).length > 0 &&
          (await calls(page, "plugin:event|listen")).length > 0,
        { timeout: 15000 },
      )
      .toBe(true);
    await page.waitForTimeout(300);
    await expect(page.getByRole("dialog")).toHaveCount(0);
  });
}

test("an update from before What's New was seen shows the latest tour", async ({
  page,
}) => {
  await launch(page, {
    show_whats_new_on_update: true,
    whats_new_last_seen_version: "",
  });
  await expect(page.getByRole("dialog", { name: "What’s new" })).toContainText(
    "Tour 28",
    { timeout: 15000 },
  );
});

test("Help's tour is the newest at or below the installed version, seen or not", async ({
  page,
}) => {
  await launch(page, { show_whats_new_on_update: false });
  await page.waitForFunction(() => "standIns" in window, null, {
    timeout: 15000,
  });
  const latest = (version: string) =>
    page.evaluate(
      (version) =>
        (window as any).tours.latestTour(version, (window as any).standIns)
          ?.version ?? null,
      version,
    );
  expect(await latest("1.0.29")).toBe("1.0.28");
  expect(await latest("1.0.30")).toBe("1.0.30");
  expect(await latest("2.0.0")).toBe("1.0.30");
  expect(await latest("1.0.26")).toBeNull();
  expect(await latest("not a version")).toBeNull();
  // The real tours: 1.0.58's, a single Draw card, is the first.
  expect(
    await page.evaluate(
      () => (window as any).tours.latestTour("1.0.58")?.cards.length,
    ),
  ).toBe(1);
  expect(
    await page.evaluate(() => (window as any).tours.latestTour("1.0.57")),
  ).toBeNull();
});

/** What each page of the open window says, walked with Next. */
async function walk(page: Page) {
  const dialog = page.getByRole("dialog", { name: "What’s new" });
  await expect(dialog).toBeVisible({ timeout: 15000 });
  const seen: string[] = [];
  for (;;) {
    seen.push(await dialog.innerText());
    const next = dialog.getByRole("button", { name: "Next" });
    if ((await next.count()) === 0) return { dialog, seen };
    await next.click();
  }
}

const updated = {
  show_whats_new_on_update: true,
  whats_new_last_seen_version: "1.0.27",
};

test("new models come before the update's cards, one page each, in the one window", async ({
  page,
}) => {
  await launch(page, updated, { models: ["Speech 2", "Cleanup 2"] });
  const { dialog, seen } = await walk(page);
  expect(seen).toHaveLength(5);
  for (const [index, text] of [
    /1 of 5[^]*New speech model\s+Speech 2\s+Download/,
    /2 of 5[^]*New cleanup model\s+Cleanup 2\s+Download/,
    /3 of 5[^]*Tour 28/,
  ].entries())
    expect(seen[index]).toMatch(text);
  await expect(page.getByRole("dialog")).toHaveCount(1);
  await dialog.getByRole("button", { name: "Got it" }).click();
  await expect(page.getByRole("dialog")).toHaveCount(0);
  expect(await calls(page, "change_ai_models_settings")).toEqual([
    { change: { answered_new_models: ["Speech 2", "Cleanup 2"] } },
  ]);
  expect(
    await calls(page, "change_whats_new_last_seen_version_setting"),
  ).toEqual([{ version: "1.0.28" }]);

  // Help opens the tour again, without the models already answered.
  await page.evaluate(() => (window as any).openWhatsNew());
  await expect(page.getByRole("dialog")).toContainText("1 of 3");
});

test("a model offered while the window is open joins it as the last page", async ({
  page,
}) => {
  await launch(page, updated);
  const dialog = page.getByRole("dialog", { name: "What’s new" });
  await expect(dialog).toContainText("1 of 3", { timeout: 15000 });
  await page.evaluate(() => (window as any).offer("Speech 2"));
  await expect(dialog).toContainText("1 of 4");
  await expect(dialog.getByRole("heading")).toHaveText("Tour 28");
  expect((await walk(page)).seen.at(-1)).toContain("New speech model");
  await expect(page.getByRole("dialog")).toHaveCount(1);
});

test("an update that opens setup shows a new model only once setup is closed", async ({
  page,
}) => {
  await launch(page, updated, {
    models: ["Speech 2"],
    setup: true,
    setupVersions: ["1.0.29"],
  });
  const dialog = page.getByRole("dialog");
  await expect(dialog).toContainText("Setting things up", { timeout: 15000 });
  await expect(dialog).toHaveCount(1);
  await dialog.getByRole("button", { name: "Close" }).click();
  await expect(dialog).toContainText("New speech model");
  await expect(dialog).toHaveCount(1);
  await expect(dialog.getByText(/ of /)).toHaveCount(0);
});
