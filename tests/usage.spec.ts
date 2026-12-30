import { expect, test, type Page } from "@playwright/test";
import {
  estimate,
  summarize,
  type Prices,
} from "../src/components/usage/usage";
import type { CloudUsage } from "../src/bindings";

// As the app reads them from LiteLLM's list: USD per second and per token.
const prices: Prices = {
  "gpt-live-transcribe": { audio_second: 0.017 / 60 },
  "gpt-realtime-2.1": {
    input: 4e-6,
    cached_input: 4e-7,
    output: 2.4e-5,
    audio_input: 3.2e-5,
  },
  "gpt-6.3-astra": { input: 8e-6, cached_input: 4e-7, output: 4e-5 },
  "gemini-transcribe-live-1": {
    input: 2.5e-6,
    output: 1.5e-5,
    audio_input: 2.5e-6,
  },
};

const now = new Date(2026, 11, 17, 14, 15);
const speech: CloudUsage = {
  minute: Math.floor(+now / 60000),
  provider: "openai_api",
  model: "gpt-live-transcribe",
  activity: "speech",
  requests: 2,
  audio_ms: 120000,
  input_tokens: 0,
  cached_input_tokens: 0,
  output_tokens: 0,
  audio_input_tokens: 0,
  estimated: false,
};
const cleanup: CloudUsage = {
  ...speech,
  provider: "codex",
  model: "gpt-6.3-astra",
  activity: "cleanup",
  requests: 1,
  audio_ms: 0,
  input_tokens: 1000,
  cached_input_tokens: 400,
  output_tokens: 50,
};

test("cloud totals keep cache inside input and subscriptions outside API cost", () => {
  const rows = [
    speech,
    cleanup,
    { ...speech, minute: speech.minute - 8 * 1440 },
  ];
  const { all, columns } = summarize(rows, 7, [], now, prices);
  expect(all).toMatchObject({
    requests: 3,
    minutes: 2,
    tokens: 1050,
    cached: 400,
    cost: 0.034,
    priced: 2,
  });
  // Cost by type: all of it here is transcription.
  expect(all.costAudio).toBeCloseTo(0.034, 6);
  expect(all.costInput + all.costCached + all.costOutput).toBe(0);
  expect(columns).toHaveLength(7);
  expect(columns.at(-1)?.sum).toEqual(all);
  expect(summarize(rows, 30, [], now, prices).all.requests).toBe(5);
  expect(summarize(rows, 1, ["codex"], now, prices).all.requests).toBe(2);
  expect(summarize(rows, 1, [], now, prices).columns).toHaveLength(24);
  expect(estimate(cleanup, prices)).toBeNull();
  const api = { ...cleanup, provider: "openai_api" };
  expect(estimate(api, prices)).toBeCloseTo(0.00696, 6);
  expect(estimate({ ...api, model: "unknown" }, prices)).toBeNull();
  // Before the price list has loaded, nothing has a cost.
  expect(estimate(api, {})).toBeNull();
  expect(summarize(rows, 7, [], now, {}).all).toMatchObject({
    requests: 3,
    priced: 0,
    cost: 0,
  });
});

test("a recording priced by its tokens has a cost only when the provider counted them", () => {
  const heard = {
    ...speech,
    provider: "gemini_api",
    model: "gemini-transcribe-live-1",
  };
  expect(estimate(heard, prices)).toBeNull();
  expect(
    estimate(
      {
        ...heard,
        audio_input_tokens: 3000,
        input_tokens: 20,
        output_tokens: 100,
      },
      prices,
    ),
  ).toBeCloseTo(3000 * 2.5e-6 + 20 * 2.5e-6 + 100 * 1.5e-5, 9);
  // A rate the request needed and the list lacks gives no cost.
  expect(
    estimate(
      { ...cleanup, provider: "openai_api", model: "gpt-live-transcribe" },
      prices,
    ),
  ).toBeNull();
  // GPT-Realtime-2.1 prices audio tokens separately from text/image + cached + output tokens.
  const realtime: CloudUsage = {
    ...speech,
    provider: "openai_api",
    model: "gpt-realtime-2.1",
    activity: "combined",
    audio_input_tokens: 250,
    input_tokens: 750,
    cached_input_tokens: 150,
    output_tokens: 40,
  };
  expect(estimate(realtime, prices)).toBeCloseTo(
    250 * 3.2e-5 + 600 * 4e-6 + 150 * 4e-7 + 40 * 2.4e-5,
    9,
  );
  expect(estimate({ ...realtime, audio_input_tokens: 0 }, prices)).toBeNull();
});

