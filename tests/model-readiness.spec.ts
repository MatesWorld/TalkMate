import { test, expect, type Page } from "@playwright/test";

async function mockNative(page: Page, overlay = false, holdSettings = false) {
  await page.addInitScript(
    ({ overlay, holdSettings }) => {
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
        holdSettings,
        settingsWaiters: [] as (() => void)[],
        releaseSettings() {
          native.holdSettings = false;
          for (const release of native.settingsWaiters.splice(0)) release();
        },
        readiness: "preparing",
        accessibility: true,
        calls: [] as string[],
        undoConflict: false,
        away: null as string | null,
        emit,
        setReadiness(status: string) {
          native.readiness = status;
          emit("model-readiness-changed", null);
          if (overlay) emit("show-overlay", `models_${status}`);
        },
      };
      Object.assign(window, {
        native,
        __TAURI_OS_PLUGIN_INTERNALS__: { os_type: "macos" },
        __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
        __TAURI_INTERNALS__: {
          metadata: {
            currentWindow: { label: overlay ? "recording_overlay" : "main" },
          },
          transformCallback(callback: (event: unknown) => void) {
            const id = nextId++;
            callbacks.set(id, callback);
            return id;
          },
          async invoke(command: string, args: any) {
            native.calls.push(command);
            if (command === "undo_vocabulary_learning" && native.undoConflict)
              throw "The learned words have changed or were removed.";
            if (command === "plugin:event|listen") {
              const id = nextId++;
              listeners.set(id, args);
              return id;
            }
            if (command === "plugin:event|unlisten")
              listeners.delete(args.eventId);
            if (command === "get_dictation_readiness") return native.readiness;
            if (command === "cancel_operation") emit("hide-overlay", null);
            if (command === "retry_dictation_models")
              native.setReadiness("preparing");
            if (command === "get_app_settings") {
              if (native.holdSettings)
                await new Promise<void>((resolve) =>
                  native.settingsWaiters.push(resolve),
                );
              return {
                app_language: "en",
                theme: "dark",
                push_to_talk: !overlay,
                bindings: { push_to_talk: { current_binding: "alt" } },
              };
            }
            if (command === "get_overlay_state")
              return {
                visible: true,
                state: `models_${native.readiness}`,
                latched: false,
              };
            if (command === "get_history_entries")
              return { entries: [], has_more: false };
            if (
              command ===
              "plugin:macos-permissions|check_accessibility_permission"
            )
              return native.accessibility;
            if (command.endsWith("|request_accessibility_permission")) {
              if (native.calls.filter((call) => call === command).length === 1)
                throw "Permission request failed";
              native.accessibility = true;
              return;
            }
            if (command === "get_unavailable_computer") return native.away;
            return null;
          },
        },
      });
    },
    { overlay, holdSettings },
  );
}

test("first loading feedback does not wait for settings or a second hotkey event", async ({
  page,
}) => {
  await mockNative(page, true, true);
  await page.setViewportSize({ width: 480, height: 232 });
  await page.goto("/src/overlay/index.html");
  // Cold-start hydration must show the modal while every settings read waits.
  await expect(page.getByRole("status")).toHaveText("Getting ready…");
  await expect(page.locator(".fallback-card")).toBeVisible();
  await page.evaluate(() => (window as any).native.emit("hide-overlay", null));
  await expect(page.locator(".fallback-card")).toHaveCount(0);
  // The pushed path must also respond before settings finish refreshing.
  await page.evaluate(() => (window as any).native.setReadiness("preparing"));
  await expect(page.locator(".fallback-card")).toBeVisible();
  await page.getByRole("button", { name: "Close", exact: true }).click();
  await expect(page.locator(".fallback-card")).toHaveCount(0);
  await page.evaluate(() => (window as any).native.releaseSettings());
  await expect(page.locator(".fallback-card")).toHaveCount(0);
});

test("waking a newer modal cancels an older dismissal even if its show event was missed", async ({
  page,
}) => {
  await mockNative(page, true);
  await page.goto("/src/overlay/index.html");
  await expect(page.getByRole("status")).toHaveText("Getting ready…");
  await page.clock.install();
  await page.evaluate(() => (window as any).native.emit("hide-overlay", null));
  await expect(page.locator(".presentation-exit")).toHaveCount(1);
  await page.evaluate(() =>
    document.dispatchEvent(new Event("visibilitychange")),
  );
  await expect(page.locator(".presentation-exit")).toHaveCount(0);
  await page.clock.runFor(300);
  await expect(page.locator(".fallback-card")).toBeVisible();
});

