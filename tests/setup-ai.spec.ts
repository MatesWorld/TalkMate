import { reactBoot } from "./reactBoot";
import { initWithEvents } from "./nativeEvents";
import { test, expect, type Page } from "@playwright/test";
import {
  aiModelsStatus,
  installAiModels,
  type AiModelsFixture,
} from "./aiModels";

// Setup's "Your AI" step: what each way to connect asks for, and what is
// used for speech and cleanup once it is connected.

const signedOut = { ready: false, problem: "not_signed_in", action: "sign_in" };
const signedIn = { ready: true, problem: null, action: null };
const notInstalled = {
  ready: false,
  problem: "not_installed",
  action: "install",
  install: { command: "install", installing: false, failed: false },
};

/** A new computer: no program installed, no key stored. */
function newComputer(changes: Record<string, object> = {}) {
  const status = aiModelsStatus({ installed: [], speech: null, cleanup: null });
  const [chatgpt] = status.text;
  status.text = [
    "chatgpt",
    "codex",
    "openai_api",
    "claude_code",
    "claude_api",
    "antigravity",
    "gemini_api",
  ].map((id) => ({
    ...structuredClone(chatgpt),
    id,
    name: id,
    ...(["codex", "claude_code", "antigravity"].includes(id)
      ? structuredClone(notInstalled)
      : signedOut),
    ...changes[id],
  }));
  return Object.assign(status, {
    cloud: {
      speech: null,
      openai_batch: true,
      openai_realtime: false,
      gemini_batch: true,
      smart: false,
      delay: "low",
    },
  });
}