async function openUsage(
  page: Page,
  rows: CloudUsage[],
  saved?: Record<string, unknown>,
) {
  await page.addInitScript(
    ({ data, saved, prices }) => {
      if (saved && !sessionStorage.getItem("seeded")) {
        sessionStorage.setItem("seeded", "1");
        localStorage.setItem("talkmate.usage.v1", JSON.stringify(saved));
      }
      const callbacks = new Map<number, () => void>();
      let notify: () => void;
      Object.assign(window, {
        usageClosed: 0,
        __TAURI_OS_PLUGIN_INTERNALS__: { os_type: "windows" },
        __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
        __TAURI_INTERNALS__: {
          metadata: { currentWindow: { label: "main" } },
          transformCallback(callback: () => void) {
            callbacks.set(callbacks.size + 1, callback);
            return callbacks.size;
          },
          async invoke(
            command: string,
            args: { event: string; handler: number },
          ) {
            if (
              command === "plugin:event|listen" &&
              args.event === "cloud-usage-changed"
            ) {
              notify = callbacks.get(args.handler)!;
              return 1;
            }
            if (command === "get_cloud_usage") return data.slice();
            if (command === "get_cloud_prices") return prices;
            if (command === "get_app_settings") return { app_language: "en" };
            return null;
          },
        },
        clearUsage() {
          data.length = 0;
          notify();
        },
      });
    },
    {
      data: rows.map((r) => ({
        ...r,
        minute: Math.floor(Date.now() / 60000) + r.minute - speech.minute,
      })),
      saved,
      prices,
    },
  );
  await page.route("**/usage-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html><body><div id="root"></div><script type="module">
    import * as RefreshRuntime from '/@react-refresh';
    RefreshRuntime.injectIntoGlobalHook(window);
    window.$RefreshReg$=()=>{};
    window.$RefreshSig$=()=>type=>type;
    window.__vite_plugin_react_preamble_installed__=true;
    const {default: React}=await import('/node_modules/.vite/deps/react.js');
    const {default: ReactDOM}=await import('/node_modules/.vite/deps/react-dom_client.js');
    await import('/src/App.css');
    await import('/src/i18n/index.ts');
    const { TipLayer }=await import('/src/components/ui/TipLayer.tsx');
    const { UsageModal }=await import('/src/components/usage/UsageScreen.tsx');
    const Harness = () => {
      const [open, setOpen] = React.useState(true);
      return React.createElement(React.Fragment, null,
        React.createElement(TipLayer),
        open && React.createElement(UsageModal, { onClose() { window.usageClosed++; setOpen(false); } }));
    };
    ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(Harness));
  </script></body></html>`,
    }),
  );
  await page.goto("/usage-test");
}

test("Usage opens as a pop-up, filters providers, keeps choices and updates on new activity", async ({
  page,
}) => {
  await openUsage(page, [speech, { ...cleanup, estimated: true }]);
  const dialog = page.getByRole("dialog", { name: "Usage" });
  await expect(dialog).toBeVisible({ timeout: 15000 });
  const table = dialog.getByRole("table");
  // Cost is the default: the subscription has no price.
  await expect(
    dialog.getByRole("heading", { name: "Daily cost" }),
  ).toBeVisible();
  await expect(table.getByRole("row", { name: /gpt-6.3-astra/ })).toContainText(
    "Subscription",
  );
  await expect(
    table
      .getByRole("row", { name: /gpt-live-transcribe/ })
      .getByText("$0.03", { exact: true }),
  ).toBeVisible();
  await expect(dialog.getByText("Requests", { exact: true })).toHaveCount(0);
  await expect(dialog.getByText("Minutes", { exact: true })).toHaveCount(0);

  await dialog.getByRole("button", { name: "Tokens", exact: true }).click();
  await expect(
    dialog.getByRole("heading", { name: "Daily processed tokens" }),
  ).toBeVisible();
  await expect(table).toContainText("≈ 1.1K");
  const totals = dialog.locator("dl");
  await expect(totals).toContainText("Processed tokens≈ 1.1K");
  await expect(totals).toContainText("Cached input≈ 400");
  await expect(totals).toContainText("Uncached input≈ 600");
  await expect(totals).toContainText("Audio minutes2");

  await dialog.getByRole("button", { name: "Providers" }).click();
  await page.getByRole("menuitemcheckbox", { name: "Codex" }).click();
  await page.keyboard.press("Escape");
  await expect(dialog).toBeVisible();
  await expect(dialog.getByRole("button", { name: "Providers" })).toHaveText(
    "OpenAI API",
  );
  await expect(table).not.toContainText("Codex");

  await dialog.getByRole("button", { name: "Past 24h", exact: true }).click();
  await expect(
    dialog.getByRole("heading", { name: "Hourly processed tokens" }),
  ).toBeVisible();
  await page.reload();
  await expect(
    dialog.getByRole("heading", { name: "Hourly processed tokens" }),
  ).toBeVisible({ timeout: 15000 });
  await expect(table).not.toContainText("Codex");
  await dialog.getByRole("button", { name: "Hour", exact: true }).click();
  await expect(table.getByRole("columnheader")).toHaveText([
    "Hour",
    "OpenAI API",
    "Total",
    "Tokens",
  ]);
  await page.evaluate(() =>
    (window as unknown as { clearUsage: () => void }).clearUsage(),
  );
  await expect(
    dialog.getByText("No cloud activity in this period."),
  ).toBeVisible();

  await page.keyboard.press("Escape");
  await expect(dialog).toBeHidden();
  expect(await page.evaluate(() => (window as any).usageClosed)).toBe(1);
});

for (const metric of ["requests", "minutes"])
  test("saved " + metric + " view opens on Cost", async ({ page }) => {
    await openUsage(page, [speech], { days: 7, metric, hidden: [] });
    const dialog = page.getByRole("dialog", { name: "Usage" });
    await expect(
      dialog.getByRole("heading", { name: "Daily cost" }),
    ).toBeVisible({ timeout: 15000 });
    await expect(
      dialog.getByRole("button", { name: "7 days", exact: true }),
    ).toHaveAttribute("aria-pressed", "true");
    await expect(dialog.getByText("2 requests · API estimate")).toBeVisible();
    await dialog.getByRole("button", { name: "Close" }).click();
    await expect(dialog).toBeHidden();
  });

test("Combined speech is one request and the cost chart only includes priced API activity", async ({
  page,
}) => {
  await page.setViewportSize({ width: 830, height: 900 });
  await openUsage(page, [
    {
      ...speech,
      activity: "combined",
      model: "gemini-transcribe-live-1",
      provider: "gemini_api",
      requests: 1,
      audio_input_tokens: 5120,
    },
    { ...cleanup, minute: cleanup.minute - 1440 },
    { ...speech, minute: speech.minute - 1440 * 3 },
    {
      ...speech,
      minute: speech.minute - 1440 * 5,
      requests: 3,
      audio_ms: 240000,
    },
    { ...cleanup, minute: cleanup.minute - 1440 * 4, requests: 3 },
  ]);
  const dialog = page.getByRole("dialog", { name: "Usage" });
  const combined = dialog
    .getByRole("row")
    .filter({ hasText: "Transcription + Cleanup" });
  await expect(combined.getByText("$0.01", { exact: true })).toBeVisible({
    timeout: 15000,
  });
  await expect(combined).toContainText("Gemini API");
  await dialog.getByRole("button", { name: "7 days", exact: true }).click();
  await expect(
    dialog.getByRole("heading", { name: "Daily cost" }),
  ).toBeVisible();
  await expect(dialog.getByText("Subscription · 2.1K tokens")).toBeVisible();
  await expect(dialog.locator('svg[viewBox="0 0 100 100"] g')).toHaveCount(2);
  await expect(
    dialog.getByText("$0.11", { exact: true }).first(),
  ).toBeVisible();
  await dialog.getByRole("button", { name: "Day", exact: true }).click();
  await expect(dialog.getByRole("columnheader")).toHaveText([
    "Day",
    "Gemini API",
    "OpenAI API",
    "Total",
    "Tokens",
  ]);
  await expect(dialog.getByText("Cost by type")).toBeVisible();
  expect(
    await page.evaluate(() => document.documentElement.scrollWidth),
  ).toBeLessThanOrEqual(830);
});

test("unpriced API models show no cost and audio minutes keep their decimals", async ({
  page,
}) => {
  await openUsage(page, [
    { ...speech, requests: 1, audio_ms: 30000 },
    { ...cleanup, provider: "gemini_api", model: "unknown-model" },
  ]);
  const dialog = page.getByRole("dialog", { name: "Usage" });
  await expect(dialog.getByRole("heading", { name: "Daily cost" })).toBeVisible(
    { timeout: 15000 },
  );
  await expect(dialog.getByText("Subscription")).toHaveCount(0);
  await expect(dialog.getByText("1.1K tokens", { exact: true })).toBeVisible();
  await expect(
    dialog
      .getByRole("row", { name: /unknown-model/ })
      .getByRole("cell")
      .nth(1),
  ).toHaveText("—");
  // Only the priced provider is plotted.
  await expect(dialog.locator('svg[viewBox="0 0 100 100"] g')).toHaveCount(1);
  await expect(dialog.locator("dl")).toContainText("Audio minutes0.5");
  await dialog.getByRole("button", { name: "Tokens", exact: true }).click();
  await expect(
    dialog.getByRole("heading", { name: "Daily processed tokens" }),
  ).toBeVisible();
  await expect(dialog.getByText("Subscription")).toHaveCount(0);
  await dialog.getByRole("button", { name: "Day", exact: true }).click();
  await expect(dialog.getByRole("columnheader")).toHaveText([
    "Day",
    "OpenAI API",
    "Total",
    "Tokens",
  ]);
});

test("a cost below one cent keeps the digits that show it", async ({
  page,
}) => {
  await openUsage(page, [{ ...speech, audio_ms: 12000 }]);
  const row = page
    .getByRole("dialog", { name: "Usage" })
    .getByRole("row", { name: /gpt-live-transcribe/ });
  await expect(row.getByText("$0.0034", { exact: true })).toBeVisible({
    timeout: 15000,
  });
});

/** The installed version and What's New settings the sidebar sees. 1.0.0 is
    older than every tour. */
async function openSidebar(
  page: Page,
  width: number,
  {
    version = "1.0.0",
    showOnUpdate = false,
    lastSeen = "",
  }: { version?: string; showOnUpdate?: boolean; lastSeen?: string } = {},
  height = 700,
) {
  await page.setViewportSize({ width, height });
  await page.addInitScript(
    ({ version, showOnUpdate, lastSeen }) => {
      const settings = {
        app_language: "en",
        show_whats_new_on_update: showOnUpdate,
        whats_new_last_seen_version: lastSeen,
      };
      const sidebarTest = { usage: 0, settings: 0, changes: [] as string[] };
      Object.assign(window, {
        sidebarTest,
        __TAURI_OS_PLUGIN_INTERNALS__: { os_type: "windows" },
        __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
        __TAURI_INTERNALS__: {
          metadata: { currentWindow: { label: "main" } },
          transformCallback: () => 0,
          async invoke(command: string, args?: { version?: string }) {
            if (command === "plugin:app|version") return version;
            if (command === "get_app_settings") return { ...settings };
            if (command.startsWith("change_")) {
              sidebarTest.changes.push(`${command} ${args?.version ?? ""}`);
              if (command === "change_whats_new_last_seen_version_setting")
                settings.whats_new_last_seen_version = args!.version!;
            }
            return null;
          },
        },
      });
    },
    { version, showOnUpdate, lastSeen },
  );
  await page.route("**/sidebar-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html><body><div id="root" style="height:100vh;display:flex"></div><script type="module">
    import * as RefreshRuntime from '/@react-refresh';
    RefreshRuntime.injectIntoGlobalHook(window);
    window.$RefreshReg$=()=>{};
    window.$RefreshSig$=()=>type=>type;
    window.__vite_plugin_react_preamble_installed__=true;
    const {default: React}=await import('/node_modules/.vite/deps/react.js');
    const {default: ReactDOM}=await import('/node_modules/.vite/deps/react-dom_client.js');
    await import('/src/App.css');
    await import('/src/i18n/index.ts');
    const { TipLayer }=await import('/src/components/ui/TipLayer.tsx');
    const { Sidebar }=await import('/src/components/Sidebar.tsx');
    const { WhatsNewGate }=await import('/src/components/whats-new/index.ts');
    const Harness = () => {
      const [usage, setUsage] = React.useState(false);
      return React.createElement(React.Fragment, null,
        React.createElement(TipLayer),
        React.createElement(WhatsNewGate, { revealed: true }),
        React.createElement(Sidebar, {
          activeSection: 'home', onSectionChange() {},
          settingsOpen: false, onOpenSettings() { window.sidebarTest.settings++; },
          usageOpen: usage, onOpenUsage() { window.sidebarTest.usage++; setUsage(true); },
          onOpenSetupAssistant() {},
        }));
    };
    ReactDOM.createRoot(document.getElementById('root')).render(React.createElement(Harness));
  </script></body></html>`,
    }),
  );
  await page.goto("/sidebar-test");
}

