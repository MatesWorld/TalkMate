import { reactBoot } from "./reactBoot";
import { test, expect, type Page } from "@playwright/test";

/** Mounts Settings on Privacy with `settings` saved on `platform`, and
    records the commands it sends. */
async function openPrivacy(
  page: Page,
  platform: string,
  settings: Record<string, unknown> = {},
  alreadyGranted = false,
) {
  await page.addInitScript(
    ({ platform, alreadyGranted }) => {
      const calls: [string, unknown][] = [];
      Object.assign(window, {
        contextTest: { calls },
        __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
        __TAURI_OS_PLUGIN_INTERNALS__: { platform, os_type: platform },
        __TAURI_INTERNALS__: {
          transformCallback: () => 0,
          invoke: async (command: string, args: unknown) => {
            calls.push([command, args]);
            if (command.endsWith("|check_screen_recording_permission"))
              return alreadyGranted;
            return null;
          },
        },
      });
    },
    { platform, alreadyGranted },
  );
  const saved = JSON.stringify({
    app_language: "en",
    overlay_style: "minimal",
    ...settings,
  });
  await page.route("**/context-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html><body><div id="root"></div><script type="module">
      ${reactBoot}
      const { useSettingsStore } = await import('/src/stores/settingsStore.ts');
      useSettingsStore.setState({ isLoading: false, settings: ${saved} });
      const { useAiModelsStore } = await import('/src/stores/aiModelsStore.ts');
      window.contextTest.setCloud = cloud => useAiModelsStore.setState({ status: { linked: null, models: [], can_write: true, cloud } });
      const { SettingsModal } = await import('/src/components/settings/SettingsModal.tsx');
      const Harness = () => {
        const [category, setCategory] = React.useState('privacy');
        return React.createElement(SettingsModal, { category, onCategoryChange: setCategory, onClose() {} });
      };
      ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(Harness));
    </script></body></html>`,
    }),
  );
  await page.goto("/context-test");
  await expect(
    page.getByRole("heading", { name: "Privacy", exact: true }),
  ).toBeVisible();
}

/** The commands sent so far named `command`, with their arguments. */
async function sent(page: Page, command: string) {
  const calls: [string, unknown][] = await page.evaluate(
    () => (window as any).contextTest.calls,
  );
  return calls.filter(([name]) => name === command).map(([, args]) => args);
}

for (const platform of ["macos", "windows"]) {
  test(`${platform}: Context awareness is on by default and Screenshot recognition is off`, async ({
    page,
  }) => {
    await openPrivacy(page, platform);
    const context = page.getByRole("switch", { name: "Context awareness" });
    const screenshot = page.getByRole("switch", {
      name: "Screenshot recognition",
    });
    await expect(context).toBeChecked();
    await expect(screenshot).not.toBeChecked();
    const request =
      "plugin:macos-permissions|request_screen_recording_permission";
    expect(await sent(page, request)).toHaveLength(0);

    await screenshot.click();
    await expect(screenshot).toBeChecked();
    await expect
      .poll(() => sent(page, request))
      .toHaveLength(platform === "macos" ? 1 : 0);
    expect(await sent(page, "change_screenshot_recognition_setting")).toEqual([
      { enabled: true },
    ]);

    // Screenshot recognition is offered only while Context awareness is on.
    await context.click();
    await expect(context).not.toBeChecked();
    await expect(screenshot).toBeHidden();
    expect(await sent(page, "change_screen_vocabulary_setting")).toEqual([
      { enabled: false },
    ]);
  });
}

test("Send active window picture shows only with GPT-Realtime-2.1", async ({
  page,
}) => {
  await openPrivacy(page, "windows");
  const picture = page.getByRole("switch", {
    name: "Send active window picture",
  });
  const choose = (cloud: object) =>
    page.evaluate(
      (cloud) => (window as any).contextTest.setCloud(cloud),
      cloud,
    );
  const search = page.getByRole("combobox", { name: "Search settings" });
  const option = page.getByRole("option", { name: /active window picture/ });
  await expect(picture).toHaveCount(0);
  await choose({ speech: "openai_api", openai_realtime: false });
  await expect(picture).toHaveCount(0);
  await expect(
    page.getByText("Let Write for me read the screen"),
  ).toBeVisible();
  await search.fill("window picture");
  await expect(option).toHaveCount(0);
  await choose({ speech: "gemini_api", openai_realtime: true });
  await expect(option).toHaveCount(0);

  await choose({ speech: "openai_api", openai_realtime: true });
  await expect(option).toBeVisible();
  await search.fill("");
  await expect(picture).not.toBeChecked();
  await picture.click();
  await expect(picture).toBeChecked();
  expect(await sent(page, "change_realtime_screen_image_setting")).toEqual([
    { enabled: true },
  ]);

  // It goes with Context awareness too.
  await page.getByRole("switch", { name: "Context awareness" }).click();
  await expect(picture).toHaveCount(0);
});

test("macOS saves the choice before the asynchronous permission request", async ({
  page,
}) => {
  await openPrivacy(page, "macos");
  const screenshot = page.getByRole("switch", {
    name: "Screenshot recognition",
  });
  await screenshot.click();
  const request =
    "plugin:macos-permissions|request_screen_recording_permission";
  await expect.poll(() => sent(page, request)).toHaveLength(1);
  const calls = await page.evaluate(() =>
    (window as any).contextTest.calls.map(([command]: [string]) => command),
  );
  expect(
    calls.indexOf("change_screenshot_recognition_setting"),
  ).toBeGreaterThanOrEqual(0);
  expect(calls.indexOf("change_screenshot_recognition_setting")).toBeLessThan(
    calls.indexOf(request),
  );
  await expect(screenshot).toBeChecked();
  await screenshot.click();
  await expect(screenshot).not.toBeChecked();
  expect(await sent(page, request)).toHaveLength(1);
});

test("macOS uses an existing permission without prompting", async ({
  page,
}) => {
  await openPrivacy(page, "macos", {}, true);
  await page.getByRole("switch", { name: "Screenshot recognition" }).click();
  await expect
    .poll(() =>
      sent(page, "plugin:macos-permissions|check_screen_recording_permission"),
    )
    .toHaveLength(1);
  expect(
    await sent(
      page,
      "plugin:macos-permissions|request_screen_recording_permission",
    ),
  ).toHaveLength(0);
});

test("the explanation stays visible under the setting and describes its switch", async ({
  page,
}) => {
  await openPrivacy(page, "windows");

  const hint = page.getByText(/^Use names and spellings from the active/);
  await expect(hint).toBeVisible();
  await expect(
    page.getByRole("switch", { name: "Context awareness" }),
  ).toHaveAccessibleDescription(await hint.innerText());
});

test("learning can be disabled without disabling context awareness", async ({
  page,
}) => {
  await openPrivacy(page, "windows");
  const learn = page.getByRole("switch", { name: "Learn from corrections" });
  await expect(learn).toBeChecked();
  await learn.click();
  await expect(learn).not.toBeChecked();
  await expect(
    page.getByRole("switch", { name: "Context awareness" }),
  ).toBeChecked();
  expect(await sent(page, "change_learn_vocabulary_setting")).toEqual([
    { enabled: false },
  ]);
});

test("a saved opt-out of Context awareness is kept", async ({ page }) => {
  await openPrivacy(page, "macos", { screen_vocabulary: false });
  await expect(
    page.getByRole("switch", { name: "Context awareness" }),
  ).not.toBeChecked();
  await expect(
    page.getByRole("switch", { name: "Screenshot recognition" }),
  ).toBeHidden();
  const search = page.getByRole("combobox", { name: "Search settings" });
  await search.fill("screenshot");
  // Draw is a shortcut now: the search finds the Hotkeys row.
  await expect(page.getByRole("option", { name: /Hotkeys/ })).toBeVisible();
  await expect(
    page.getByRole("option", { name: /Screenshot recognition/ }),
  ).toBeHidden();
  await search.fill("screen vocabulary");
  await expect(
    page.getByRole("option", { name: /Context awareness/ }),
  ).toBeVisible();
});

test("Linux offers no screen capture settings", async ({ page }) => {
  await openPrivacy(page, "linux");
  await page.getByRole("button", { name: "Hotkeys", exact: true }).click();
  await expect(page.getByRole("heading", { name: "Draw" })).toHaveCount(0);
  await page.getByRole("button", { name: "Privacy" }).click();
  await expect(
    page.getByRole("switch", { name: "Context awareness" }),
  ).toBeHidden();
  await expect(
    page.getByRole("switch", { name: "Screenshot recognition" }),
  ).toBeHidden();
});

for (const platform of ["macos", "windows"]) {
  test(`${platform}: Draw is a shortcut under Hands-free, and Always paste and send sits under Paste and send`, async ({
    page,
  }) => {
    await openPrivacy(page, platform, {
      bindings: {
        hands_free: { id: "hands_free", current_binding: "ctrl+space" },
        draw: { id: "draw", current_binding: "shift" },
        paste_and_send: { id: "paste_and_send", current_binding: "" },
      },
    });
    await page.getByRole("button", { name: "Hotkeys", exact: true }).click();
    const titles = await page
      .getByRole("dialog")
      .locator("[data-setting-row] h3")
      .allTextContents();
    const expected = [
      "Push to talk",
      "Hands-free",
      "Draw",
      "Cancel",
      "Stop phrase",
      "Show or hide TalkMate Bar",
      "Paste and send",
      "Always paste and send",
    ];
    expect(titles.slice(0, expected.length)).toEqual(expected);
    const always = page.getByRole("switch", { name: "Always paste and send" });
    await expect(always).not.toBeChecked();
    await always.click();
    expect(await sent(page, "change_auto_submit_setting")).toEqual([
      { enabled: true },
    ]);
    expect(await sent(page, "change_screenshot_recognition_setting")).toEqual(
      [],
    );
  });
}
