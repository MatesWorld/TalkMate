import { test, expect, type Page } from "@playwright/test";

/** The native side: whether TalkMate is paused, and the calls made. */
async function mockNative(
  page: Page,
  paused: boolean,
  shows: "Home" | "Banner" = "Home",
) {
  await page.addInitScript((paused) => {
    let nextId = 1;
    const callbacks = new Map<number, (event: unknown) => void>();
    const listeners = new Map<number, { event: string; handler: number }>();
    const emit = (event: string, payload: unknown) => {
      for (const [id, listener] of listeners) {
        if (listener.event === event)
          callbacks.get(listener.handler)?.({ id, event, payload });
      }
    };
    const native = {
      paused,
      calls: [] as { command: string; args: unknown }[],
      // The tray's Pause and Resume rows.
      setPaused(next: boolean) {
        native.paused = next;
        emit("talkmate-paused-changed", next);
      },
    };
    Object.assign(window, {
      native,
      __TAURI_OS_PLUGIN_INTERNALS__: { os_type: "windows" },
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
          if (command === "plugin:event|unlisten")
            listeners.delete(args.eventId);
          if (command === "get_paused") return native.paused;
          if (command === "set_paused") native.setPaused(args.paused);
          if (command === "get_dictation_readiness") return "ready";
          if (command === "get_history_entries")
            return {
              entries: [
                {
                  id: 1,
                  file_name: "recording.wav",
                  timestamp: 1788000000,
                  transcription_text: "Saved speech",
                  post_processed_text: null,
                },
              ],
              has_more: false,
            };
          return null;
        },
      },
    });
  }, paused);
  await page.route("**/pause-test", (route) =>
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
      useSettingsStore.setState({ isLoading: false, settings: {
        push_to_talk: true,
        bindings: { push_to_talk: { current_binding: 'alt' } }
      } });
      const { default: PausedBanner } = await import('/src/components/PausedBanner.tsx');
      const { HomeScreen } = await import('/src/components/home/HomeScreen.tsx');
      ReactDOM.createRoot(document.getElementById('root')).render(
        React.createElement(React.StrictMode, null,
          React.createElement(${shows === "Home" ? "HomeScreen" : "PausedBanner"})));
    </script></body></html>`,
    }),
  );
}

const ready = (page: Page) =>
  page.getByRole("heading", { name: "TalkMate’s ready to listen" });
const paused = (page: Page) =>
  page.getByRole("heading", { name: "TalkMate is paused" });
const banner = (page: Page) =>
  page.getByRole("status").filter({ hasText: "TalkMate is paused" });
const resume = (page: Page) =>
  page.getByRole("button", { name: "Resume", exact: true });

test("a pause from the tray shows in the hero, and Resume takes it back", async ({
  page,
}) => {
  await mockNative(page, false);
  await page.goto("/pause-test");
  await expect(ready(page)).toBeVisible();

  await page.evaluate(() => (window as any).native.setPaused(true));
  await expect(paused(page)).toBeVisible();
  await expect(
    page.getByText("Hotkeys and the microphone are off until you resume."),
  ).toHaveCount(1);
  // The hero no longer offers a shortcut that does nothing.
  await expect(page.getByText(/key and speak/)).toHaveCount(0);

  await resume(page).click();
  await expect(paused(page)).toHaveCount(0);
  await expect(ready(page)).toBeVisible();
  await expect(page.getByText(/key and speak/)).toBeVisible();
  const calls = await page.evaluate(() => (window as any).native.calls);
  expect(calls).toContainEqual({
    command: "set_paused",
    args: { paused: false },
  });
});

test("the pause banner on other pages offers Resume, which takes it back", async ({
  page,
}) => {
  await mockNative(page, true, "Banner");
  await page.goto("/pause-test");
  await expect(banner(page)).toContainText(
    "Hotkeys and the microphone are off until you resume.",
  );
  // Resume is a compact outlined secondary button, not a primary action.
  await expect(resume(page)).toHaveCSS("min-height", "30px");
  await expect(resume(page)).toHaveCSS("border-top-width", "1px");
  await expect(resume(page)).not.toHaveCSS(
    "background-color",
    "rgb(28, 28, 28)",
  );
  await resume(page).click();
  await expect(banner(page)).toHaveCount(0);
});

test("a window opened while paused shows the pause at once", async ({
  page,
}) => {
  await mockNative(page, true);
  await page.goto("/pause-test");
  await expect(paused(page)).toBeVisible();
  await expect(ready(page)).toHaveCount(0);
  await expect(page.getByText("Saved speech")).toBeVisible();
  await page.getByRole("button", { name: "More options" }).click();
  const retry = page.getByRole("menuitem", { name: "Re-transcribe" });
  await expect(retry).toBeDisabled();
  await expect(
    page.getByRole("menuitem", { name: "Play audio" }),
  ).toBeEnabled();
  await page.evaluate(() => (window as any).native.setPaused(false));
  await expect(retry).toBeEnabled();
});