test("the sidebar keeps four pages and puts Settings, Help and Usage in one row", async ({
  page,
}) => {
  await openSidebar(page, 1200);
  const home = page.getByRole("button", { name: "Home", exact: true });
  await expect(home).toBeVisible({ timeout: 15000 });
  for (const name of ["Notes", "Vocabulary", "Shortcuts"])
    await expect(page.getByRole("button", { name, exact: true })).toBeVisible();
  const settings = page.getByRole("button", { name: "Settings" });
  const help = page.getByRole("button", { name: "Help" });
  const usage = page.getByRole("button", { name: "Usage" });
  const boxes = await Promise.all(
    [settings, help, usage].map((b) => b.boundingBox()),
  );
  for (const box of boxes) {
    expect(box).toMatchObject({ width: 34, height: 34 });
    expect(box!.y).toBe(boxes[0]!.y);
  }
  expect(boxes[1]!.x - (boxes[0]!.x + 34)).toBe(2);
  expect(boxes[0]!.x - (await home.boundingBox())!.x).toBe(3);

  await usage.hover();
  const tip = page.locator(".tip");
  await expect(tip).toHaveText("Usage");
  expect((await tip.boundingBox())!.y).toBeLessThan(boxes[2]!.y);

  await usage.click();
  await expect(usage).toHaveAttribute("aria-current", "page");
  await expect(home).not.toHaveAttribute("aria-current", "page");
  expect(await page.evaluate(() => (window as any).sidebarTest.usage)).toBe(1);

  await help.click();
  const menu = page.getByRole("menu", { name: "Help" });
  // No release up to 1.0.0 has a tour, so What's new is hidden.
  await expect(menu.getByRole("menuitem")).toHaveText([
    "Setup assistant",
    "Email support",
  ]);
  const menuBox = (await menu.boundingBox())!;
  expect(menuBox.y + menuBox.height).toBeLessThanOrEqual(boxes[1]!.y);
});