async function mountStep(
  page: Page,
  status: AiModelsFixture,
  { theme = "light", language = "en" } = {},
) {
  await page.addInitScript(installAiModels, status);
  await initWithEvents(page, {}, (events) => {
    const models = (window as any).aiModels;
    models.emit = (payload: unknown) =>
      events.emit("ai-models-status", payload);
    Object.assign(window, {
      opened: [],
      __TAURI_OS_PLUGIN_INTERNALS__: { platform: "macos" },
      __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
      __TAURI_INTERNALS__: {
        metadata: { currentWindow: { label: "setup" } },
        transformCallback: events.transformCallback,
        invoke: async (command: string, args: any) => {
          if (command === "plugin:event|listen") return events.listen(args);
          if (command === "plugin:opener|open_url")
            return (window as any).opened.push(args.url);
          const test = window as any;
          if (test.fails === command) {
            test.fails = null;
            throw { problem: "unreachable", message: "cannot be reached" };
          }
          if (test.held === command) {
            test.held = null;
            await new Promise((resolve) => (test.release = resolve));
          }
          return models.handle(command, args)?.value ?? null;
        },
      },
    });
  });
  await page.route("**/setup-ai-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html><body><div id="root"></div><script type="module">
        ${reactBoot}
        document.documentElement.dataset.theme = "${theme}";
        const { applyLanguage } = await import('/src/i18n/index.ts');
        applyLanguage("${language}");
        const { useSettingsStore } = await import('/src/stores/settingsStore.ts');
        useSettingsStore.setState({ isLoading: false, settings: { app_language: "${language}", cloud_speech: null } });
        const { followAiModels } = await import('/src/stores/aiModelsStore.ts');
        followAiModels();
        const { default: Wizard } = await import('/src/components/onboarding/OnboardingWizard.tsx');
        ReactDOM.createRoot(document.getElementById('root')).render(
          React.createElement(Wizard, { initialStep: 3, onReady() {}, onComplete() {} }));
      </script></body></html>`,
    }),
  );
  await page.setViewportSize({ width: 1280, height: 800 });
  await page.goto("/setup-ai-test");
}

const settings = (page: Page) =>
  page.evaluate(() => {
    const { status } = (window as any).aiModels;
    return {
      cleanup: status.cleanup?.provider ?? null,
      speech: status.cloud.speech,
      realtime: status.cloud.openai_realtime,
      smart: status.cloud.smart,
    };
  });
const calls = (page: Page): Promise<string[]> =>
  page.evaluate(() => (window as any).aiModels.calls);
/** The browser is done: the provider is signed in. */
const signInDone = (page: Page, id: string, extra = {}) =>
  page.evaluate(
    ([id, changes]) => {
      const models = (window as any).aiModels;
      Object.assign(
        models.status.text.find((one: any) => one.id === id),
        changes,
      );
      models.push();
    },
    [id, { ...signedIn, ...extra }] as const,
  );

/** The next `command` fails. */
const failNext = (page: Page, command: string) =>
  page.evaluate((name) => {
    (window as any).fails = name;
  }, command);

const heading = (page: Page) => page.getByRole("heading", { level: 1 });
const button = (page: Page, name: string) =>
  page.getByRole("button", { name, exact: true });
const brandRow = (page: Page, name: string) =>
  page.getByRole("button", { name: new RegExp(`^${name}( |$)`) });

test(
  "ChatGPT's subscription cleans up, and speech stays on the computer",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountStep(page, newComputer());
    await expect(page.locator('[aria-current="step"]')).toHaveText("Your AI");
    await expect(heading(page)).toHaveText("Bring your own AI.");
    await expect(button(page, "Continue")).toHaveCount(0);

    await brandRow(page, "ChatGPT").click();
    await expect(
      page.getByRole("group", { name: "ChatGPT" }).getByRole("button"),
    ).toHaveText(["Subscription", "Codex", "API key"]);
    await button(page, "Sign in").click();
    await expect(page.getByRole("status")).toHaveText("Waiting for browser…");
    // The page can be opened again.
    await button(page, "Open browser again").click();
    expect((await calls(page)).filter((c) => c === "sign_in_chatgpt")).toEqual([
      "sign_in_chatgpt",
      "sign_in_chatgpt",
    ]);
    await signInDone(page, "chatgpt");

    await expect(heading(page)).toHaveText("ChatGPT is ready.");
    await expect(brandRow(page, "ChatGPT")).toContainText("Subscription");
    await expect(page.getByRole("img", { name: "Connected" })).toBeVisible();
    await expect(button(page, "Not now")).toHaveCount(0);
    expect(await settings(page)).toMatchObject({
      cleanup: "chatgpt",
      speech: "local",
    });
    // Setup goes on: it gets the speech model, and no cleanup model.
    await button(page, "Continue").click();
    await expect(heading(page)).not.toHaveText("ChatGPT is ready.");
  },
);

test("Codex and Claude Code install and sign in with one button", async ({
  page,
}) => {
  await mountStep(page, newComputer());
  await page.evaluate(() => ((window as any).aiModels.holdInstalls = true));
  await brandRow(page, "ChatGPT").click();
  await button(page, "Codex").click();
  await button(page, "Install and sign in").click();
  await expect(page.getByRole("status")).toHaveText("Installing…");
  // An install that fails says so and can be tried again.
  await page.evaluate(() =>
    (window as any).aiModels.finishInstall("codex", { succeeded: false }),
  );
  await expect(page.getByRole("alert")).toHaveText("Could not install.");
  await button(page, "Install and sign in").click();
  await expect(page.getByRole("alert")).toHaveCount(0);
  // It goes on installing while another choice shows, and picks up there.
  await button(page, "API key").click();
  await expect(page.getByPlaceholder("Enter API key")).toBeFocused();
  await button(page, "Codex").click();
  await expect(page.getByRole("status")).toHaveText("Installing…");
  await page.evaluate(() => (window as any).aiModels.finishInstall("codex"));
  await expect(heading(page)).toHaveText("ChatGPT is ready.");
  await expect(brandRow(page, "ChatGPT")).toContainText("Codex");
  expect(await calls(page)).toContain("codex_account:sign_in");
  expect(await settings(page)).toMatchObject({
    cleanup: "codex",
    speech: "local",
  });

  // Another brand takes its place.
  await brandRow(page, "Claude").click();
  await button(page, "Install and sign in").click();
  await page.evaluate(() =>
    (window as any).aiModels.finishInstall("claude_code"),
  );
  const code = page.getByPlaceholder("Paste code");
  await expect(code).toBeFocused();
  await expect(button(page, "Finish")).toBeDisabled();
  await button(page, "Open browser again").click();
  expect(await page.evaluate(() => (window as any).opened)).toEqual([
    "https://accounts.google.com/sign-in",
  ]);
  // The browser can finish by itself, without the code.
  await signInDone(page, "claude_code");
  await expect(heading(page)).toHaveText("Claude is ready.");
  await expect(brandRow(page, "ChatGPT")).not.toContainText("Codex");
  expect((await settings(page)).cleanup).toBe("claude_code");
});

test("Antigravity's code connects it for speech and cleanup", async ({
  page,
}) => {
  await mountStep(page, newComputer({ antigravity: signedOut }));
  await brandRow(page, "Gemini").click();
  // Installed already: only the sign-in is left.
  await button(page, "Sign in").click();
  // A code is good for one try: after a wrong one, the sign-in starts over.
  await page.getByPlaceholder("Paste code").fill("wrong");
  await failNext(page, "finish_ai_plan_sign_in");
  await button(page, "Finish").click();
  await expect(page.getByRole("alert")).toHaveText(
    "Could not sign in. Try again.",
  );
  await button(page, "Sign in").click();
  await expect(page.getByRole("alert")).toHaveCount(0);
  await expect(page.getByPlaceholder("Paste code")).toHaveValue("");
  await page.getByPlaceholder("Paste code").fill("a-code");
  await button(page, "Finish").click();
  await expect(heading(page)).toHaveText("Gemini is ready.");
  expect(await settings(page)).toMatchObject({
    cleanup: "antigravity",
    speech: "antigravity",
  });
});

test("an API key is checked, then used for all its provider does", async ({
  page,
}) => {
  await mountStep(page, newComputer());
  await brandRow(page, "Gemini").click();
  await button(page, "API key").click();
  const key = page.getByPlaceholder("Enter API key");
  await expect(key).toHaveAttribute("type", "password");
  await key.fill("short");
  await key.press("Enter");
  await expect(page.getByRole("alert")).toHaveText(
    "This is not a valid API key. Check it and try again.",
  );
  await expect(heading(page)).toHaveText("Bring your own AI.");
  await key.fill("a-test-key");
  await button(page, "Save").click();
  await expect(heading(page)).toHaveText("Gemini is ready.");
  expect(await settings(page)).toMatchObject({
    cleanup: "gemini_api",
    speech: "gemini_api",
    smart: true,
  });

  await brandRow(page, "ChatGPT").click();
  await button(page, "API key").click();
  await key.fill("a-test-key");
  await button(page, "Save").click();
  await expect(heading(page)).toHaveText("ChatGPT is ready.");
  expect(await settings(page)).toMatchObject({
    cleanup: "openai_api",
    speech: "openai_api",
    realtime: true,
  });

  // Claude takes no audio, so speech goes back to the computer.
  await brandRow(page, "Claude").click();
  await button(page, "API key").click();
  await key.fill("a-test-key");
  await button(page, "Save").click();
  await expect(heading(page)).toHaveText("Claude is ready.");
  expect(await settings(page)).toMatchObject({
    cleanup: "claude_api",
    speech: "local",
  });
});

test("a program that is signed in already is used at once, and a stored key only when chosen", async ({
  page,
}) => {
  await mountStep(
    page,
    newComputer({ claude_code: signedIn, claude_api: signedIn }),
  );
  await expect(heading(page)).toHaveText("Bring your own AI.");
  await brandRow(page, "Claude").click();
  await expect(heading(page)).toHaveText("Claude is ready.");
  expect((await settings(page)).cleanup).toBe("claude_code");
  await brandRow(page, "Claude").click();
  await button(page, "API key").click();
  await expect(brandRow(page, "Claude")).toContainText("API key");
  expect((await settings(page)).cleanup).toBe("claude_api");
  // Opening the one in use changes nothing.
  await brandRow(page, "Claude").click();
  await expect(button(page, "API key")).toHaveAttribute("aria-pressed", "true");
  await expect(page.locator(".setup-ai-controls")).toHaveCount(0);
});

test("a choice made while another is being saved is the only one used", async ({
  page,
}) => {
  await mountStep(page, newComputer({ claude_code: signedIn }));
  await page.evaluate(() => ((window as any).held = "change_cloud_speech"));
  await brandRow(page, "Gemini").click();
  await button(page, "API key").click();
  await page.getByPlaceholder("Enter API key").fill("a-test-key");
  await button(page, "Save").click();
  await expect
    .poll(() => page.evaluate(() => typeof (window as any).release))
    .toBe("function");
  await brandRow(page, "Claude").click();
  await page.evaluate(() => (window as any).release());
  await expect(heading(page)).toHaveText("Claude is ready.");
  expect(await settings(page)).toMatchObject({
    cleanup: "claude_code",
    speech: "local",
  });
});

test("going back to the one in use undoes a switch still being saved", async ({
  page,
}) => {
  await mountStep(page, newComputer({ claude_code: signedIn }));
  await brandRow(page, "Claude").click();
  await expect(heading(page)).toHaveText("Claude is ready.");
  await page.evaluate(() => ((window as any).held = "change_cloud_speech"));
  await brandRow(page, "Gemini").click();
  await button(page, "API key").click();
  await page.getByPlaceholder("Enter API key").fill("a-test-key");
  await button(page, "Save").click();
  await expect
    .poll(() => page.evaluate(() => typeof (window as any).release))
    .toBe("function");
  await brandRow(page, "Claude").click();
  await page.evaluate(() => (window as any).release());
  await expect(page.locator(".setup-ai-ways")).toHaveCount(0);
  await expect(heading(page)).toHaveText("Claude is ready.");
  expect(await settings(page)).toMatchObject({
    cleanup: "claude_code",
    speech: "local",
  });
});

test("a choice that is only half saved is not shown as connected", async ({
  page,
}) => {
  await mountStep(page, newComputer());
  await brandRow(page, "ChatGPT").click();
  await button(page, "API key").click();
  const key = page.getByPlaceholder("Enter API key");
  for (const command of ["change_cloud_speech", "change_ai_models_settings"]) {
    await failNext(page, command);
    await key.fill("a-test-key");
    await button(page, "Save").click();
    await expect(page.getByRole("alert")).toBeVisible();
    await expect(heading(page)).toHaveText("Bring your own AI.");
    expect((await settings(page)).speech).not.toBe("openai_api");
  }
  await key.fill("a-test-key");
  await button(page, "Save").click();
  await expect(heading(page)).toHaveText("ChatGPT is ready.");
  expect(await settings(page)).toMatchObject({
    cleanup: "openai_api",
    speech: "openai_api",
    realtime: true,
  });
});

test("a sign-in left for another choice does not take its place", async ({
  page,
}) => {
  await mountStep(page, newComputer());
  await brandRow(page, "ChatGPT").click();
  await button(page, "Sign in").click();
  await expect(page.getByRole("status")).toBeVisible();
  await brandRow(page, "Claude").click();
  await signInDone(page, "chatgpt");
  await expect(heading(page)).toHaveText("Bring your own AI.");
  expect((await settings(page)).cleanup).not.toBe("chatgpt");
  await button(page, "Not now").click();
  await expect(heading(page)).not.toHaveText("Bring your own AI.");
});

for (const [language, theme] of [
  ["en", "dark"],
  ["de", "light"],
  ["ru", "dark"],
  ["ar", "light"],
]) {
  test(`the open choices fit setup's frames in ${language}`, async ({
    page,
  }) => {
    await mountStep(page, newComputer(), { theme, language });
    await brandRow(page, "ChatGPT").click();
    for (const viewport of [
      { width: 1280, height: 800 },
      { width: 1038, height: 547 },
      { width: 520, height: 700 },
      { width: 420, height: 700 },
    ]) {
      await page.setViewportSize(viewport);
      await expect(page.locator(".setup-actions button")).toBeInViewport({
        ratio: 1,
      });
      await expect(heading(page)).toBeInViewport({ ratio: 1 });
      const overflowing = await page
        .locator(".setup-ai, .setup-ai button, .setup-ai-ways")
        .evaluateAll((parts) =>
          parts
            .filter((part) => part.scrollWidth > part.clientWidth)
            .map((part) => part.textContent),
        );
      expect(overflowing).toEqual([]);
      const card = (await page.locator(".setup-ai").boundingBox())!;
      const ways = (await page.locator(".setup-ai-ways").boundingBox())!;
      expect(ways.x).toBeGreaterThanOrEqual(card.x);
      expect(ways.x + ways.width).toBeLessThanOrEqual(card.x + card.width);
      const bar = (await page.locator(".setup-nav").boundingBox())!;
      const title = (await heading(page).boundingBox())!;
      expect(title.y).toBeGreaterThanOrEqual(bar.y + bar.height);
    }
  });
}