test("delayed modal content never flashes a recording capsule or stale content", async ({
  page,
}) => {
  await mockNative(page, true);
  await page.goto("/src/overlay/index.html");
  await expect(page.locator(".fallback-card")).toBeVisible();
  for (const state of ["transcription_failure", "vocabulary_suggestion"]) {
    const selector = ".overlay-toast";
    const event =
      state === "transcription_failure"
        ? "transcription-failure"
        : "vocabulary-suggestion";
    const payload =
      state === "transcription_failure"
        ? { recording_saved: true }
        : {
            learned: [],
            misspellings: [],
            suggestions: [
              { heardText: "talk mate", term: "TalkMate", kind: "new_term" },
            ],
          };
    await page.evaluate(
      (state) => (window as any).native.emit("show-overlay", state),
      state,
    );
    await expect(page.locator(".cap")).toHaveCount(0);
    await expect(page.locator(selector)).toHaveCount(0);
    await page.evaluate(
      ({ event, payload }) => (window as any).native.emit(event, payload),
      { event, payload },
    );
    await expect(page.locator(selector)).toBeVisible();
    if (state === "transcription_failure") {
      // Recovery always sends show before its payload; don't reuse old text.
      await page.evaluate(
        (state) => (window as any).native.emit("show-overlay", state),
        state,
      );
      await expect(page.locator(selector)).toHaveCount(0);
      await expect(page.locator(".cap")).toHaveCount(0);
    } else {
      // The suggestion worker may deliver content before its queued native show.
      await page.evaluate(() => {
        (window as any).native.emit("vocabulary-suggestion", {
          learned: [],
          misspellings: [],
          suggestions: [
            { heardText: "second term", term: "SecondTerm", kind: "new_term" },
          ],
        });
        (window as any).native.emit("show-overlay", "vocabulary_suggestion");
      });
      await expect(page.locator(selector)).toContainText("SecondTerm");
      await page.getByRole("button", { name: "Not now", exact: true }).click();
      await expect(page.locator(selector)).toHaveCount(0);
      await expect
        .poll(() =>
          page.evaluate(() =>
            (window as any).native.calls.includes(
              "dismiss_overlay_presentation",
            ),
          ),
        )
        .toBe(true);
    }
  }
});

test("Undo applies to the learned words, each misspelling, then each suggestion gets a choice", async ({
  page,
}) => {
  await page.clock.install();
  await mockNative(page, true);
  await page.goto("/src/overlay/index.html");
  await expect(page.locator(".fallback-card")).toBeVisible();
  await page.evaluate(() => {
    const native = (window as any).native;
    native.emit("show-overlay", "vocabulary_suggestion");
    native.emit("vocabulary-suggestion", {
      learned: [
        { id: "a", term: "Figma" },
        { id: "b", term: "Anshy" },
      ],
      misspellings: [
        { id: "c", misspelling: "surf mate", term: "ServeMate" },
        { id: "d", misspelling: "work tree", term: "worktree" },
      ],
      suggestions: [
        { kind: "new_term", heardText: "cubernetes", term: "kubernetes" },
        { kind: "new_alias", heardText: "price", term: "Priya" },
      ],
    });
  });
  const card = page.locator(".overlay-toast");
  await expect(card).toContainText("Added “Figma” and “Anshy” to Vocabulary");
  await card.getByRole("button", { name: "Undo" }).click();
  await expect(card).toContainText(
    "Added “surf mate” as a misspelling of “ServeMate”",
  );
  await card.getByRole("button", { name: "Undo" }).click();
  // Left alone, a toast makes way for the next.
  await expect(card).toContainText("work tree");
  await page.clock.runFor(8_100);
  await expect(card).toContainText("Add “kubernetes” to Vocabulary?");
  await card.getByRole("button", { name: "Add", exact: true }).click();
  await expect(card).toContainText("Always change “price” to “Priya”?");
  await expect(card.getByRole("button")).toHaveText(["Not now", "Yes"]);
  await card.getByRole("button", { name: "Not now" }).click();
  await expect(card).toHaveCount(0);
  expect(
    await page.evaluate(() =>
      (window as any).native.calls.filter(
        (c: string) =>
          /vocabulary|misspelling/.test(c) ||
          c === "dismiss_overlay_presentation",
      ),
    ),
  ).toEqual([
    "undo_vocabulary_learning",
    "undo_learned_misspelling",
    "accept_vocabulary_suggestion",
    "record_vocabulary_suggestion_outcome",
    "dismiss_overlay_presentation",
  ]);
});

test("Undo explains when a learned word has since changed", async ({
  page,
}) => {
  await page.clock.install();
  await mockNative(page, true);
  await page.goto("/src/overlay/index.html");
  await expect(page.locator(".fallback-card")).toBeVisible();
  await page.evaluate(() => {
    const native = (window as any).native;
    native.undoConflict = true;
    native.emit("show-overlay", "vocabulary_suggestion");
    native.emit("vocabulary-suggestion", {
      learned: [{ id: "a", term: "Figma" }],
      misspellings: [],
      suggestions: [],
    });
  });
  const card = page.locator(".overlay-toast");
  await card.getByRole("button", { name: "Undo" }).click();
  await expect(card.getByRole("status")).toHaveText("Couldn’t undo");
  await page.clock.runFor(8_100);
  await expect(card).toHaveCount(0);
});