test("in a narrow window the footer icons stack and Help opens to the right", async ({
  page,
}) => {
  await openSidebar(page, 900);
  const settings = page.getByRole("button", { name: "Settings" });
  await expect(settings).toBeVisible({ timeout: 15000 });
  const help = page.getByRole("button", { name: "Help" });
  const [a, b] = [await settings.boundingBox(), await help.boundingBox()];
  expect(a!.x).toBe(b!.x);
  expect(b!.y - (a!.y + 34)).toBe(2);
  await help.hover();
  const tip = page.locator(".tip");
  await expect(tip).toHaveText("Help");
  expect((await tip.boundingBox())!.x).toBeGreaterThan(b!.x + 34);
  await help.click();
  const menu = page.getByRole("menu", { name: "Help" });
  await expect(menu).toBeVisible();
  expect((await menu.boundingBox())!.x).toBeGreaterThanOrEqual(b!.x + 34);
});

/** 1.0.58's tour is a single card, Draw. Checks it and returns its dialog. */
async function expectDrawCard(page: Page) {
  const dialog = page.getByRole("dialog", { name: "What’s new" });
  await expect(dialog).toBeVisible({ timeout: 15000 });
  await expect(dialog.getByText("1 of 1")).toHaveCount(0);
  await expect(dialog.getByRole("heading")).toHaveText("Draw while you talk");
  await expect(dialog).toContainText(
    "Circle things on screen. TalkMate pastes lettered screenshots that match your words.",
  );
  // The only card is the last: Got it takes focus, beside Close, and no
  // cards wait behind it.
  await expect(dialog.getByRole("button", { name: "Got it" })).toBeFocused();
  await expect(dialog.getByRole("button")).toHaveCount(2);
  const behind = dialog.locator(":scope > div[aria-hidden]");
  await expect(behind).toHaveCount(2);
  for (const card of await behind.all())
    await expect(card).toHaveCSS("opacity", "0");
  return dialog;
}

