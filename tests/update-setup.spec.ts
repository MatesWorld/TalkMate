import { test, expect, type Page } from "@playwright/test";

interface Launch {
  versions: string[];
  seen: string;
  readiness: string;
  revealed?: boolean;
}

/** Mounts the update setup gate for app version 1.0.29 with mocked natives.
 * `window.renderGate(revealed)` re-renders it, as App does on reveal. */
async function launch(
  page: Page,
  { versions, seen, readiness, revealed = true }: Launch,
) {
  await page.addInitScript(
    ({ readiness, seen }) => {
      let nextId = 1;
      const callbacks = new Map<number, (event: unknown) => void>();
      const listeners = new Map<number, { event: string; handler: number }>();
      const native = {
        readiness,
        calls: [] as { command: string; args: any }[],
        setReadiness(status: string) {
          native.readiness = status;
          for (const [id, listener] of listeners) {
            if (listener.event === "model-readiness-changed")
              callbacks.get(listener.handler)?.({ id, event: listener.event });
          }
        },
      };
      Object.assign(window, {
        native,
        __TAURI_OS_PLUGIN_INTERNALS__: { os_type: "macos" },
        __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
        __TAURI_INTERNALS__: {
          metadata: { currentWindow: { label: "main" } },
          transformCallback(callback: (event: unknown) => void) {
            const id = nextId++;
            callbacks.set(id, callback);
            return id;
          },
          async invoke(command: string, args: any) {
            native.calls.push({ command, args });
            if (command === "plugin:event|listen") {
              const id = nextId++;
              listeners.set(id, args);
              return id;
            }
            if (command === "plugin:app|version") return "1.0.29";
            if (command === "get_app_settings")
              return {
                app_language: "en",
                bindings: {},
                update_setup_seen_version: seen,
              };
            if (command === "get_dictation_readiness") return native.readiness;
            if (command === "retry_dictation_models")
              native.setReadiness("preparing");
            return null;
          },
        },
      });
    },
    { readiness, seen },
  );
  await page.route("**/update-setup-test", (route) =>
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
      const { UpdateSetupGate } = await import('/src/components/update-setup/UpdateSetupGate.tsx');
      const root = ReactDOM.createRoot(document.getElementById('root'));
      window.renderGate = (revealed) => root.render(
        React.createElement(UpdateSetupGate, { revealed, versions: ${JSON.stringify(versions)} }),
      );
      window.renderGate(${revealed});
    </script></body></html>`,
    }),
  );
  await page.goto("/update-setup-test");
}

const calls = (page: Page, command: string) =>
  page.evaluate(
    (command) =>
      (window as any).native.calls
        .filter((call: { command: string }) => call.command === command)
        .map((call: { args: any }) => call.args),
    command,
  );

test(
  "a listed update shows setup until it finishes, without saying what runs",
  { tag: "@webkit" },
  async ({ page }) => {
    await launch(page, {
      versions: ["1.0.29"],
      seen: "1.0.28",
      readiness: "preparing",
    });
    const dialog = page.getByRole("dialog");
    await expect(dialog).toContainText("Setting things up");
    await expect(dialog).toContainText("Threading the needle…");
    expect(
      await calls(page, "change_update_setup_seen_version_setting"),
    ).toEqual([{ version: "1.0.29" }]);

    await page.evaluate(() => (window as any).native.setReadiness("failed"));
    await expect(dialog).toContainText("Couldn't load the AI models");
    await page.getByRole("button", { name: "Try again", exact: true }).focus();
    await page.keyboard.press("Enter");
    await expect(dialog).toContainText("Setting things up");
    // The footer button hides while preparing; focus stays in the dialog.
    await expect(dialog).toBeFocused();

    await page.evaluate(() => (window as any).native.setReadiness("ready"));
    await expect(dialog).toContainText("All sewn up");
    await page.getByRole("button", { name: "Done", exact: true }).click();
    await expect(dialog).toHaveCount(0);
  },
);

for (const { name, launchWith, marksSeen } of [
  {
    name: "a release that isn't listed",
    launchWith: { versions: [], seen: "1.0.28", readiness: "preparing" },
    marksSeen: false,
  },
  {
    name: "a listed release already seen",
    launchWith: {
      versions: ["1.0.29"],
      seen: "1.0.29",
      readiness: "preparing",
    },
    marksSeen: false,
  },
  {
    name: "setup that already finished",
    launchWith: { versions: ["1.0.29"], seen: "", readiness: "ready" },
    marksSeen: true,
  },
]) {
  test(`no setup modal for ${name}`, async ({ page }) => {
    await launch(page, launchWith);
    await expect.poll(() => calls(page, "plugin:app|version")).toHaveLength(1);
    if (marksSeen)
      await expect
        .poll(() => calls(page, "get_dictation_readiness"))
        .toHaveLength(1);
    await page.waitForTimeout(200);
    await expect(page.getByRole("dialog")).toHaveCount(0);
    expect(
      (await calls(page, "change_update_setup_seen_version_setting")).length,
    ).toBe(marksSeen ? 1 : 0);
  });
}

test("a window launched hidden decides once it's shown", async ({ page }) => {
  await launch(page, {
    versions: ["1.0.29"],
    seen: "1.0.28",
    readiness: "preparing",
    revealed: false,
  });
  // The gate mounts once its modules load. Before that, "it did nothing"
  // would pass without testing anything.
  await page.waitForFunction(() => "renderGate" in window);
  await page.waitForTimeout(300);
  expect(await calls(page, "plugin:app|version")).toHaveLength(0);
  await expect(page.getByRole("dialog")).toHaveCount(0);

  await page.evaluate(() => (window as any).renderGate(true));
  await expect(page.getByRole("dialog")).toContainText("Setting things up");
});