async function mountHome(page: Page, accessibility = true) {
  await mockNative(page);
  await page.route("**/readiness-test", (route) =>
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
      const { HomeScreen } = await import('/src/components/home/HomeScreen.tsx');
      ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(React.StrictMode, null, React.createElement(HomeScreen)));
    </script></body></html>`,
    }),
  );
  await page.addInitScript((granted) => {
    (window as any).native.accessibility = granted;
  }, accessibility);
  await page.goto("/readiness-test");
}

test("Fix can request accessibility again after a rejection", async ({
  page,
}) => {
  await mountHome(page, false);
  const fix = page.getByRole("button", { name: "Fix", exact: true });
  await fix.click();
  await fix.click();
  await expect
    .poll(() => page.evaluate(() => (window as any).native.accessibility))
    .toBe(true);
  await fix.click();
  await expect(fix).toBeHidden();
});

test("home is ready to listen while the models get ready and lets a failed load retry", async ({
  page,
}) => {
  await mountHome(page);
  // A dictation can start while the speech model loads: it waits for it.
  await expect(
    page.getByRole("heading", { name: "TalkMate’s ready to listen" }),
  ).toBeVisible();
  await expect(page.getByText(/key and speak/)).toBeVisible();
  await expect(page.getByText("Getting ready…")).toHaveCount(0);
  await page.evaluate(() => (window as any).native.setReadiness("failed"));
  await expect(
    page.getByRole("heading", { name: "Couldn't load the AI models" }),
  ).toBeVisible();
  await expect(page.getByText(/key and speak/)).toHaveCount(0);
  await page.getByRole("button", { name: "Try again", exact: true }).click();
  await expect(
    page.getByRole("heading", { name: "TalkMate’s ready to listen" }),
  ).toBeVisible();
  await expect(
    page.getByRole("button", { name: "Try again", exact: true }),
  ).toHaveCount(0);
  await page.evaluate(() => (window as any).native.setReadiness("ready"));
  await expect(
    page.getByRole("heading", { name: "TalkMate’s ready to listen" }),
  ).toBeVisible();
  await expect(page.getByText(/key and speak/)).toBeVisible();
  // A hidden window may miss events. Its next visibility change pulls current state.
  await page.evaluate(() => {
    (window as any).native.readiness = "failed";
    document.dispatchEvent(new Event("visibilitychange"));
  });
  await expect(
    page.getByRole("button", { name: "Try again", exact: true }),
  ).toBeVisible();
});

test("readiness uses the Copy Fallback Modal layout, offers retry, and never records automatically", async ({
  page,
}) => {
  await mockNative(page, true);
  await page.setViewportSize({ width: 480, height: 232 });
  await page.goto("/src/overlay/index.html");
  await expect(page.getByRole("status")).toHaveText("Getting ready…");
  await expect(page.locator(".stitch-loader")).toBeVisible();
  await expect(page.locator(".fallback-card")).toBeVisible();
  await expect(page.locator(".cap")).toHaveCount(0);
  await expect(
    page.getByRole("button", { name: "Copy", exact: true }),
  ).toHaveCount(0);
  await expect(page.locator("[data-audio-waveform]")).toHaveCount(0);
  await expect(page.locator("[data-dictation-orb]")).toHaveCount(0);
  await expect(
    page.getByRole("button", { name: "accept", exact: true }),
  ).toHaveCount(0);
  await page.evaluate(() => (window as any).native.setReadiness("failed"));
  await expect(page.getByRole("status")).toHaveText("Something went wrong");
  await expect(page.locator(".fallback-card")).toHaveCount(0);
  await page.getByRole("button", { name: "Try again", exact: true }).click();
  await expect(page.getByRole("status")).toHaveText("Getting ready…");
  await page.evaluate(() => (window as any).native.setReadiness("ready"));
  await expect(page.getByRole("status")).toHaveText("Ready");
  // The loader stays to finish its last stitch before the modal closes.
  await expect(page.locator(".stitch-loader")).toBeVisible();
  expect(
    await page.evaluate(() =>
      (window as any).native.calls.filter((call: string) =>
        /start.*record|finish_operation/.test(call),
      ),
    ),
  ).toEqual([]);
  await page.evaluate(() => (window as any).native.emit("hide-overlay", null));
  await expect(page.locator(".fallback-card")).toHaveCount(0);
  await page.evaluate(() => (window as any).native.setReadiness("preparing"));
  await expect(page.getByRole("status")).toHaveText("Getting ready…");
  await page.getByRole("button", { name: "Close", exact: true }).click();
  await expect(page.locator(".fallback-card")).toHaveCount(0);
});

test("a notice names the paired computer this one took over from", async ({
  page,
}) => {
  await page.clock.install();
  await mockNative(page, true);
  await page.goto("/src/overlay/index.html");
  await expect(page.locator(".fallback-card")).toBeVisible();
  const notice = page.locator(".notice-card");
  await page.evaluate(() => {
    const native = (window as any).native;
    native.away = "Anshy's Mac mini";
    native.emit("show-overlay", "took_over");
  });
  await expect(notice).toContainText("Anshy's Mac mini isn't available");
  await expect(notice).toContainText("Using this computer instead");
  await page.clock.runFor(4_100);
  expect(
    await page.evaluate(() =>
      (window as any).native.calls.includes("dismiss_overlay_presentation"),
    ),
  ).toBe(true);
});
