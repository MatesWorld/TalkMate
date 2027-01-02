import { reactBoot } from "./reactBoot";
import { test, expect, type Page } from "@playwright/test";
import { aiModelsStatus } from "./aiModels";

function setHotkeys(page: Page, actions: Record<string, string[]>) {
  return page.addInitScript((actions) => {
    (window as any).testBindings = Object.fromEntries(
      Object.entries(actions).flatMap(([action, bindings]) =>
        ["", "_2", "_3"].map((suffix, index) => {
          const id = action + suffix;
          return [id, { id, name: id, current_binding: bindings[index] ?? "" }];
        }),
      ),
    );
  }, actions);
}
function setWriting(page: Page, canWrite: boolean) {
  return page.evaluate(
    (status) => (window as any).settingsSearchTest.setModels(status),
    { ...aiModelsStatus(), can_write: canWrite },
  );
}

/** Mounts Settings on General and records closes. */
async function openSettings(page: Page, platform = "macos", version = "14.2") {
  await page.addInitScript(
    ({ platform, version }) => {
      const callbacks = new Map<number, (event: unknown) => void>();
      const listeners = new Map<string, number[]>();
      let nextId = 0;
      // Records commands; a test can hold the native stop back with `stopGate`.
      const harness = {
        closed: 0,
        failRecorder: false,
        sound: null as string | null,
        calls: [] as [string, any][],
        stopGate: null as Promise<void> | null,
        emit(event: string, payload: unknown) {
          for (const handler of listeners.get(event) ?? [])
            callbacks.get(handler)?.({ event, payload });
        },
      };
      Object.assign(window, {
        settingsSearchTest: harness,
        __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
        __TAURI_OS_PLUGIN_INTERNALS__: { platform, version, os_type: platform },
        __TAURI_INTERNALS__: {
          transformCallback: (callback: (event: unknown) => void) => {
            callbacks.set(++nextId, callback);
            return nextId;
          },
          invoke: async (command: string, args: any) => {
            if (command === "plugin:event|listen") {
              if (args.event === "handy-keys-event" && harness.failRecorder)
                throw "Recorder unavailable";
              listeners.set(args.event, [
                ...(listeners.get(args.event) ?? []),
                args.handler,
              ]);
              return args.handler;
            }
            if (command === "plugin:event|unlisten") {
              listeners.set(
                args.event,
                (listeners.get(args.event) ?? []).filter(
                  (id) => id !== args.eventId,
                ),
              );
              return null;
            }
            harness.calls.push([command, args]);
            if (command === "stop_handy_keys_recording" && harness.stopGate)
              await harness.stopGate;
            if (command === "change_dictation_sound_setting") {
              harness.sound = args.sound;
            }
            return null;
          },
        },
      });
    },
    { platform, version },
  );
  await page.route("**/settings-search-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html><body><div id="root"></div><script type="module">
      ${reactBoot}
      const { useSettingsStore } = await import('/src/stores/settingsStore.ts');
      const { useAiModelsStore } = await import('/src/stores/aiModelsStore.ts');
      window.settingsSearchTest.setModels = status => useAiModelsStore.setState({ status });
      useSettingsStore.setState({ isLoading: false, settings: { app_language: 'en', overlay_style: 'minimal', bindings: window.testBindings } });
      window.settingsSearchTest.setBindings = changed => useSettingsStore.setState(state => ({ settings: { ...state.settings, bindings: { ...state.settings.bindings, ...changed } } }));
      const { AppToaster } = await import('/src/components/AppToaster.tsx');
      const { SettingsModal } = await import('/src/components/settings/SettingsModal.tsx');
      const Harness = () => {
        const [category, setCategory] = React.useState('general');
        return React.createElement(SettingsModal, { category, onCategoryChange: setCategory, onClose() { window.settingsSearchTest.closed++; } });
      };
      ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(React.Fragment, null, React.createElement(Harness), React.createElement(AppToaster)));
    </script></body></html>`,
    }),
  );
  await page.goto("/settings-search-test");
  await expect(page.getByRole("heading", { name: "General" })).toBeVisible();
}

for (const [platform, version, muffle] of [
  ["windows", "11", false],
  ["macos", "14.1", false],
  ["macos", "14.2", true],
] as const) {
  test(`dictation playback choices on ${platform} ${version}`, async ({
    page,
  }) => {
    await openSettings(page, platform, version);
    await page.getByRole("combobox", { name: "Search settings" }).fill("music");
    await page.keyboard.press("Enter");
    const picker = page.getByLabel("Background audio", { exact: true });
    await expect(picker).toHaveText("Keep playing");
    await picker.click();
    await expect(page.getByRole("option")).toHaveText(
      muffle
        ? ["Keep playing", "Lower", "Muffle", "Mute"]
        : ["Keep playing", "Lower", "Mute"],
    );
    const choice = muffle ? "Muffle" : "Lower";
    await page.getByRole("option", { name: choice }).click();
    await expect(picker).toHaveText(choice);
    expect(
      await page.evaluate(() => (window as any).settingsSearchTest.sound),
    ).toBe(choice.toLowerCase());
  });
}

for (const [theme, primary, muted] of [
  ["light", "rgb(28, 28, 28)", "rgb(107, 107, 107)"],
  ["dark", "rgb(253, 252, 252)", "rgb(168, 165, 165)"],
] as const) {
  test(`sidebar icons and labels follow the selection in ${theme} mode`, async ({
    page,
  }) => {
    await page.emulateMedia({ colorScheme: theme });
    await openSettings(page);
    const sidebar = page.getByRole("navigation");
    const checkItem = async (name: string, color: string) => {
      const item = sidebar.getByRole("button", { name, exact: true });
      await expect(item.getByText(name, { exact: true })).toHaveCSS(
        "color",
        color,
      );
      await expect(item.locator("svg")).toHaveCSS("color", color);
    };
    await checkItem("General", primary);
    await checkItem("Hotkeys", muted);
    await sidebar.getByRole("button", { name: "Hotkeys" }).click();
    await checkItem("General", muted);
    await checkItem("Hotkeys", primary);
  });
}

test(
  "search finds a setting and opens it on its page",
  { tag: "@webkit" },
  async ({ page }) => {
    await openSettings(page);
    const search = page.getByRole("combobox", { name: "Search settings" });

    // "/" focuses the field. The click gives the page keyboard focus first.
    await page.getByRole("heading", { name: "General" }).click();
    await page.keyboard.press("/");
    await expect(search).toBeFocused();

    // A keyword finds a row whose label lacks it.
    await search.fill("period");
    const result = page.getByRole("option", {
      name: /End with a full stop/,
    });
    await expect(result).toHaveAttribute("aria-selected", "true");

    // Enter opens the row's page and flashes the row.
    await page.keyboard.press("Enter");
    await expect(
      page.getByRole("heading", { name: "Dictation", exact: true }),
    ).toBeVisible();
    await expect(
      page.locator("[data-setting-row].setting-row-flash"),
    ).toContainText("End with a full stop");
    await expect(search).toHaveValue("");
  },
);

test("the Community Licence opens offline and the daily count leads to the privacy policy", async ({
  page,
}) => {
  await openSettings(page);
  await page.context().setOffline(true);
  const search = page.getByRole("combobox", { name: "Search settings" });
  await search.fill("licence");
  await page.keyboard.press("Enter");
  const row = page
    .locator("[data-setting-row]")
    .filter({ hasText: "Community Licence" });
  await row.getByRole("button", { name: "View" }).click();
  const terms = page.getByRole("dialog", { name: "Community Licence" });
  await expect(terms).toContainText("including paid client work");
  await expect(
    terms.getByRole("button", { name: "Email support" }),
  ).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(terms).toBeHidden();
  await search.fill("daily count");
  await page.keyboard.press("Enter");
  const privacy = page
    .locator("[data-setting-row]")
    .filter({ hasText: "Privacy policy" });
  await expect(privacy.getByRole("button", { name: "View" })).toBeVisible();
});

test("Escape clears the search before it closes Settings", async ({ page }) => {
  await openSettings(page);
  const search = page.getByRole("combobox", { name: "Search settings" });
  await search.fill("zzz");
  await expect(page.getByText("No settings found")).toBeVisible();

  await page.keyboard.press("Escape");
  await expect(search).toHaveValue("");
  await expect(page.getByRole("button", { name: "Dictation" })).toBeVisible();
  expect(
    await page.evaluate(() => (window as any).settingsSearchTest.closed),
  ).toBe(0);

  await page.keyboard.press("Escape");
  expect(
    await page.evaluate(() => (window as any).settingsSearchTest.closed),
  ).toBe(1);
});

test("search reveals a row on the AI Models page", async ({ page }) => {
  await openSettings(page);
  await page
    .getByRole("combobox", { name: "Search settings" })
    .fill("speech model");
  await page.keyboard.press("Enter");
  await expect(page.getByRole("heading", { name: "AI Models" })).toBeVisible();
  await expect(
    page.locator("[data-setting-row].setting-row-flash"),
  ).toContainText("Speech");
});

test("language search follows the speech model and opens its language picker row", async ({
  page,
}) => {
  await openSettings(page);
  const search = page.getByRole("combobox", { name: "Search settings" });
  const local = aiModelsStatus({
    languages: { fluid_speech_pro: ["en", "de"] },
  });
  const setModels = (status: typeof local & { cloud?: { speech: string } }) =>
    page.evaluate(
      (next) => (window as any).settingsSearchTest.setModels(next),
      status,
    );
  await setModels(aiModelsStatus());
  await search.fill("auto-detect");
  await expect(page.getByText("No settings found")).toBeVisible();
  await setModels(local);
  const result = page.getByRole("option", { name: /Dictation languages/ });
  await expect(result).toBeVisible();
  await setModels({ ...local, cloud: { speech: "codex" } });
  await expect(result).toHaveCount(0);
  await setModels(local);
  await result.click();
  await expect(page.locator(".setting-row-flash h3")).toHaveText(
    "Dictation languages",
  );
});

test(
  "mouse side buttons set for Push to talk automatically appear under Hands-free",
  { tag: "@webkit" },
  async ({ page }) => {
    await page.addInitScript(() => {
      (window as any).testBindings = {
        push_to_talk: { id: "push_to_talk", current_binding: "mousex1" },
        push_to_talk_2: { id: "push_to_talk_2", current_binding: "mousex2" },
        push_to_talk_3: {
          id: "push_to_talk_3",
          current_binding: "ctrl+mousemiddle",
        },
        hands_free: { id: "hands_free", current_binding: "ctrl+space" },
      };
    });
    await openSettings(page, "windows", "11");
    await page.getByRole("button", { name: "Hotkeys", exact: true }).click();

    const handsFree = page
      .getByRole("heading", { name: "Hands-free" })
      .locator("../..");
    await expect(handsFree.getByText("Double-tap")).toHaveCount(2);
    // Read-only Double-tap fields keep the usual 188 by 34.
    for (const field of await handsFree
      .getByText("Double-tap")
      .locator("..")
      .all()) {
      const box = (await field.boundingBox())!;
      expect([Math.round(box.width), Math.round(box.height)]).toEqual([
        188, 34,
      ]);
    }
    await expect(handsFree.locator("kbd")).toHaveText([
      /mousex1/i,
      /mousex2/i,
      "Ctrl",
      "Space",
    ]);
    await expect(
      handsFree.getByRole("button", { name: "Change hotkey Ctrl Space" }),
    ).toHaveCount(1);
  },
);

test(
  "each action takes up to three shortcuts in same-size fields with Add beside them",
  { tag: "@webkit" },
  async ({ page }) => {
    await setHotkeys(page, {
      push_to_talk: ["alt_left"],
      hands_free: [],
      write_for_me: ["ctrl+alt+w", "f13", "f14"],
      draw: [],
      cancel: ["escape"],
      paste_last_dictation: ["ctrl+alt+v"],
    });
    await openSettings(page, "windows", "11");
    await setWriting(page, true);
    await page.getByRole("button", { name: "Hotkeys", exact: true }).click();
    const row = (name: string) => page.getByRole("group", { name });
    const push = row("Push to talk");
    const write = row("Write for me");
    await expect(page.getByText("Press while dictating.")).toHaveCount(0);

    // Fields are 188 by 34 and line up whether or not Add shows.
    const pushField = push.getByRole("button", {
      name: "Change hotkey Left Alt",
    });
    const writeField = write
      .getByRole("button", { name: /^Change hotkey/ })
      .first();
    const [a, b] = [
      await pushField.boundingBox(),
      await writeField.boundingBox(),
    ];
    expect(a!.height).toBeLessThanOrEqual(34);
    // Fields start at the same place, as Add keeps its space when hidden.
    expect(a!.x).toBeCloseTo(b!.x, 0);
    await expect(write.locator("kbd")).toHaveCount(5);
    await expect(
      write.getByRole("button", { name: "Add another hotkey" }),
    ).toHaveCount(0);

    // The last dictation shortcut and Cancel's only key cannot be removed.
    await expect(
      push.getByRole("button", { name: "Remove hotkey" }),
    ).toHaveCount(0);
    await expect(
      row("Cancel").getByRole("button", { name: "Remove hotkey" }),
    ).toHaveCount(0);
    await expect(
      write.getByRole("button", { name: "Remove hotkey" }),
    ).toHaveCount(3);
    await expect(row("Hands-free")).toContainText("Click to add a hotkey");

    // Add records into a new empty field; a press elsewhere cancels it.
    await push.getByRole("button", { name: "Add another hotkey" }).click();
    await expect(push.getByRole("status")).toHaveText("Press a hotkey");
    await expect(
      push.getByRole("button", { name: "Add another hotkey" }),
    ).toBeVisible();
    await page.getByRole("heading", { name: "Hotkeys", exact: true }).click();
    await expect(push.getByRole("status")).toHaveCount(0);
    await expect(push.locator("kbd")).toHaveCount(1);

    // An action with no shortcut records its first in the field, without Add.
    const draw = row("Draw");
    await expect(
      draw.getByRole("button", { name: "Add another hotkey" }),
    ).toHaveCount(0);
    await draw.getByRole("button", { name: "Click to add a hotkey" }).click();
    await expect(draw.getByRole("status")).toHaveText("Press a hotkey");
    await expect(draw).not.toContainText("Click to add a hotkey");
  },
);

test(
  "long shortcuts show every key at rest, with Change and Remove over the end on hover",
  { tag: "@webkit" },
  async ({ page }) => {
    await setHotkeys(page, {
      push_to_talk: ["ctrl+super+space"],
      hands_free: ["alt+shift+v"],
      write_for_me: ["ctrl+alt+shift+super+f13"],
    });
    await openSettings(page, "windows", "11");
    await setWriting(page, true);
    await page.getByRole("button", { name: "Hotkeys", exact: true }).click();
    const row = (name: string) => page.getByRole("group", { name });
    const size = async (field: import("@playwright/test").Locator) => {
      const box = (await field.boundingBox())!;
      return [Math.round(box.width), Math.round(box.height)];
    };

    for (const [name, keys] of [
      ["Push to talk", "Ctrl Windows Space"],
      ["Hands-free", "Alt Shift V"],
    ] as const) {
      const keysButton = row(name).getByRole("button", {
        name: `Change hotkey ${keys}`,
      });
      const field = keysButton.locator("..");
      expect(await size(field)).toEqual([188, 34]);
      const box = (await field.boundingBox())!;
      // Every keycap shows in full, and the hidden buttons cover none of them.
      for (const key of await keysButton.locator("kbd").all()) {
        const cap = (await key.boundingBox())!;
        expect(cap.x + cap.width).toBeLessThanOrEqual(box.x + box.width - 4);
      }
      await expect(keysButton).not.toHaveAttribute("data-tip");
      const change = field.getByRole("button", {
        name: "Change hotkey",
        exact: true,
      });
      const actions = change.locator("..");
      await expect(actions).toHaveCSS("opacity", "0");
      await field.hover();
      await expect(actions).toHaveCSS("opacity", "1");
    }
    await expect(
      row("Push to talk").getByRole("img", { name: "Windows" }),
    ).toBeVisible();

    // A shortcut too long for the field keeps its full name and shows it in a tip.
    const long = row("Write for me").getByRole("button", {
      name: "Change hotkey Ctrl Alt Shift Windows F13",
    });
    expect(await size(long.locator(".."))).toEqual([188, 34]);
    await expect(long).toHaveAttribute(
      "data-tip",
      /Ctrl \+ Alt \+ Shift \+ Win \+ F13/,
    );

    // Recording and the read-only Double-tap keep the same size.
    await row("Hands-free")
      .getByRole("button", { name: "Change hotkey", exact: true })
      .click();
    const status = row("Hands-free").getByRole("status");
    await expect(status).toHaveText("Press a hotkey");
    expect(await size(status.locator(".."))).toEqual([188, 34]);
  },
);

test("recording takes mouse buttons and modifiers, cancels cleanly and survives switching fields", async ({
  page,
}) => {
  await setHotkeys(page, {
    push_to_talk: ["alt_left"],
    hands_free: ["ctrl+space"],
    write_for_me: ["w"],
    cancel: ["escape"],
  });
  await openSettings(page, "windows", "11");
  await setWriting(page, true);
  await page.getByRole("button", { name: "Hotkeys", exact: true }).click();
  const row = (name: string) => page.getByRole("group", { name });
  const push = row("Push to talk");
  const add = push.getByRole("button", { name: "Add another hotkey" });
  await expect(page.getByText("Press while dictating.")).toBeVisible();
  const status = push.getByRole("status");
  const key = (payload: object) =>
    page.evaluate(
      (payload) =>
        (window as any).settingsSearchTest.emit("handy-keys-event", payload),
      { modifiers: [], key: null, hotkey_string: "", ...payload },
    );
  const calls = (command: string) =>
    page.evaluate(
      (command) =>
        (window as any).settingsSearchTest.calls.filter(
          ([name]: [string]) => name === command,
        ),
      command,
    );
  const started = async () =>
    (await calls("start_handy_keys_recording")).length;
  const saved = async () =>
    (await calls("set_shortcut")).map(([, args]: [string, any]) => [
      args.id,
      args.binding,
    ]);

  await page.evaluate(() => {
    (window as any).settingsSearchTest.failRecorder = true;
  });
  await add.click();
  await expect(
    page.getByLabel("Notifications").getByText(/Recorder unavailable/),
  ).toBeVisible();
  await expect(status).toHaveCount(0);
  expect(await started()).toBe(0);
  const search = page.getByRole("combobox", { name: "Search settings" });
  await search.pressSequentially("test");
  await expect(search).toHaveValue("test");
  await page.keyboard.press("Escape");
  await page.evaluate(() => {
    (window as any).settingsSearchTest.failRecorder = false;
  });

  // A middle or side button pressed over Add is the shortcut, not a cancel.
  await add.click();
  await expect(status).toHaveText("Press a hotkey");
  await expect.poll(started).toBe(1);
  for (const button of [1, 3, 4])
    await add.dispatchEvent("pointerdown", { button, bubbles: true });
  await expect(status).toBeVisible();
  await key({ key: "mousex1", is_key_down: true, hotkey_string: "mousex1" });
  await key({ key: "mousex1", is_key_down: false, hotkey_string: "mousex1" });
  await expect(status).toHaveCount(0);
  await expect.poll(saved).toEqual([["push_to_talk_2", "mousex1"]]);

  // Modifiers alone commit on release.
  await add.click();
  await expect.poll(started).toBe(2);
  await key({ modifiers: ["ctrl", "shift"], is_key_down: true });
  await key({ modifiers: [], is_key_down: false });
  await expect(status).toHaveCount(0);
  await expect.poll(saved).toHaveLength(2);
  expect((await saved())[1]).toEqual(["push_to_talk_2", "ctrl+shift"]);

  // Escape cancels an empty slot without saving anything.
  await add.click();
  await expect.poll(started).toBe(3);
  await key({ key: "escape", is_key_down: true, hotkey_string: "escape" });
  await expect(status).toHaveCount(0);
  await expect(push.locator("kbd")).toHaveCount(1);

  // Cancel and Close take Escape, so Tab cancels them and is never saved.
  const cancel = row("Cancel");
  await cancel
    .getByRole("button", { name: "Change hotkey", exact: true })
    .click({ force: true });
  await expect(cancel.getByRole("status")).toBeVisible();
  await page.keyboard.press("Tab");
  await expect(cancel.getByRole("status")).toHaveCount(0);
  await cancel
    .getByRole("button", { name: "Change hotkey", exact: true })
    .click({ force: true });
  await expect(cancel.getByRole("status")).toBeVisible();
  await key({ key: "tab", is_key_down: true, hotkey_string: "tab" });
  await key({ key: "tab", is_key_down: false, hotkey_string: "tab" });
  await expect(cancel.getByRole("status")).toHaveCount(0);
  await expect.poll(saved).toHaveLength(2);

  // A slow stop from one field neither cancels the next nor crosses its start.
  await page.evaluate(() => {
    const harness = (window as any).settingsSearchTest;
    harness.stopGate = new Promise<void>((resolve) => {
      harness.releaseStop = resolve;
    });
  });
  await add.click();
  await expect(status).toBeVisible();
  const before = await started();
  const write = row("Write for me");
  await write
    .getByRole("button", { name: "Change hotkey", exact: true })
    .click({ force: true });
  await expect(write.getByRole("status")).toBeVisible();
  await expect(status).toHaveCount(0);
  expect(await started()).toBe(before);
  await page.evaluate(() => {
    const harness = (window as any).settingsSearchTest;
    harness.stopGate = null;
    harness.releaseStop();
  });
  await expect.poll(started).toBe(before + 1);
  await expect(write.getByRole("status")).toBeVisible();
  await key({ key: "f13", is_key_down: true, hotkey_string: "f13" });
  await key({ key: "f13", is_key_down: false, hotkey_string: "f13" });
  await expect.poll(saved).toHaveLength(3);
  expect((await saved())[2]).toEqual(["write_for_me", "f13"]);
});

test("typing shortcuts default to Space and each mode updates the local setting", async ({
  page,
}) => {
  await openSettings(page, "windows", "11");
  await page
    .getByRole("combobox", { name: "Search settings" })
    .fill("expand on space");
  await page.keyboard.press("Enter");
  await expect(page.locator(".setting-row-flash h3")).toHaveText(
    "Shortcuts as you type",
  );
  const picker = page.getByRole("combobox", { name: "Shortcuts as you type" });
  await expect(picker).toHaveText("Expand on Space");
  for (const label of ["Suggest only", "Off", "Expand on Space"]) {
    await picker.click();
    await page.getByRole("option", { name: label, exact: true }).click();
    await expect(picker).toHaveText(label);
  }
  const modes = await page.evaluate(() =>
    (window as any).settingsSearchTest.calls
      .filter(
        ([command]: [string]) => command === "change_typed_shortcuts_setting",
      )
      .map(([, args]: [string, { mode: string }]) => args.mode),
  );
  expect(modes).toEqual(["suggest_only", "off", "expand_on_space"]);
});

test("Paste and send opens the Pasting section", async ({ page }) => {
  await openSettings(page, "windows", "11");
  await page
    .getByRole("combobox", { name: "Search settings" })
    .fill("paste and send");
  await page.keyboard.press("Enter");
  await expect(page.locator(".setting-row-flash h3")).toHaveText(
    "Paste and send",
  );
  await expect(page.getByRole("heading", { name: "Pasting" })).toBeVisible();
});

for (const [platform, hold, label] of [
  ["windows", "alt_left", "Left Alt"],
  ["macos", "option", "⌥ Opt"],
] as const) {
  test(
    `the TalkMate Bar hotkey stays on offer while the bar is hidden on ${platform}`,
    { tag: "@webkit" },
    async ({ page }) => {
      await setHotkeys(page, {
        push_to_talk: [hold],
        toggle_talkmate_bar: [`${hold}+b`],
      });
      await openSettings(page, platform);
      const visibility = page.getByRole("switch", {
        name: "Show between dictations",
      });
      await expect(visibility).toBeChecked();
      await visibility.click();
      await expect(page.getByText("Screen edge")).toHaveCount(0);

      await page
        .getByRole("combobox", { name: "Search settings" })
        .fill("bar hotkey");
      await page.keyboard.press("Enter");
      const row = page.getByRole("group", {
        name: "Show or hide TalkMate Bar",
      });
      await expect(row.locator("kbd")).toHaveText([label, "B"]);
      await expect(row.getByRole("switch")).toHaveCount(0);
      await expect(
        row.getByRole("button", { name: "Remove hotkey" }),
      ).toHaveCount(1);
      await page.getByRole("button", { name: "General", exact: true }).click();
      await visibility.click();
      await expect(visibility).toBeChecked();
      await expect(
        page.getByText("Screen edge", { exact: true }),
      ).toBeVisible();
      expect(
        await page.evaluate(() =>
          (window as any).settingsSearchTest.calls
            .filter(
              ([command]: [string]) =>
                command === "change_show_talkmate_bar_setting",
            )
            .map(([, args]: [string, { enabled: boolean }]) => args.enabled),
        ),
      ).toEqual([false, true]);
    },
  );
}

test("writing controls follow the connection while Settings is open", async ({
  page,
}) => {
  await openSettings(page);
  await page.getByRole("button", { name: "Hotkeys", exact: true }).click();
  const write = page.getByRole("group", { name: "Write for me" });
  await expect(write).toHaveCount(0);
  await setWriting(page, true);
  await expect(write).toBeVisible();
  await setWriting(page, false);
  await expect(write).toHaveCount(0);
  const search = page.getByRole("combobox", { name: "Search settings" });
  await search.fill("write for me");
  const results = page.getByRole("option", { name: /Write for me/ });
  await expect(results).toHaveCount(0);
  await setWriting(page, true);
  await expect(results).toHaveCount(2);
  await setWriting(page, false);
  await expect(results).toHaveCount(0);
});

test("Reset to default shows only once a hotkey differs from its default", async ({
  page,
}) => {
  const binding = (id: string, keys: string, saved = keys) => ({
    [id]: { id, name: id, default_binding: keys, current_binding: saved },
  });
  await page.addInitScript(
    (bindings) => ((window as any).testBindings = bindings),
    {
      ...binding("push_to_talk", "ctrl+super"),
      ...binding("push_to_talk_2", ""),
      ...binding("hands_free", "ctrl+space"),
    },
  );
  await openSettings(page, "windows", "11");
  await page.getByRole("button", { name: "Hotkeys", exact: true }).click();
  await expect(page.getByRole("group", { name: "Push to talk" })).toBeVisible();
  const reset = page.getByRole("button", { name: "Reset to default" });
  await expect(reset).toHaveCount(0);
  const change = (bindings: object) =>
    page.evaluate((bindings) => {
      (window as any).settingsSearchTest.setBindings(bindings);
    }, bindings);
  // Another key, a removed one, one more and a double-tap each count.
  for (const one of [
    binding("hands_free", "ctrl+space", "f13"),
    binding("hands_free", "ctrl+space", ""),
    binding("push_to_talk_2", "", "f13"),
    {
      hands_free: {
        ...binding("hands_free", "ctrl").hands_free,
        double_tap: true,
      },
    },
  ]) {
    await change(one);
    await expect(reset).toBeVisible();
    await change({
      ...binding("push_to_talk_2", ""),
      ...binding("hands_free", "ctrl+space"),
    });
    await expect(reset).toHaveCount(0);
  }
});

test("Write for me is found by name and sits below the dictation shortcuts", async ({
  page,
}) => {
  await openSettings(page, "windows", "11");
  await setWriting(page, true);
  await page
    .getByRole("combobox", { name: "Search settings" })
    .fill("write for me");
  await page.keyboard.press("Enter");
  await expect(page.locator(".setting-row-flash h3")).toHaveText(
    "Write for me",
  );
  const cards = page.locator("[data-setting-row] h3");
  const titles = await cards.allTextContents();
  expect(titles).toContain("Hands-free");
  expect(titles).toContain("Write for me");
  expect(titles.indexOf("Write for me")).toBeGreaterThan(
    titles.indexOf("Hands-free"),
  );
});

test("search opens the shortcuts for pasting a dictation or clipboard entry", async ({
  page,
}) => {
  await openSettings(page);
  await page
    .getByRole("combobox", { name: "Search settings" })
    .fill("paste last clipboard");
  await page.keyboard.press("Enter");
  for (const name of ["Paste last dictation", "Paste last clipboard entry"]) {
    await expect(page.getByRole("heading", { name })).toBeVisible();
  }
});

test("the six categories keep sharing under Devices and About in the footer", async ({
  page,
}) => {
  await openSettings(page, "windows", "11");
  const nav = page.getByRole("navigation");
  await expect(
    nav.getByRole("button").filter({
      hasText:
        /^(General|Dictation|Hotkeys|AI Models|Devices|Privacy|Preferences|About)$/,
    }),
  ).toHaveText([
    "General",
    "Dictation",
    "Hotkeys",
    "AI Models",
    "Devices",
    "Privacy",
  ]);
  await page
    .getByRole("combobox", { name: "Search settings" })
    .fill("share models");
  await page.keyboard.press("Enter");
  await expect(
    page.getByRole("heading", { name: "Devices", exact: true }),
  ).toBeVisible();
  await expect(page.locator(".setting-row-flash h3")).toHaveText(
    "Network access",
  );
  await nav
    .getByRole("button", { name: "About TalkMate", exact: true })
    .click();
  await expect(
    page.getByRole("heading", { name: "About", exact: true }),
  ).toBeVisible();
});
