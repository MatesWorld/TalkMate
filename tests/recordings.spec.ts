import { test, expect, type Page } from "@playwright/test";

const fixture = (
  body: string,
) => `<html><body><div id="root"></div><script type="module">
  import * as RefreshRuntime from '/@react-refresh';
  RefreshRuntime.injectIntoGlobalHook(window);
  window.$RefreshReg$ = () => {};
  window.$RefreshSig$ = () => type => type;
  window.__vite_plugin_react_preamble_installed__ = true;
  const { default: React } = await import('/node_modules/.vite/deps/react.js');
  const { default: ReactDOM } = await import('/node_modules/.vite/deps/react-dom_client.js');
  await import('/src/App.css');
  await import('/src/i18n/index.ts');
  ${body}
</script></body></html>`;

test("microphone fallback follows availability without replacing the saved preference", async ({
  page,
}) => {
  await page.addInitScript(() => {
    Object.assign(window, {
      micConnected: true,
      micWrites: [],
      __TAURI_INTERNALS__: {
        invoke: async (command: string, args: any) => {
          if (command === "get_app_settings") return { app_language: "en" };
          if (command === "get_available_microphones")
            return [
              { index: "default", name: "Default", is_default: true },
              ...((window as any).micConnected
                ? [{ index: "1", name: "Shure MV7+", is_default: false }]
                : []),
            ];
          if (command === "set_selected_microphone")
            (window as any).micWrites.push(args.deviceName);
          return null;
        },
      },
    });
  });
  await page.route("**/microphone-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: fixture(`
    const { useSettingsStore } = await import('/src/stores/settingsStore.ts');
    useSettingsStore.setState({ isLoading: false, settings: { selected_microphone: 'Shure MV7+', app_language: 'en' } });
    const { MicrophoneSelector } = await import('/src/components/settings/MicrophoneSelector.tsx');
    ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(MicrophoneSelector));
    window.savedMic = () => useSettingsStore.getState().settings.selected_microphone;
  `),
    }),
  );
  await page.goto("/microphone-test");
  await expect(page.getByRole("combobox")).toHaveText("Shure MV7+");
  await page.evaluate(() => {
    (window as any).micConnected = false;
  });
  await expect(page.getByRole("combobox")).toHaveText("System Default");
  expect(await page.evaluate(() => (window as any).savedMic())).toBe(
    "Shure MV7+",
  );
  await page.evaluate(() => {
    (window as any).micConnected = true;
  });
  await expect(page.getByRole("combobox")).toHaveText("Shure MV7+");
  expect(await page.evaluate(() => (window as any).micWrites)).toEqual([]);
});

test("history plays one recording, reports retry failures, and stops playback on deletion", async ({
  page,
}) => {
  // A real PCM WAV exercises browser playback, including the generated asset URL.
  const wav = Buffer.alloc(44 + 16000 * 2 * 10);
  wav.write("RIFF", 0);
  wav.writeUInt32LE(wav.length - 8, 4);
  wav.write("WAVEfmt ", 8);
  wav.writeUInt32LE(16, 16);
  wav.writeUInt16LE(1, 20);
  wav.writeUInt16LE(1, 22);
  wav.writeUInt32LE(16000, 24);
  wav.writeUInt32LE(32000, 28);
  wav.writeUInt16LE(2, 32);
  wav.writeUInt16LE(16, 34);
  wav.write("data", 36);
  wav.writeUInt32LE(wav.length - 44, 40);
  await page.route("**/recording.wav*", (route) =>
    route.fulfill({ contentType: "audio/wav", body: wav }),
  );
  await page.addInitScript(() => {
    const NativeAudio = window.Audio;
    const callbacks: ((event: unknown) => void)[] = [];
    const handlers: number[] = [];
    const entries = [1, 2, 3].map((id) => ({
      id,
      file_name: id === 3 ? "" : "recording.wav",
      timestamp: 1788000000,
      saved: false,
      title: "",
      transcription_text: id === 1 ? "" : "You",
      post_processed_text: null,
      post_process_prompt: null,
      post_process_requested: false,
    }));
    const emitHistory = (payload: unknown) =>
      handlers.forEach((handler) => callbacks[handler]({ payload }));
    Object.assign(window, {
      __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
      __TAURI_OS_PLUGIN_INTERNALS__: { platform: "linux" },
      emitHistory,
      players: [],
      deleted: [],
      retried: [],
      retryFails: true,
      Audio: class extends NativeAudio {
        constructor(src?: string) {
          super(src);
          (window as any).players.push(this);
        }
      },
      __TAURI_INTERNALS__: {
        transformCallback: (callback: (event: unknown) => void) =>
          callbacks.push(callback) - 1,
        convertFileSrc: (name: string, protocol: string) => {
          if (protocol !== "talkmate-media" || !/^[12]\.wav$/.test(name))
            throw new Error("Expected a recording ID");
          return `/recording.wav?id=${name}`;
        },
        invoke: async (command: string, args: any) => {
          if (command === "get_app_settings") return { app_language: "en" };
          if (
            command === "plugin:event|listen" &&
            args.event === "history-update-payload"
          )
            return handlers.push(args.handler);
          if (command === "get_history_entries")
            return { entries, has_more: false };
          if (command === "delete_history_entry") {
            (window as any).deleted.push(args.id);
            emitHistory({ action: "deleted", id: args.id });
          }
          if (command === "retry_history_transcription") {
            (window as any).retried.push(args.id);
            if ((window as any).retryFails) throw "No speech detected";
            await new Promise<void>((resolve) => {
              (window as any).finishRetry = resolve;
            });
            const entry = {
              ...entries.find((item) => item.id === args.id),
              transcription_text: "Recovered speech",
            };
            emitHistory({ action: "updated", entry });
            return entry;
          }
          return null;
        },
      },
    });
  });
  await page.route("**/recordings-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: fixture(`
    const { useSettingsStore } = await import('/src/stores/settingsStore.ts');
    useSettingsStore.setState({ isLoading: false, settings: { app_language: 'en' } });
    const { HomeScreen } = await import('/src/components/home/HomeScreen.tsx');
    const { AppToaster } = await import('/src/components/AppToaster.tsx');
    ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(React.Fragment, null,
      React.createElement(AppToaster), React.createElement(HomeScreen)));
  `),
    }),
  );
  await page.goto("/recordings-test");
  await expect(page.getByText("No transcript", { exact: true })).toBeVisible();
  const more = page.getByRole("button", { name: "More options" });
  // In the open menu only: a closing menu stays for its fade-out.
  const openMenu = page.locator("[role=menu][data-open]");
  const action = (name: string) =>
    openMenu.getByRole("menuitem", { name, exact: true });
  await expect(more).toHaveCount(3);
  await more.first().click();
  await more.first().click();
  await expect(page.getByRole("menu")).toHaveCount(0);
  await more.first().click();
  await page.getByPlaceholder("Search transcripts").click();
  await expect(page.getByRole("menu")).toHaveCount(0);
  await more.first().click();
  await expect(page.getByRole("menu")).toBeFocused();
  await page.keyboard.press("Tab");
  await expect(page.getByRole("menu")).toHaveCount(0);
  await more.nth(2).click();
  await expect(openMenu).toBeVisible();
  await expect(action("Play audio")).toHaveCount(0);
  await expect(action("Re-transcribe")).toHaveCount(0);
  await page.keyboard.press("Escape");
  await expect(more.nth(2)).toBeFocused();
  await more.first().focus();
  // Re-transcribe, Play audio, then Save to Notes and Delete transcript.
  await page.keyboard.press("ArrowDown");
  await expect(action("Re-transcribe")).toBeFocused();
  await page.keyboard.press("ArrowDown");
  await expect(action("Play audio")).toBeFocused();
  await page.keyboard.press("Escape");
  await more.first().click();
  await action("Play audio").click();
  await expect
    .poll(() =>
      page.evaluate(
        () =>
          (window as any).players.filter(
            (audio: HTMLAudioElement) => !audio.paused,
          ).length,
      ),
    )
    .toBe(1);
  await expect(action("Stop audio")).toBeVisible();
  await action("Stop audio").click();
  await expect(action("Play audio")).toBeVisible();
  await action("Play audio").click();
  await expect(action("Stop audio")).toBeVisible();
  await page.keyboard.press("Escape");
  await more.nth(1).click();
  await action("Play audio").click();
  expect(
    await page.evaluate(() =>
      (window as any).players
        .filter((audio: HTMLAudioElement) => !audio.paused)
        .map((audio: HTMLAudioElement) =>
          new URL(audio.src).searchParams.get("id"),
        ),
    ),
  ).toEqual(["2.wav"]);
  await expect(action("Stop audio")).toBeVisible();
  await action("Re-transcribe").click();
  // The screen reader announcement briefly repeats the visible message.
  await expect(
    page
      .getByText("Transcription failed: No speech detected", { exact: true })
      .and(page.locator('[data-slot="toast-title"]')),
  ).toBeVisible();
  await expect(page.getByText("You", { exact: true })).toHaveCount(2);
  await page.keyboard.press("Escape");
  await more.first().click();
  await page.evaluate(() => {
    (window as any).retryFails = false;
  });
  await expect(action("Re-transcribe")).toBeVisible();
  await action("Re-transcribe").click();
  await expect(action("Re-transcribe")).toBeDisabled();
  await expect(action("Delete transcript")).toBeDisabled();
  // A busy item keeps focus, so the keyboard can still close the menu.
  await expect(action("Re-transcribe")).toBeFocused();
  await page.evaluate(() => (window as any).finishRetry());
  await expect(action("Re-transcribe")).toBeEnabled();
  await expect(
    page.getByText("Recovered speech", { exact: true }),
  ).toBeVisible();
  await expect(openMenu).toBeVisible();
  await page.keyboard.press("Escape");
  await more.nth(1).click();
  await action("Delete transcript").click();
  await expect
    .poll(() =>
      page.evaluate(() =>
        (window as any).players.every(
          (audio: HTMLAudioElement) => audio.paused,
        ),
      ),
    )
    .toBe(true);
  await expect(more).toHaveCount(2);
  await expect
    .poll(() => page.evaluate(() => (window as any).deleted), {
      timeout: 10000,
    })
    .toEqual([2]);
  expect(await page.evaluate(() => (window as any).retried)).toEqual([2, 1]);
  await more.first().click();
  await action("Play audio").click();
  await expect(
    page.getByRole("menuitem", { name: "Stop audio" }),
  ).toBeVisible();
  await page.evaluate(() =>
    (window as any).emitHistory({ action: "recordings_expired", ids: [1] }),
  );
  await expect(page.getByRole("menuitem", { name: "Stop audio" })).toHaveCount(
    0,
  );
  await expect(page.getByRole("menuitem", { name: "Play audio" })).toHaveCount(
    0,
  );
  await expect(
    page.getByRole("menuitem", { name: "Re-transcribe" }),
  ).toHaveCount(0);
  await expect(
    page.getByText("Recovered speech", { exact: true }),
  ).toBeVisible();
  await expect
    .poll(() =>
      page.evaluate(() =>
        (window as any).players.every(
          (audio: HTMLAudioElement) => audio.paused,
        ),
      ),
    )
    .toBe(true);
});

test("expiration cannot be undone by a pending history page or search response", async ({
  page,
}) => {
  await page.addInitScript(() => {
    const callbacks = new Map<number, (event: unknown) => void>();
    Object.assign(window, {
      __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
      __TAURI_OS_PLUGIN_INTERNALS__: { platform: "linux" },
      __TAURI_INTERNALS__: {
        transformCallback: (callback: (event: unknown) => void) => {
          const id = callbacks.size + 1;
          callbacks.set(id, callback);
          return id;
        },
        invoke: async (command: string, args: any) => {
          if (
            command === "plugin:event|listen" &&
            args.event === "history-update-payload"
          ) {
            // Home and its stats column both listen: reach every listener.
            const handlers: number[] = ((window as any).historyHandlers ??= []);
            handlers.push(args.handler);
            (window as any).emitHistory = (payload: unknown) =>
              handlers.forEach((handler) =>
                callbacks.get(handler)?.({ payload }),
              );
            return 1;
          }
          if (command === "get_app_settings") return { app_language: "en" };
          if (command === "get_history_entries")
            return new Promise((resolve) => {
              (window as any).resolvePage = resolve;
            });
          if (command === "search_history_entries")
            return new Promise((resolve) => {
              (window as any).resolveSearch = resolve;
            });
          if (command === "get_dictation_stats") return null;
          return true;
        },
      },
    });
  });
  await page.route("**/expiration-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: fixture(`
    const { useSettingsStore } = await import('/src/stores/settingsStore.ts');
    useSettingsStore.setState({ isLoading: false, settings: { app_language: 'en' } });
    const { HomeScreen } = await import('/src/components/home/HomeScreen.tsx');
    window.historyRow = id => ({ id, file_name: 'recording.wav', timestamp: 1788000000,
      saved: false, title: '', transcription_text: 'Kept transcript ' + id, post_processed_text: null,
      post_process_prompt: null, post_process_requested: false });
    ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(HomeScreen));
  `),
    }),
  );
  await page.goto("/expiration-test");
  await expect
    .poll(() => page.evaluate(() => typeof (window as any).resolvePage))
    .toBe("function");
  await expect
    .poll(() => page.evaluate(() => typeof (window as any).emitHistory))
    .toBe("function");
  await page.evaluate(() => {
    const fixture = window as any;
    fixture.emitHistory({ action: "recordings_expired", ids: [1] });
    fixture.resolvePage({
      entries: [fixture.historyRow(1), fixture.historyRow(2)],
      has_more: false,
    });
  });
  await expect(
    page.getByText("Kept transcript 1", { exact: true }),
  ).toBeVisible();
  await page.getByRole("button", { name: "More options" }).first().click();
  await expect(page.getByRole("menuitem", { name: "Play audio" })).toHaveCount(
    0,
  );
  await page.keyboard.press("Escape");
  await page.getByRole("button", { name: "More options" }).nth(1).click();
  await expect(page.getByRole("menuitem", { name: "Play audio" })).toHaveCount(
    1,
  );
  await page.getByPlaceholder("Search transcripts").fill("Kept");
  await expect
    .poll(() => page.evaluate(() => typeof (window as any).resolveSearch))
    .toBe("function");
  await page.evaluate(() => {
    const fixture = window as any;
    fixture.emitHistory({ action: "recordings_expired", ids: [2] });
    fixture.resolveSearch([fixture.historyRow(1), fixture.historyRow(2)]);
  });
  await expect(
    page.getByText("Kept transcript 2", { exact: true }),
  ).toBeVisible();
  await page.getByRole("button", { name: "More options" }).nth(1).click();
  await expect(page.getByRole("menuitem", { name: "Play audio" })).toHaveCount(
    0,
  );
  await expect(
    page.getByRole("menuitem", { name: "Re-transcribe" }),
  ).toHaveCount(0);
});

test("Home without history shows no search, heading or zero streak", async ({
  page,
}) => {
  await page.addInitScript(() => {
    const days = Array.from({ length: 7 }, (_, i) => ({
      date: `2026-09-0${i + 1}`,
      words: 0,
      dictations: 0,
    }));
    Object.assign(window, {
      __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
      __TAURI_OS_PLUGIN_INTERNALS__: { platform: "windows" },
      __TAURI_INTERNALS__: {
        transformCallback: () => 1,
        invoke: async (command: string) => {
          if (command === "get_app_settings") return { app_language: "en" };
          if (command === "get_history_entries")
            return { entries: [], has_more: false };
          if (command === "get_dictation_stats")
            return {
              today_words: 0,
              today_dictations: 0,
              week_words: 0,
              week_dictations: 0,
              week_days: days,
              current_streak: 0,
              best_streak: 0,
              activity: days,
            };
          return true;
        },
      },
    });
  });
  await page.route("**/empty-home-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: fixture(`
      const { useSettingsStore } = await import('/src/stores/settingsStore.ts');
      useSettingsStore.setState({ isLoading: false, settings: { app_language: 'en' } });
      const { HomeScreen } = await import('/src/components/home/HomeScreen.tsx');
      ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(HomeScreen));
    `),
    }),
  );
  await page.goto("/empty-home-test");
  await expect(page.getByText("No dictations yet")).toBeVisible();
  await expect(page.getByText("Streak", { exact: true })).toBeVisible();
  await expect(page.getByText(/^Best/)).toHaveCount(0);
  await expect(page.getByPlaceholder("Search transcripts")).toHaveCount(0);
});

test.describe("transcript search", () => {
  test.beforeEach(async ({ page }) => {
    await page.addInitScript(() => {
      Object.assign(window, {
        pendingSearches: new Map(),
        searches: [],
        rowFormats: 0,
        __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
        __TAURI_OS_PLUGIN_INTERNALS__: { platform: "windows" },
        __TAURI_INTERNALS__: {
          transformCallback: () => 1,
          invoke: async (command: string, args: any) => {
            if (command === "get_app_settings") return { app_language: "en" };
            if (command === "get_history_entries")
              return {
                entries: [(window as any).searchRow(1, "Original history")],
                has_more: false,
              };
            if (command === "search_history_entries") {
              (window as any).searches.push(args.query);
              return new Promise((resolve) =>
                (window as any).pendingSearches.set(args.query, resolve),
              );
            }
            if (command === "get_dictation_stats") return null;
            return true;
          },
        },
      });
      // Count time formatting to detect result-row work during typing.
      const NativeFormatter = Intl.DateTimeFormat;
      Intl.DateTimeFormat = new Proxy(NativeFormatter, {
        construct(target, args) {
          const formatter = new target(...args);
          if (args[1]?.hour) {
            const format = formatter.format;
            Object.defineProperty(formatter, "format", {
              value: (date: Date) => {
                (window as any).rowFormats += 1;
                return format(date);
              },
            });
          }
          return formatter;
        },
      });
    });
    await page.route("**/search-test", (route) =>
      route.fulfill({
        contentType: "text/html",
        body: fixture(`
        const { useSettingsStore } = await import('/src/stores/settingsStore.ts');
        useSettingsStore.setState({ isLoading: false, settings: { app_language: 'en' } });
        const { HomeScreen } = await import('/src/components/home/HomeScreen.tsx');
        window.searchRow = (id, text, cleaned = null) => ({ id, file_name: '', timestamp: 1788000000,
          saved: false, title: '', transcription_text: text, post_processed_text: cleaned,
          post_process_prompt: null, post_process_requested: cleaned !== null });
        ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(HomeScreen));
      `),
      }),
    );
    await page.goto("/search-test");
    await expect(
      page.getByText("Original history", { exact: true }),
    ).toBeVisible();
  });

  test(
    "keeps focus through typing, results, empty results, and clearing",
    { tag: "@webkit" },
    async ({ page }) => {
      const input = page.getByPlaceholder("Search transcripts");
      // The icon and input sit together in one 32px field, outlined at rest
      // and glowing while the input has focus.
      const field = page.locator("label.field-chrome", { has: input });
      await expect(field).toHaveCSS("height", "32px");
      const restShadow = await field.evaluate(
        (el) => getComputedStyle(el).boxShadow,
      );
      expect(restShadow).toContain("inset");
      await input.click();
      await expect(field).not.toHaveCSS("box-shadow", restShadow);
      await page.keyboard.type("hello", { delay: 30 });
      await expect(input).toBeFocused();
      await expect(input).toHaveValue("hello");
      await expect
        .poll(() => page.evaluate(() => (window as any).searches))
        .toEqual(["hello"]);
      await page.evaluate(() => {
        const w = window as any;
        w.pendingSearches.get("hello")([
          w.searchRow(2, "Hello world. HELLO world."),
        ]);
      });
      await expect(page.locator("mark")).toHaveText(["Hello", "HELLO"]);
      await expect(input).toBeFocused();
      await page.keyboard.type(" world", { delay: 30 });
      await expect(input).toHaveValue("hello world");
      await expect
        .poll(() => page.evaluate(() => (window as any).searches))
        .toEqual(["hello", "hello world"]);
      await page.evaluate(() => {
        const w = window as any;
        w.pendingSearches.get("hello world")([
          w.searchRow(2, "Hello world. HELLO world."),
        ]);
      });
      await expect(page.locator("mark")).toHaveText([
        "Hello world",
        "HELLO world",
      ]);
      await input.fill("nothing");
      await expect
        .poll(() =>
          page.evaluate(() => (window as any).pendingSearches.has("nothing")),
        )
        .toBe(true);
      await page.evaluate(() =>
        (window as any).pendingSearches.get("nothing")([]),
      );
      await expect(
        page.getByRole("button", { name: "More options" }),
      ).toHaveCount(0);
      await expect(input).toBeFocused();
      await input.fill("");
      await expect(
        page.getByText("Original history", { exact: true }),
      ).toBeVisible();
      await expect(input).toBeFocused();
      await expect(page.locator("mark")).toHaveCount(0);
    },
  );

  test("highlights literal punctuation and reveals matches in the raw transcript", async ({
    page,
  }) => {
    await page.getByPlaceholder("Search transcripts").fill("  C++ [test].  ");
    await expect
      .poll(() =>
        page.evaluate(() => (window as any).pendingSearches.has("C++ [test].")),
      )
      .toBe(true);
    await page.evaluate(() => {
      const w = window as any;
      w.pendingSearches.get("C++ [test].")([
        w.searchRow(
          2,
          "Use C++ [test]. Again c++ [TEST].",
          "Use the revised wording.",
        ),
        w.searchRow(3, "Unedited speech", "Clean C++ [test]."),
      ]);
    });
    await expect(page.locator("mark")).toHaveText([
      "C++ [test].",
      "c++ [TEST].",
      "C++ [test].",
    ]);
    await page
      .getByRole("button", { name: "Redo AI edits", exact: true })
      .click();
    await expect(
      page.getByText("Use the revised wording.", { exact: true }),
    ).toBeVisible();
    await expect(page.locator("mark")).toHaveCount(1);
    await page
      .getByRole("button", { name: "Undo AI edits", exact: true })
      .first()
      .click();
    await expect(page.locator("mark")).toHaveCount(3);
    // A choice made for an earlier query must not hide a new raw-only match.
    await page
      .getByRole("button", { name: "Redo AI edits", exact: true })
      .click();
    await page.getByPlaceholder("Search transcripts").fill("Again");
    await expect
      .poll(() =>
        page.evaluate(() => (window as any).pendingSearches.has("Again")),
      )
      .toBe(true);
    await page.evaluate(() => {
      const w = window as any;
      w.pendingSearches.get("Again")([
        w.searchRow(
          2,
          "Use C++ [test]. Again c++ [TEST].",
          "Use the revised wording.",
        ),
      ]);
    });
    await expect(page.locator("mark")).toHaveText(["Again"]);
  });

  test("ignores stale responses and keeps result rendering off the typing path", async ({
    page,
  }) => {
    const input = page.getByPlaceholder("Search transcripts");
    await input.fill("old");
    await expect
      .poll(() =>
        page.evaluate(() => (window as any).pendingSearches.has("old")),
      )
      .toBe(true);
    await input.fill("new");
    await expect
      .poll(() =>
        page.evaluate(() => (window as any).pendingSearches.has("new")),
      )
      .toBe(true);
    await page.evaluate(() => {
      const w = window as any;
      w.pendingSearches.get("new")(
        Array.from({ length: 50 }, (_, i) =>
          w.searchRow(i + 2, "New result " + i),
        ),
      );
    });
    await expect(page.locator("mark")).toHaveCount(50);
    await page.evaluate(() => {
      const w = window as any;
      w.pendingSearches.get("old")([w.searchRow(99, "Old result")]);
    });
    // Type while the previous results are still on screen. No row should render.
    const formats = await page.evaluate(() => (window as any).rowFormats);
    await page.keyboard.type(" query", { delay: 30 });
    await expect(input).toHaveValue("new query");
    await expect
      .poll(() =>
        page.evaluate(() => (window as any).pendingSearches.has("new query")),
      )
      .toBe(true);
    expect(await page.evaluate(() => (window as any).rowFormats)).toBe(formats);
    await expect(page.locator("mark")).toHaveText(Array(50).fill("New"));
    await expect(page.getByText("Old result", { exact: true })).toHaveCount(0);
    await input.fill("");
    await page.evaluate(() => {
      const w = window as any;
      w.pendingSearches.get("new query")([w.searchRow(98, "Late result")]);
    });
    await input.fill("another");
    await expect
      .poll(() =>
        page.evaluate(() => (window as any).pendingSearches.has("another")),
      )
      .toBe(true);
    await expect(page.getByText("Late result", { exact: true })).toHaveCount(0);
  });
});

test.describe("history sync refresh", () => {
  type Calls = "pages" | "searches";
  const row = (id: number, text: string) => ({
    id,
    file_name: "",
    timestamp: 1788000000,
    saved: false,
    title: "",
    transcription_text: text,
    post_processed_text: null,
    post_process_prompt: null,
    post_process_requested: false,
  });
  const rows = (prefix: string, count: number) =>
    Array.from({ length: count }, (_, i) => row(i + 1, `${prefix} ${i + 1}`));
  // Every history and search request waits until the test replies to it.
  const requests = (page: Page, calls: Calls) =>
    page.evaluate(
      (calls) =>
        (window as any)[calls].map(({ args }: { args: unknown }) => args),
      calls,
    );
  const reply = (page: Page, calls: Calls, index: number, value: unknown) =>
    page.evaluate(
      ([calls, index, value]) => (window as any)[calls][index].resolve(value),
      [calls, index, value] as const,
    );
  const fail = (page: Page, index: number) =>
    page.evaluate(
      (index) => (window as any).pages[index].reject("offline"),
      index,
    );
  const sync = (page: Page) =>
    page.evaluate(() => (window as any).emitHistory({ action: "synced" }));

  test.beforeEach(async ({ page }) => {
    await page.addInitScript(() => {
      const callbacks = new Map<number, (event: unknown) => void>();
      const handlers: number[] = [];
      const deferred = (list: unknown[], args: unknown) =>
        new Promise((resolve, reject) => list.push({ args, resolve, reject }));
      Object.assign(window, {
        pages: [],
        searches: [],
        // Home and its stats column both listen: reach every listener.
        emitHistory: (payload: unknown) =>
          handlers.forEach((handler) => callbacks.get(handler)?.({ payload })),
        __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
        __TAURI_OS_PLUGIN_INTERNALS__: { platform: "linux" },
        __TAURI_INTERNALS__: {
          transformCallback: (callback: (event: unknown) => void) => {
            const id = callbacks.size + 1;
            callbacks.set(id, callback);
            return id;
          },
          invoke: async (command: string, args: any) => {
            if (
              command === "plugin:event|listen" &&
              args.event === "history-update-payload"
            ) {
              handlers.push(args.handler);
              return 1;
            }
            if (command === "get_app_settings") return { app_language: "en" };
            if (command === "get_history_entries")
              return deferred((window as any).pages, args);
            if (command === "search_history_entries")
              return deferred((window as any).searches, args.query);
            if (command === "get_dictation_stats") return null;
            return true;
          },
        },
      });
    });
    await page.route("**/sync-test", (route) =>
      route.fulfill({
        contentType: "text/html",
        body: fixture(`
        const { useSettingsStore } = await import('/src/stores/settingsStore.ts');
        useSettingsStore.setState({ isLoading: false, settings: { app_language: 'en' } });
        const { HomeScreen } = await import('/src/components/home/HomeScreen.tsx');
        ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(HomeScreen));
      `),
      }),
    );
    await page.goto("/sync-test");
    await expect.poll(() => requests(page, "pages")).toHaveLength(1);
  });

  test(
    "keeps history and search usable, and refreshes an open search",
    { tag: "@webkit" },
    async ({ page }) => {
      await reply(page, "pages", 0, {
        entries: [row(1, "Old history"), row(2, "Second history")],
        has_more: false,
      });
      await expect(
        page.getByText("Old history", { exact: true }),
      ).toBeVisible();

      // While a refresh runs, the list stays readable and search takes typing.
      await sync(page);
      await expect.poll(() => requests(page, "pages")).toHaveLength(2);
      await expect(
        page.getByText("Old history", { exact: true }),
      ).toBeVisible();
      const input = page.getByPlaceholder("Search transcripts");
      await input.click();
      await page.keyboard.type("Old", { delay: 30 });
      await expect(input).toBeFocused();
      await expect(input).toHaveValue("Old");
      await expect.poll(() => requests(page, "searches")).toEqual(["Old"]);
      await reply(page, "searches", 0, [row(1, "Old history")]);
      await expect(page.locator("mark")).toHaveText(["Old"]);

      // A sync runs the open search again and keeps its results until then.
      await sync(page);
      await expect
        .poll(() => requests(page, "searches"))
        .toEqual(["Old", "Old"]);
      await expect(page.locator("mark")).toHaveText(["Old"]);
      await sync(page);
      await expect
        .poll(() => requests(page, "searches"))
        .toEqual(["Old", "Old", "Old"]);
      await reply(page, "searches", 2, [
        row(3, "Old synced history"),
        row(1, "Old history"),
      ]);
      await reply(page, "searches", 1, [row(9, "Old stale search")]);
      await expect(
        page.getByText("Old synced history", { exact: true }),
      ).toBeVisible();
      await expect(
        page.getByText("Old stale search", { exact: true }),
      ).toHaveCount(0);

      // Only the newest refresh replaces the list, whatever order replies come in.
      expect(await requests(page, "pages")).toHaveLength(4);
      await reply(page, "pages", 3, {
        entries: [row(3, "Synced history"), row(1, "Old history")],
        has_more: false,
      });
      await reply(page, "pages", 2, {
        entries: [row(8, "Stale history")],
        has_more: false,
      });
      await reply(page, "pages", 1, {
        entries: [row(8, "Stale history")],
        has_more: false,
      });
      await expect(input).toBeFocused();
      await input.fill("");
      await expect(
        page.getByText("Synced history", { exact: true }),
      ).toBeVisible();
      await expect(
        page.getByText("Stale history", { exact: true }),
      ).toHaveCount(0);
      await expect(input).toBeFocused();
    },
  );

  test("finished searches track new and re-transcribed dictations and clear on failure", async ({
    page,
  }) => {
    const original = row(1, "Old history");
    await reply(page, "pages", 0, { entries: [original], has_more: false });
    const input = page.getByPlaceholder("Search transcripts");
    await input.fill("Old");
    await expect.poll(() => requests(page, "searches")).toHaveLength(1);
    await reply(page, "searches", 0, [original]);
    await expect(page.locator("mark")).toHaveCount(1);
    const added = row(2, "Old town");
    await page.evaluate(
      (entry) => (window as any).emitHistory({ action: "added", entry }),
      added,
    );
    await expect.poll(() => requests(page, "searches")).toHaveLength(2);
    await reply(page, "searches", 1, [added, original]);
    await expect(page.locator("mark")).toHaveCount(2);
    await page.evaluate(
      (entry) => (window as any).emitHistory({ action: "updated", entry }),
      row(1, "New history"),
    );
    await expect.poll(() => requests(page, "searches")).toHaveLength(3);
    await reply(page, "searches", 2, [added]);
    await expect(page.getByText("New history", { exact: true })).toHaveCount(0);
    await input.fill("New");
    await expect.poll(() => requests(page, "searches")).toHaveLength(4);
    await page.evaluate(() => (window as any).searches[3].reject("offline"));
    await expect(page.getByText("Old town", { exact: true })).toHaveCount(0);
    await expect(input).toHaveValue("New");
  });

  test("a Bar deletion removes the dictation from search and Home despite a late reply", async ({
    page,
  }) => {
    const entries = [row(1, "Private message"), row(2, "Other")];
    await reply(page, "pages", 0, { entries, has_more: false });
    const input = page.getByPlaceholder("Search transcripts");
    await input.fill("Private");
    await expect.poll(() => requests(page, "searches")).toHaveLength(1);
    await reply(page, "searches", 0, [entries[0]]);
    await expect(page.locator("mark")).toHaveCount(1);
    await input.fill("Priv");
    await expect.poll(() => requests(page, "searches")).toHaveLength(2);
    await page.evaluate(() =>
      (window as any).emitHistory({ action: "deleted", id: 1 }),
    );
    await expect(
      page.getByText("Private message", { exact: true }),
    ).toHaveCount(0);
    await reply(page, "searches", 1, [entries[0]]);
    await expect.poll(() => requests(page, "searches")).toHaveLength(3);
    await expect(page.locator("mark")).toHaveCount(0);
    await input.fill("");
    await expect(page.getByText("Other", { exact: true })).toBeVisible();
    await expect(
      page.getByText("Private message", { exact: true }),
    ).toHaveCount(0);
  });

  test("a dictation added during a refresh is not undone by its reply", async ({
    page,
  }) => {
    await reply(page, "pages", 0, {
      entries: [row(1, "Old history")],
      has_more: false,
    });
    await expect(page.getByText("Old history", { exact: true })).toBeVisible();

    await sync(page);
    await expect.poll(() => requests(page, "pages")).toHaveLength(2);
    await page.evaluate(
      (entry) => (window as any).emitHistory({ action: "added", entry }),
      row(2, "New dictation"),
    );
    // The refresh on its way is older than the dictation: it is asked again.
    await expect.poll(() => requests(page, "pages")).toHaveLength(3);
    await reply(page, "pages", 1, {
      entries: [row(1, "Old history")],
      has_more: false,
    });
    await expect(
      page.getByText("New dictation", { exact: true }),
    ).toBeVisible();
    await reply(page, "pages", 2, {
      entries: [row(2, "New dictation"), row(1, "Old history")],
      has_more: false,
    });
    await expect(page.getByText("New dictation", { exact: true })).toHaveCount(
      1,
    );
  });

  test(
    "keeps history through a failed refresh and keeps scrolling after one",
    { tag: "@webkit" },
    async ({ page }) => {
      await page.setViewportSize({ width: 1280, height: 600 });
      await reply(page, "pages", 0, {
        entries: rows("History", 30),
        has_more: true,
      });
      await expect(page.getByText("History 1", { exact: true })).toBeVisible();

      await sync(page);
      await expect.poll(() => requests(page, "pages")).toHaveLength(2);
      await fail(page, 1);
      await expect(page.getByText("History 1", { exact: true })).toBeVisible();

      // A page that lands after a newer refresh is dropped, and the sentinel
      // still in view then asks for the next page of the new list.
      await page.evaluate(() =>
        window.scrollTo(0, document.documentElement.scrollHeight),
      );
      await expect
        .poll(() => requests(page, "pages"))
        .toEqual([
          { cursor: null, limit: 30 },
          { cursor: null, limit: 30 },
          { cursor: 30, limit: 30 },
        ]);
      await sync(page);
      await expect.poll(() => requests(page, "pages")).toHaveLength(4);
      await reply(page, "pages", 3, {
        entries: rows("Fresh", 30),
        has_more: true,
      });
      await reply(page, "pages", 2, {
        entries: [row(31, "Stale page")],
        has_more: false,
      });
      await expect(page.getByText("Fresh 30", { exact: true })).toBeVisible();
      await expect.poll(() => requests(page, "pages")).toHaveLength(5);
      expect((await requests(page, "pages"))[4]).toEqual({
        cursor: 30,
        limit: 30,
      });
      await reply(page, "pages", 4, {
        entries: [row(31, "Next page")],
        has_more: false,
      });
      await expect(page.getByText("Next page", { exact: true })).toBeVisible();
      await expect(page.getByText("Stale page", { exact: true })).toHaveCount(
        0,
      );
    },
  );
});

for (const recordingSaved of [true, false]) {
  test(
    `a failed dictation can be tried again and protects ${recordingSaved ? "saved" : "unsaved"} audio`,
    { tag: "@webkit" },
    async ({ page }) => {
      await page.setViewportSize({ width: 480, height: 100 });
      await page.addInitScript(() => {
        let nextId = 1;
        const callbacks = new Map<number, (event: unknown) => void>();
        const listeners = new Map<number, { event: string; handler: number }>();
        const recovery = {
          retries: 0,
          calls: [] as string[],
          resolve: undefined as (() => void) | undefined,
        };
        Object.assign(window, {
          recovery,
          emitNative: (event: string, payload: unknown) => {
            for (const [id, listener] of listeners) {
              if (listener.event === event)
                callbacks.get(listener.handler)?.({ id, event, payload });
            }
          },
          __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
          __TAURI_INTERNALS__: {
            metadata: { currentWindow: { label: "recording_overlay" } },
            transformCallback: (callback: (event: unknown) => void) => {
              const id = nextId++;
              callbacks.set(id, callback);
              return id;
            },
            invoke: async (command: string, args: any) => {
              recovery.calls.push(command);
              if (command === "plugin:event|listen") {
                const id = nextId++;
                listeners.set(id, args);
                return id;
              }
              if (command === "plugin:event|unlisten")
                listeners.delete(args.eventId);
              if (command === "get_app_settings")
                return {
                  app_language: "en",
                  theme: "dark",
                  push_to_talk: true,
                };
              if (command === "get_overlay_state")
                return {
                  visible: true,
                  presentation: 0,
                  state: "recording",
                  latched: false,
                };
              if (command === "retry_failed_dictation") {
                recovery.retries++;
                await new Promise<void>((resolve) => {
                  recovery.resolve = resolve;
                });
              }
              return null;
            },
          },
        });
      });
      await page.goto("/src/overlay/index.html");
      await expect(page.locator(".cap")).toBeVisible();
      let presentation = 0;
      const fail = (saved: boolean) =>
        page.evaluate(
          ({ recording_saved, presentation }) => {
            (window as any).emitNative("show-overlay", {
              visible: true,
              presentation,
              recovery: { kind: "transcription_failure", recording_saved },
            });
          },
          { recording_saved: saved, presentation: ++presentation },
        );
      const callCount = (command: string) =>
        page.evaluate(
          (command) =>
            (window as any).recovery.calls.filter(
              (call: string) => call === command,
            ).length,
          command,
        );
      await page.clock.install();
      await fail(recordingSaved);
      const toast = page.locator(".overlay-toast");
      const retry = page.getByRole("button", {
        name: "Try again",
        exact: true,
      });
      await expect(page.getByRole("status")).toHaveText("Something went wrong");
      await expect(page.getByRole("button")).toHaveCount(1);
      await expect.poll(() => callCount("arm_failure_toast_shortcut")).toBe(1);
      await expect(toast).toHaveCSS("height", "48px");

      // The countdown waits while the retry is on its way.
      await retry.click();
      await expect(retry).toBeDisabled();
      // Jump past the toast's timeout without replaying every frame in WebKit.
      await page.clock.fastForward(10_000);
      expect(await callCount("dismiss_failed_dictation")).toBe(0);

      // Preparation can fail before the retry command resolves. The new failure
      // must survive that late completion rather than disappear into a blank card.
      await fail(recordingSaved);
      await page.evaluate(() => (window as any).recovery.resolve());
      await expect(retry).toBeEnabled();
      expect(await page.evaluate(() => (window as any).recovery.retries)).toBe(
        1,
      );

      // Only a saved recording's toast runs out: the other is all that is left.
      await expect(page.locator(".overlay-toast-time")).toHaveCount(
        recordingSaved ? 1 : 0,
      );
      // The shortcut is armed after the new toast has mounted and set its timer.
      await expect.poll(() => callCount("arm_failure_toast_shortcut")).toBe(2);
      await page.clock.fastForward(10_000);
      expect(await callCount("dismiss_failed_dictation")).toBe(
        recordingSaved ? 1 : 0,
      );
      if (!recordingSaved) await expect(retry).toBeVisible();
    },
  );
}