const changes = (page: Page) =>
  page.evaluate(() => (window as any).sidebarTest.changes as string[]);

for (const [way, dismiss] of [
  ["Got it", (page) => page.getByRole("button", { name: "Got it" }).click()],
  ["Close", (page) => page.getByRole("button", { name: "Close" }).click()],
  ["Escape", (page) => page.keyboard.press("Escape")],
  ["a click outside", (page) => page.mouse.click(8, 8)],
] as [string, (page: Page) => Promise<void>][]) {
  test(`after the update, ${way} closes the Draw card and marks 1.0.58 seen`, async ({
    page,
  }) => {
    await openSidebar(page, 1200, {
      version: "1.0.58",
      showOnUpdate: true,
      lastSeen: "1.0.57",
    });
    const dialog = await expectDrawCard(page);
    await dismiss(page);
    await expect(dialog).toBeHidden();
    await expect
      .poll(() => changes(page))
      .toEqual(["change_whats_new_last_seen_version_setting 1.0.58"]);
  });
}

test("Help reopens the Draw card each time, even once seen", async ({
  page,
}) => {
  await page.emulateMedia({ colorScheme: "light" });
  // 1.0.60 has no tour of its own, so Help opens 1.0.58's, already seen.
  await openSidebar(page, 1200, { version: "1.0.60", lastSeen: "1.0.58" });
  const help = page.getByRole("button", { name: "Help" });
  await expect(help).toBeVisible({ timeout: 15000 });
  const menu = page.getByRole("menu", { name: "Help" });
  for (const close of ["Got it", "Escape"]) {
    await help.click();
    await expect(menu.getByRole("menuitem")).toHaveText([
      "What’s new",
      "Setup assistant",
      "Email support",
    ]);
    await menu.getByRole("menuitem", { name: "What’s new" }).click();
    const dialog = await expectDrawCard(page);
    await expect(dialog.getByRole("heading")).toHaveCSS(
      "color",
      "rgb(28, 28, 28)",
    );
    if (close === "Escape") await page.keyboard.press("Escape");
    else await dialog.getByRole("button", { name: close }).click();
    await expect(dialog).toBeHidden();
  }
  // Seen already, so nothing is written.
  expect(await changes(page)).toEqual([]);
});

test("in a narrow dark window with reduced motion, Help opens the Draw card at rest", async ({
  page,
}) => {
  await page.emulateMedia({ colorScheme: "dark", reducedMotion: "reduce" });
  // The smallest window the app allows.
  await openSidebar(page, 900, { version: "1.0.58", lastSeen: "1.0.58" }, 600);
  const help = page.getByRole("button", { name: "Help" });
  await expect(help).toBeVisible({ timeout: 15000 });
  await help.click();
  const menu = page.getByRole("menu", { name: "Help" });
  await expect(menu.getByRole("menuitem").first()).toHaveText("What’s new");
  // Beside Help, in the narrow rail.
  expect((await menu.boundingBox())!.x).toBeGreaterThanOrEqual(
    (await help.boundingBox())!.x + 34,
  );
  await menu.getByRole("menuitem", { name: "What’s new" }).click();

  const dialog = await expectDrawCard(page);
  // Nothing moves, even as the card opens, and the picture shows its last
  // frame: the caption is typed out in full.
  expect(
    await dialog.evaluate((el) => el.getAnimations({ subtree: true }).length),
  ).toBe(0);
  await expect(
    dialog.getByText("“Make A bolder and give B more room.”"),
  ).toBeVisible();
  await expect(dialog.getByRole("heading")).toHaveCSS(
    "color",
    "rgb(253, 252, 252)",
  );
  // The card fits the window.
  const box = (await dialog.boundingBox())!;
  expect(box.y).toBeGreaterThanOrEqual(0);
  expect(box.y + box.height).toBeLessThanOrEqual(600);
  expect(box.x + box.width).toBeLessThanOrEqual(900);

  await page.keyboard.press("Enter");
  await expect(dialog).toBeHidden();
});
