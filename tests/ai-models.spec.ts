import { test, expect, type Page } from "@playwright/test";
import {
  aiModelsStatus,
  installAiModels,
  type AiModelsFixture,
} from "./aiModels";

/** Mounts Settings → AI Models on `status`, with the bridge stood in for. */
async function mountAiModels(
  page: Page,
  status: AiModelsFixture,
  options: {
    devices?: boolean;
    cloudSpeech?: "codex" | "antigravity";
    width?: number | string;
  } = {},
) {
  const { cloudSpeech = null, width = 720 } = options;
  await page.addInitScript(installAiModels, status);
  await page.addInitScript(() => {
    const callbacks = new Map<number, (event: unknown) => void>();
    const listeners = new Map<string, number[]>();
    let nextId = 0;
    const models = (window as any).aiModels;
    models.emit = (payload: unknown) =>
      listeners
        .get("ai-models-status")
        ?.forEach((handler) =>
          callbacks.get(handler)?.({ event: "ai-models-status", payload }),
        );
    Object.assign(window, {
      __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
      __TAURI_INTERNALS__: {
        transformCallback: (callback: (event: unknown) => void) => {
          callbacks.set(++nextId, callback);
          return nextId;
        },
        invoke: async (command: string, args: any) => {
          if (command === "plugin:event|listen") {
            listeners.set(args.event, [
              ...(listeners.get(args.event) ?? []),
              args.handler,
            ]);
            return args.handler;
          }
          return models.handle(command, args)?.value ?? null;
        },
      },
    });
  });
  const containerStyle = JSON.stringify({
    width,
    maxWidth: "100%",
    boxSizing: "border-box",
    padding: 24,
  });
  await page.route("**/ai-models-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html><body style="margin:0"><div id="root"></div><script type="module">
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
      useSettingsStore.setState({ isLoading: false, settings: { app_language: 'en', cloud_speech: ${JSON.stringify(cloudSpeech)} } });
      const { followAiModels } = await import('/src/stores/aiModelsStore.ts');
      followAiModels();
      const { AiModelsSettings } = await import('/src/components/settings/ai-models/AiModelsSettings.tsx');
      const { DevicesSettings } = await import('/src/components/settings/devices/DevicesSettings.tsx');
      const { AppToaster } = await import('/src/components/AppToaster.tsx');
      const { WhatsNewGate } = await import('/src/components/whats-new/index.ts');
      ReactDOM.createRoot(document.getElementById('root')).render(React.createElement('div', { style: ${containerStyle} }, [React.createElement(${options.devices ? "DevicesSettings" : "AiModelsSettings"}, { key: 'screen' }), React.createElement(AppToaster, { key: 'toaster' }), React.createElement(WhatsNewGate, { key: 'whats-new', revealed: true })]));
    </script></body></html>`,
    }),
  );
  await page.goto("/ai-models-test");
  await (
    options.devices
      ? page.getByRole("heading", { name: "Model sharing" })
      : page.getByRole("combobox", { name: "Speech", exact: true })
  ).waitFor({ timeout: 15000 });
}

const calls = (page: Page): Promise<string[]> =>
  page.evaluate(() => (window as any).aiModels.calls);

test("Codex in Speech installs, signs in without enabling early, locks Cleanup with Writing style, and restores on local switch", async ({
  page,
}) => {
  const status = aiModelsStatus({
    installed: ["fluid_speech_pro", "rumble_2_flash", "s1_mini"],
    cleanup: null,
    languages: { fluid_speech_pro: ["en", "de"] },
  });
  status.dictation_languages = ["en", "de"];
  const codex = status.text.find((one) => one.id === "codex")!;
  Object.assign(codex, {
    ready: false,
    problem: "not_installed",
    action: "install",
    version: null,
    latest_version: null,
    install: {
      command: "irm https://chatgpt.com/codex/install.ps1 | iex",
      installing: false,
      failed: false,
    },
  });
  await mountAiModels(page, status);
  await page.evaluate(() => ((window as any).aiModels.holdInstalls = true));

  // No separate Codex row/dialog: Speech and Cleanup stay in place.
  const speech = page.getByRole("combobox", { name: "Speech", exact: true });
  const cleanup = page.getByRole("combobox", { name: "Cleanup", exact: true });
  await expect(speech).toHaveText("Fluid Speech Pro");
  await expect(cleanup).toHaveText("Off");
  await expect(
    page.getByRole("combobox", { name: "Writing style" }),
  ).toHaveCount(0);
  await expect(
    page.getByText("Skips dictations that aren't in English."),
  ).toBeVisible();

  // Clicking unready ChatGPT under Your AI accounts keeps Speech
  // open and shows only Speed, Accuracy, Languages (no Cleanup row or disclosure)
  // plus installer controls.
  const list = await openModels(page, "Speech");
  await expect(list.getByText("On this computer")).toBeVisible();
  await expect(list.getByText("Your AI accounts")).toBeVisible();
  await list.getByRole("option", { name: "ChatGPT", exact: true }).click();
  await expect(list.getByRole("heading", { name: "ChatGPT" })).toBeVisible();
  const details = list.locator("[data-details-pane]");
  const speechLabels = await details
    .locator("[data-meters] > * > span:first-child")
    .allTextContents();
  expect(speechLabels).toEqual(["Speed", "Accuracy", "Languages"]);
  await expect(details.getByRole("img", { name: "1/5" })).toBeVisible();
  await expect(details.getByRole("img", { name: "5/5" })).toBeVisible();
  await expect(
    details.getByRole("img", { name: "1/5" }),
  ).toHaveAccessibleDescription(/estimate/);
  await expect(
    details.getByRole("img", { name: "5/5" }),
  ).toHaveAccessibleDescription(/estimate/);
  await expect(
    details.getByRole("button", { name: /Languages/ }),
  ).toContainText("15+");
  await expect(details.locator("p")).toHaveCount(0);
  await expect(details.getByText("Not installed")).toHaveCount(0);
  await expect(details.getByRole("button", { name: "Install" })).toBeVisible();
  await expect(
    details.getByText("Installs with the official installer."),
  ).toHaveCount(0);

  // Official installer: Show command, Install, failure + Retry, success.
  await list.getByRole("button", { name: "Show command" }).click();
  await expect(
    list.getByText("irm https://chatgpt.com/codex/install.ps1 | iex"),
  ).toBeVisible();
  await list.getByRole("button", { name: "Hide command" }).click();
  await list.getByRole("button", { name: "Install" }).click();
  await expect(list.getByText("Installing…")).toBeVisible();
  await page.evaluate(() =>
    (window as any).aiModels.finishInstall("codex", { succeeded: false }),
  );
  await expect(list.getByRole("alert")).toHaveText("Could not install.");
  await list.getByRole("button", { name: "Retry" }).click();
  await page.evaluate(() =>
    (window as any).aiModels.finishInstall("codex", {
      succeeded: true,
      version: "0.10.0",
      latest_version: "0.10.0",
    }),
  );

  // Sign in uses existing codexAccount (not code/paste modal), shows no
  // version/status labels, and leaves Speech on the local model until chosen.
  await expect(details.getByText("Not signed in")).toHaveCount(0);
  await expect(details.getByText(/0\.10\.0/)).toHaveCount(0);
  await expect(details.getByRole("button", { name: "Refresh" })).toBeVisible();
  await list.getByRole("button", { name: "Sign in", exact: true }).click();
  await expect(page.getByRole("dialog")).toHaveCount(0);
  await expect(details.getByText("Signed in")).toHaveCount(0);
  await expect(details.getByRole("button", { name: "Sign out" })).toBeVisible();
  await expect(
    details.getByRole("button", { name: "Sign in", exact: true }),
  ).toHaveCount(0);
  await expect(speech).toHaveText("Fluid Speech Pro");

  // Choosing ChatGPT turns on Codex speech, updates both triggers,
  // shows Writing style even though previous cleanup was Off, and hides
  // English-only.
  await list.getByRole("option", { name: "ChatGPT", exact: true }).click();
  await expect(speech).toHaveText("ChatGPT");
  await expect(cleanup).toHaveText("ChatGPT");
  await expect(
    page.getByRole("combobox", { name: "Writing style" }),
  ).toBeVisible();
  await expect(
    page.getByText("Skips dictations that aren't in English."),
  ).toHaveCount(0);
  expect(await calls(page)).toEqual([
    "install_ai_plan:codex",
    "install_ai_plan:codex",
    "codex_account:sign_in",
    "change_cloud_speech:codex",
  ]);

  // Switching back to a local speech model restores previous Cleanup (Off).
  const speechAgain = await openModels(page, "Speech");
  await speechAgain.getByRole("option", { name: /Rumble 2 Flash/ }).click();
  await expect(speech).toHaveText("Rumble 2 Flash");
  await expect(cleanup).toHaveText("Off");
  await expect(
    page.getByRole("combobox", { name: "Writing style" }),
  ).toHaveCount(0);
  expect(await calls(page)).toEqual([
    "install_ai_plan:codex",
    "install_ai_plan:codex",
    "codex_account:sign_in",
    "change_cloud_speech:codex",
    "change_ai_models_settings",
    'settings:{"speech_model":"rumble_2_flash"}',
    "change_cloud_speech:null",
    "prepare_speech_model:rumble_2_flash",
  ]);
});

function withAntigravity(ready: boolean) {
  const status = aiModelsStatus();
  status.text.push({
    id: "antigravity",
    name: "Gemini",
    kind: "chat",
    ready,
    problem: ready ? null : "not_signed_in",
    action: ready ? "use" : "sign_in",
    link: null,
    account: null,
    writing_style: true,
    models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon" }],
    default_model: "another-model",
    install: null,
    version: null,
    latest_version: null,
  });
  return status;
}

test("Antigravity signs in from Speech, switches from Codex, and restores local choices on sign-out", async ({
  page,
}) => {
  await mountAiModels(page, withAntigravity(false), { cloudSpeech: "codex" });
  const speech = page.getByRole("combobox", { name: "Speech", exact: true });
  const cleanup = page.getByRole("combobox", { name: "Cleanup", exact: true });
  const list = await openModels(page, "Speech");
  const anti = list.getByRole("option", { name: "Gemini", exact: true });
  await expect(
    list.getByRole("option").filter({ hasText: /ChatGPT|Gemini/ }),
  ).toHaveText([/ChatGPT/, /Gemini/]);
  await anti.click();
  await list.getByRole("button", { name: "Sign in", exact: true }).click();
  const dialog = page.getByRole("dialog");
  await dialog.getByRole("textbox").fill("sample-code");
  await dialog.getByRole("button", { name: "Finish" }).click();
  await expect(speech).toHaveText("ChatGPT");
  await openModels(page, "Speech");
  await anti.click();
  await expect(speech).toHaveText("Gemini");
  await openModels(page, "Speech");
  await expect(list.getByText("Gemini 4 Neon")).toHaveCount(0);
  await expect(cleanup).toBeDisabled();
  await expect(cleanup).toHaveText("Gemini");
  await list.getByRole("button", { name: "Sign out" }).click();
  await expect(speech).toHaveText("Fluid Speech Pro");
  await expect(cleanup).toHaveText("S1-mini");
  expect(await calls(page)).toEqual([
    "sign_in_ai_plan",
    "finish_ai_plan_sign_in",
    "change_cloud_speech:antigravity",
    "change_cloud_speech:null",
    "sign_out_antigravity",
  ]);
});

test("local speech restores the previous cleanup after Antigravity", async ({
  page,
}) => {
  const status = withAntigravity(true);
  status.text.find((plan) => plan.id === "antigravity")!.dictation_model =
    "gemini-4-neon";
  await mountAiModels(page, status, { cloudSpeech: "antigravity" });
  const list = await openModels(page, "Speech");
  await list
    .getByRole("option", { name: "Fluid Speech Pro", exact: true })
    .click();
  await expect(
    page.getByRole("combobox", { name: "Speech", exact: true }),
  ).toHaveText("Fluid Speech Pro");
  await expect(
    page.getByRole("combobox", { name: "Cleanup", exact: true }),
  ).toHaveText("S1-mini");
  expect(await calls(page)).toContain("change_cloud_speech:null");
});

test("Antigravity text access alone cannot enable speech", async ({ page }) => {
  await mountAiModels(page, withAntigravity(true));
  const list = await openModels(page, "Speech");
  await list.getByRole("option", { name: "Gemini", exact: true }).click();
  await expect(list.getByText("Not available")).toBeVisible();
  await expect(
    page.getByRole("combobox", { name: "Speech", exact: true }),
  ).toHaveText("Fluid Speech Pro");
  expect(await calls(page)).toEqual([]);
});

test("Codex speech locks both models and effort without changing standalone cleanup", async ({
  page,
}) => {
  const status = aiModelsStatus({ installed: ["fluid_speech_pro", "s1_mini"] });
  await mountAiModels(page, status, { cloudSpeech: "codex" });
  const cleanup = page.getByRole("combobox", { name: "Cleanup", exact: true });
  await expect(cleanup).toBeDisabled();
  const model = page.getByRole("combobox", { name: "Model", exact: true });
  await expect(model).toHaveText(["GPT-6.3 Astra", "GPT-6.3 Astra"]);
  for (const item of await model.all()) await expect(item).toBeDisabled();
  await expect(page.getByRole("combobox", { name: "Effort" })).toBeDisabled();
  await expect(page.getByRole("combobox", { name: "Effort" })).toHaveText(
    "Low",
  );
  const explanation =
    "GPT-6.3 Astra transcribes and cleans up together at Low effort.";
  await expect(page.getByText(explanation)).toBeVisible();
  await expect(cleanup).toHaveAccessibleDescription(explanation);
  await expect(
    page.getByRole("button", { name: "More information" }),
  ).toHaveCount(0);
  expect(await calls(page)).toEqual([]);
  const speech = await openModels(page, "Speech");
  await speech.getByRole("option", { name: "Fluid Speech Pro" }).click();
  await expect(cleanup).toBeEnabled();
  await expect(cleanup).toHaveText("S1-mini");
});

test("switching from Codex speech to an uninstalled local speech model handles cancel, error, re-pick, and completion", async ({
  page,
}) => {
  const status = aiModelsStatus({
    installed: ["fluid_speech_pro", "s1_mini"],
    cleanup: "s1_mini",
  });
  Object.assign(
    status.text.find((one) => one.id === "codex")!,
    {
      ready: true,
      problem: null,
      action: null,
    },
  );
  await mountAiModels(page, status, { cloudSpeech: "codex" });
  await page.evaluate(() => ((window as any).aiModels.holdDownloads = true));

  const speech = page.getByRole("combobox", { name: "Speech", exact: true });
  const cleanup = page.getByRole("combobox", { name: "Cleanup", exact: true });

  // Starting a download keeps Codex speech & Cleanup locked until done; cancel
  // returns cleanly to Codex speech with no error toast.
  let list = await openModels(page, "Speech");
  await list.getByRole("option", { name: /Qwen3-ASR/ }).click();
  await page.evaluate(() =>
    (window as any).aiModels.progress("qwen3_asr", 0.35),
  );
  await expect(speech).toHaveText("Qwen3-ASR 1.7B 35%");
  await expect(cleanup).toHaveText("ChatGPT");
  list = await openModels(page, "Speech");
  await list.getByRole("option", { name: /Fluid Speech Pro/ }).hover();
  await list.getByRole("option", { name: /Qwen3-ASR/ }).hover();
  await list
    .getByRole("button", { name: "Cancel Qwen3-ASR 1.7B download" })
    .click();
  await page.keyboard.press("Escape");
  await expect(speech).toHaveText("ChatGPT");
  await expect(cleanup).toHaveText("ChatGPT");
  await expect(page.locator("[data-slot=toast]")).toHaveCount(0);

  // A failed download reports the error and stays on Codex speech.
  list = await openModels(page, "Speech");
  await list.getByRole("option", { name: /Qwen3-ASR/ }).click();
  await page.evaluate(() => {
    (window as any).aiModels.progress("qwen3_asr", 0.2);
    (window as any).aiModels.finishDownload("qwen3_asr", false);
  });
  await expect(
    page
      .getByLabel("Notifications")
      .getByText("Couldn't download Qwen3-ASR 1.7B"),
  ).toBeVisible();
  await expect(speech).toHaveText("ChatGPT");
  await expect(cleanup).toHaveText("ChatGPT");

  // Re-choosing ChatGPT while a download runs abandons switching even
  // when the background download finishes later.
  list = await openModels(page, "Speech");
  await list.getByRole("option", { name: /Qwen3-ASR/ }).click();
  await page.evaluate(() =>
    (window as any).aiModels.progress("qwen3_asr", 0.5),
  );
  await expect(speech).toHaveText("Qwen3-ASR 1.7B 50%");
  list = await openModels(page, "Speech");
  await list.getByRole("option", { name: "ChatGPT", exact: true }).click();
  await expect(speech).toHaveText("ChatGPT");
  await page.evaluate(() =>
    (window as any).aiModels.finishDownload("qwen3_asr", true),
  );
  await expect(speech).toHaveText("ChatGPT");
  await expect(cleanup).toHaveText("ChatGPT");

  // A switch error keeps Codex speech on and does not call change_cloud_speech:null.
  await page.evaluate(() => ((window as any).aiModels.offline = true));
  list = await openModels(page, "Speech");
  await list.getByRole("option", { name: /Fluid Speech Pro/ }).click();
  await expect(speech).toHaveText("ChatGPT");
  await expect(cleanup).toHaveText("ChatGPT");
  expect(await calls(page)).not.toContain("change_cloud_speech:null");
  await page.evaluate(() => ((window as any).aiModels.offline = false));

  // A completed download switches to the local speech model and restores Cleanup.
  list = await openModels(page, "Speech");
  await list.getByRole("option", { name: /Cohere Transcribe 2 Nano/ }).click();
  await page.evaluate(() =>
    (window as any).aiModels.finishDownload("cohere_transcribe_2_nano", true),
  );
  await expect(speech).toHaveText("Cohere Transcribe 2 Nano");
  await expect(cleanup).toHaveText("S1-mini");
  await expect.poll(() => calls(page)).toContain("change_cloud_speech:null");
});

test("Codex sign-out turns off Codex speech and paired computers avoid all credential actions", async ({
  page,
}) => {
  const status = aiModelsStatus();
  Object.assign(
    status.text.find((one) => one.id === "codex")!,
    {
      ready: true,
      problem: null,
      action: null,
    },
  );
  await mountAiModels(page, status, { cloudSpeech: "codex" });

  const cleanupList = await openModels(page, "Speech");
  await cleanupList.getByRole("button", { name: "Sign out" }).click();
  await expect(page.getByRole("dialog")).toHaveCount(0);
  await expect(
    page.getByRole("combobox", { name: "Speech", exact: true }),
  ).toHaveText("Fluid Speech Pro");
  await expect(
    page.getByRole("combobox", { name: "Cleanup", exact: true }),
  ).toHaveText("S1-mini");
  expect(await calls(page)).toEqual([
    "change_cloud_speech:null",
    "codex_account:sign_out",
  ]);

  // Paired computer: never show Sign out or Sign in for any provider.
  const paired = {
    ...withAntigravity(true),
    linked: true,
    computer: "Anshy's PC",
  };
  for (const id of ["chatgpt", "codex", "claude_code"]) {
    Object.assign(
      paired.text.find((one) => one.id === id)!,
      {
        ready: true,
        problem: null,
        action: null,
        install: null,
      },
    );
  }
  await mountAiModels(page, paired);
  const pairedSpeech = await openModels(page, "Speech");
  await expect(
    pairedSpeech.getByRole("option", { name: "Gemini" }),
  ).toHaveCount(0);
  await expect(
    pairedSpeech.getByRole("option", {
      name: "ChatGPT",
      exact: true,
    }),
  ).toHaveCount(0);
  await page.keyboard.press("Escape");

  const pairedCleanup = await openModels(page, "Cleanup");
  const pairedDetails = pairedCleanup.locator("[data-details-pane]");
  for (const name of ["ChatGPT", "Claude"]) {
    await pairedCleanup.getByRole("option", { name, exact: true }).hover();
    await expect(
      pairedDetails.getByRole("heading", { name, exact: true }),
    ).toBeVisible();
    await expect(pairedDetails.getByText("Signed in")).toHaveCount(0);
    await expect(pairedDetails.locator(".bg-success")).toHaveCount(0);
    await expect(
      pairedDetails.getByRole("button", { name: "Sign out" }),
    ).toHaveCount(0);
    await expect(
      pairedDetails.getByRole("button", { name: "Refresh" }),
    ).toHaveCount(0);
    await expect(
      pairedDetails.getByRole("button", { name: "Update now" }),
    ).toHaveCount(0);
    await expect(pairedDetails.locator(".border-t")).toHaveCount(0);
  }

  await page.evaluate(() => {
    const models = (window as any).aiModels;
    for (const id of ["chatgpt", "codex", "claude_code"]) {
      Object.assign(
        models.status.text.find((one: any) => one.id === id),
        { ready: false, problem: "not_signed_in", action: "sign_in" },
      );
    }
    models.push();
  });
  for (const name of ["ChatGPT", "Claude"]) {
    await pairedCleanup.getByRole("option", { name, exact: true }).hover();
    await expect(
      pairedDetails.getByRole("heading", { name, exact: true }),
    ).toBeVisible();
    await expect(
      pairedDetails.getByText("Sign in on the computer that runs the models"),
    ).toBeVisible();
    await expect(pairedDetails.getByText("Not signed in")).toHaveCount(0);
    await expect(
      pairedDetails.getByRole("button", { name: "Sign in", exact: true }),
    ).toHaveCount(0);
  }
  expect(await calls(page)).toEqual([]);
});

test("local speech allows separate direct ChatGPT and ChatGPT text-only Cleanup providers", async ({
  page,
}) => {
  const status = aiModelsStatus();
  Object.assign(
    status.text.find((one) => one.id === "chatgpt")!,
    {
      ready: true,
      problem: null,
      action: null,
    },
  );
  await mountAiModels(page, status);

  const list = await openModels(page, "Cleanup");
  const details = list.locator("[data-details-pane]");
  const chatgptSpeedNote =
    "Estimated speed · about 2 s on short samples. Varies by model and connection.";
  const codexSpeedNote =
    "Estimated speed · about 4.5 s on short samples. Varies by model and connection.";
  const chatPlanSpeedNote = "Estimated speed. Varies by model and connection.";

  await list.getByRole("option", { name: "ChatGPT", exact: true }).hover();
  await expect(
    details.getByRole("heading", { name: "ChatGPT", exact: true }),
  ).not.toHaveAttribute("title");
  expect(
    await details
      .locator("[data-meters] > * > span:first-child")
      .allTextContents(),
  ).toEqual(["Speed", "Lists", "Writing style"]);
  await expect(
    details.getByRole("img", { name: "2/5" }),
  ).toHaveAccessibleDescription(chatgptSpeedNote);
  await expect(details.getByText("Yes")).toHaveCount(2);
  await expect(details.locator("p")).toHaveCount(0);
  await expect(list.getByRole("button", { name: "Update now" })).toHaveCount(0);
  await expect(list.getByRole("button", { name: "Refresh" })).toHaveCount(0);

  await details.getByText("Codex", { exact: true }).click();
  await expect(
    details.getByRole("heading", { name: "ChatGPT" }),
  ).not.toHaveAttribute("title");
  expect(
    await details
      .locator("[data-meters] > * > span:first-child")
      .allTextContents(),
  ).toEqual(["Speed", "Lists", "Writing style"]);
  await expect(
    details.getByRole("img", { name: "1/5" }),
  ).toHaveAccessibleDescription(codexSpeedNote);
  await expect(details.getByText("Yes")).toHaveCount(2);
  await expect(details.locator("p")).toHaveCount(0);
  await list.getByRole("button", { name: "Sign in", exact: true }).click();
  await expect(details.getByRole("button", { name: "Sign out" })).toBeVisible();
  await expect(details.getByText("Signed in")).toHaveCount(0);

  await list.getByRole("option", { name: "Claude", exact: true }).hover();
  await expect(
    details.getByRole("heading", { name: "Claude" }),
  ).not.toHaveAttribute("title");
  expect(
    await details
      .locator("[data-meters] > * > span:first-child")
      .allTextContents(),
  ).toEqual(["Speed", "Lists", "Writing style"]);
  await expect(
    details.getByRole("img", { name: "2/5" }),
  ).toHaveAccessibleDescription(chatPlanSpeedNote);
  await expect(details.getByText("Yes")).toHaveCount(2);

  await list.getByRole("option", { name: "ChatGPT", exact: true }).click();
  await expect(
    page.getByRole("combobox", { name: "Cleanup", exact: true }),
  ).toHaveText("ChatGPT");
  await expect(
    page.getByRole("combobox", { name: "Speech", exact: true }),
  ).toHaveText("Fluid Speech Pro");
  expect(await calls(page)).toEqual([
    "codex_account:sign_in",
    "change_ai_models_settings",
    'settings:{"cleanup_provider":"codex"}',
  ]);

  // Direct ChatGPT stays separate and selectable for text-only cleanup too.
  const listAgain = await openModels(page, "Cleanup");
  await listAgain.getByText("Regular", { exact: true }).click();
  await expect(
    page.getByRole("combobox", { name: "Cleanup", exact: true }),
  ).toHaveText("ChatGPT");
  expect(await calls(page)).toContain(
    'settings:{"cleanup_provider":"chatgpt"}',
  );
});

test("Cleanup shows the selected model in its own row without a duplicate title", async ({
  page,
}) => {
  const status = aiModelsStatus();
  Object.assign(
    status.text.find((plan) => plan.id === "chatgpt")!,
    {
      ready: true,
      problem: null,
      action: null,
    },
  );
  status.cleanup = {
    provider: "chatgpt",
    kind: "chat",
    model: "gpt-sol",
    ready: true,
    writing_style: true,
  };
  await mountAiModels(page, status);
  const list = await openModels(page, "Cleanup");
  const details = list.locator("[data-details-pane]");
  const heading = details.getByRole("heading", {
    name: "ChatGPT",
    exact: true,
  });
  await expect(heading).not.toHaveAttribute("title");
  await expect(
    page.getByRole("combobox", { name: "Cleanup model" }),
  ).toHaveText("GPT Sol");
  await expect(details.getByText("Model", { exact: true })).toHaveCount(0);
  await expect(details.getByText("GPT Sol")).toHaveCount(0);
  await expect(details.getByText("GPT Luna")).toHaveCount(0);
});

test("installed CLI providers show action-only Refresh and Update now UI without version or status labels, never for direct ChatGPT", async ({
  page,
}) => {
  const status = aiModelsStatus();
  Object.assign(
    status.text.find((one) => one.id === "chatgpt")!,
    {
      ready: true,
      problem: null,
      action: null,
    },
  );
  Object.assign(
    status.text.find((one) => one.id === "codex")!,
    {
      ready: true,
      problem: null,
      action: null,
      version: "0.10.0",
      latest_version: "0.11.0",
      install: {
        command: "codex update",
        installing: false,
        failed: false,
      },
    },
  );
  Object.assign(
    status.text.find((one) => one.id === "claude_code")!,
    {
      ready: false,
      problem: "not_signed_in",
      action: "sign_in",
      version: "1.0.4",
      latest_version: null,
      install: {
        command: "claude update",
        installing: false,
        failed: false,
      },
    },
  );
  status.text.push({
    id: "antigravity",
    name: "Gemini",
    kind: "chat",
    ready: true,
    problem: null,
    action: null,
    link: "https://antigravity.google",
    writing_style: true,
    account: "user@example.com",
    models: [],
    default_model: null,
    version: "0.4.0",
    latest_version: "0.5.0",
    install: {
      command: "agy update",
      installing: false,
      failed: false,
    },
  });
  await mountAiModels(page, status);
  await page.evaluate(() => ((window as any).aiModels.holdInstalls = true));

  // No automatic upgrade runs on mount.
  expect(await calls(page)).toEqual([]);

  const list = await openModels(page, "Cleanup");
  const details = list.locator("[data-details-pane]");

  // Direct ChatGPT has no Refresh or Update now, and no status labels.
  await list.getByRole("option", { name: "ChatGPT", exact: true }).hover();
  await expect(
    details.getByRole("heading", { name: "ChatGPT", exact: true }),
  ).toBeVisible();
  await expect(list.getByRole("button", { name: "Update now" })).toHaveCount(0);
  await expect(list.getByRole("button", { name: "Refresh" })).toHaveCount(0);
  await expect(details.getByRole("button", { name: "Sign out" })).toBeVisible();

  // Installed signed-out Claude Code supports backend upgrade with no latest_version,
  // shows no version strings or "Not signed in", and keeps Refresh compactly in header.
  await list.getByRole("option", { name: "Claude", exact: true }).hover();
  await expect(
    details.getByRole("heading", { name: "Claude", exact: true }),
  ).toBeVisible();
  await expect(details.getByText("Not signed in")).toHaveCount(0);
  await expect(details.getByText(/1\.0\.4/)).toHaveCount(0);
  await expect(details.locator('[title*="1.0.4"]')).toHaveCount(0);
  await expect(
    details.locator("[data-details-header]").getByRole("button", {
      name: "Refresh",
    }),
  ).toBeVisible();
  await expect(details.getByRole("button", { name: "Sign in" })).toBeVisible();
  await expect(
    details.getByRole("button", { name: "Update now" }),
  ).toBeVisible();
  await list.getByRole("button", { name: "Update now" }).click();
  await expect(list.getByRole("button", { name: "Updating…" })).toBeDisabled();
  await page.evaluate(() =>
    (window as any).aiModels.finishInstall("claude_code", {
      succeeded: true,
      version: "1.0.5",
      latest_version: null,
    }),
  );
  await expect(details.getByText(/1\.0\.5/)).toHaveCount(0);
  await expect(details.locator('[title*="1.0.5"]')).toHaveCount(0);
  await expect(list.getByRole("button", { name: "Update now" })).toBeEnabled();

  // Installed signed-in Codex: Update now -> Updating… -> error + Retry + Show command -> up to date.
  await list.getByRole("option", { name: "ChatGPT", exact: true }).hover();
  await details.getByText("Codex", { exact: true }).click();
  await expect(
    details.getByRole("heading", { name: "ChatGPT", exact: true }),
  ).toBeVisible();
  await expect(details.getByText(/0\.10\.0|0\.11\.0/)).toHaveCount(0);
  await expect(details.locator('[title*="0.10.0"]')).toHaveCount(0);
  await list.getByRole("button", { name: "Update now" }).click();
  await expect(list.getByRole("button", { name: "Updating…" })).toBeDisabled();
  await page.evaluate(() =>
    (window as any).aiModels.finishInstall("codex", { succeeded: false }),
  );
  await expect(list.getByRole("alert")).toHaveText("Could not update.");
  await list.getByRole("button", { name: "Show command" }).click();
  await expect(list.getByText("codex update")).toBeVisible();
  await list.getByRole("button", { name: "Retry" }).click();
  await expect(list.getByRole("button", { name: "Updating…" })).toBeDisabled();
  await page.evaluate(() =>
    (window as any).aiModels.finishInstall("codex", {
      succeeded: true,
      version: "0.11.0",
      latest_version: "0.11.0",
    }),
  );
  await expect(details.getByText(/0\.11\.0/)).toHaveCount(0);
  await expect(list.getByRole("button", { name: "Update now" })).toHaveCount(0);

  // Installed signed-in Antigravity: no version strings (even in tooltips), no
  // signed-in/account text or dot, Update now in header, unified 3 rows,
  // Refresh calls check_ai_plans, and Sign out runs without confirmation.
  await list.getByRole("option", { name: "Gemini", exact: true }).hover();
  const antiHeading = details.getByRole("heading", { name: "Gemini" });
  await expect(antiHeading).toBeVisible();
  await expect(antiHeading).not.toHaveAttribute("title");
  expect(
    await details
      .locator("[data-meters] > * > span:first-child")
      .allTextContents(),
  ).toEqual(["Speed", "Lists", "Writing style"]);
  await expect(
    details.getByRole("img", { name: "2/5" }),
  ).toHaveAccessibleDescription(
    "Estimated speed. Varies by model and connection.",
  );
  await expect(details.getByText("Yes")).toHaveCount(2);
  await expect(details.getByText("Model", { exact: true })).toHaveCount(0);
  await expect(details.getByText("Setup", { exact: true })).toHaveCount(0);
  await expect(details.getByText("Internet")).toHaveCount(0);
  await expect(details.getByText("Memory")).toHaveCount(0);
  await expect(details.getByText("Signed in")).toHaveCount(0);
  await expect(details.locator('[title*="Signed in"]')).toHaveCount(0);
  await expect(details.locator('[title*="user@example.com"]')).toHaveCount(0);
  await expect(details.getByText(/0\.4\.0|0\.5\.0/)).toHaveCount(0);
  await expect(details.locator('[title*="0.4.0"]')).toHaveCount(0);
  await expect(details.locator('[title*="0.5.0"]')).toHaveCount(0);
  await expect(
    details.locator("[data-details-header]").getByRole("button", {
      name: "Update now",
    }),
  ).toBeVisible();
  await list.getByRole("button", { name: "Refresh" }).click();
  await list.getByRole("button", { name: "Sign out" }).click();
  await expect(page.getByRole("dialog")).toHaveCount(0);
  await expect(details.getByRole("button", { name: "Sign in" })).toBeVisible();
  expect(await calls(page)).toEqual([
    "install_ai_plan:claude_code",
    "change_ai_models_settings",
    'settings:{"cleanup_provider":"codex"}',
    "install_ai_plan:codex",
    "install_ai_plan:codex",
    "check_ai_plans",
    "sign_out_antigravity",
  ]);
});

test(
  "compact action-only provider header fits untruncated name and icons in 216px pane, omits version/status labels, and keeps keyboard access",
  { tag: "@webkit" },
  async ({ page }) => {
    const status = aiModelsStatus();
    Object.assign(
      status.text.find((one) => one.id === "chatgpt")!,
      {
        ready: true,
        problem: null,
        action: null,
        account: "anshy@example.com",
      },
    );
    Object.assign(
      status.text.find((one) => one.id === "codex")!,
      {
        ready: true,
        problem: null,
        action: null,
        account: "codex@example.com",
        version: "0.177.4",
        latest_version: "0.177.4",
        install: {
          command: "codex update",
          installing: false,
          failed: false,
        },
      },
    );
    Object.assign(
      status.text.find((one) => one.id === "claude_code")!,
      {
        ready: true,
        problem: null,
        action: null,
        version: "1.2.3",
        latest_version: "1.2.3",
        install: {
          command: "claude update",
          installing: false,
          failed: false,
        },
      },
    );
    await page.setViewportSize({ width: 1280, height: 800 });
    await mountAiModels(page, status);

    // 1. Speech dropdown — ChatGPT:
    //    minimal single-row header with untruncated title + Refresh & Sign out icons
    //    inside 216px pane, no version strings, no signed-in/account text or dot.
    const speechList = await openModels(page, "Speech");
    await speechList
      .getByRole("option", { name: "ChatGPT", exact: true })
      .hover();
    const speechDetails = speechList.locator("[data-details-pane]");
    const speechHeader = speechDetails.locator("[data-details-header]");
    const speechMeters = speechDetails.locator("[data-meters]");
    const speechHeading = speechHeader.getByRole("heading", {
      name: "ChatGPT",
    });

    await expect(speechHeading).toBeVisible();
    await expect(speechHeading).not.toHaveAttribute("title");
    await expect(speechDetails.getByText(/0\.177\.4/)).toHaveCount(0);
    await expect(speechDetails.locator('[title*="0.177.4"]')).toHaveCount(0);
    await expect(speechDetails.getByText("Signed in")).toHaveCount(0);
    await expect(speechDetails.locator('[title*="Signed in"]')).toHaveCount(0);
    await expect(
      speechDetails.locator('[title*="codex@example.com"]'),
    ).toHaveCount(0);
    const speechRefresh = speechHeader.getByRole("button", { name: "Refresh" });
    const speechSignOut = speechHeader.getByRole("button", {
      name: "Sign out",
    });
    await expect(speechRefresh).toHaveAttribute("title", "Refresh");
    await expect(speechSignOut).toHaveAttribute("title", "Sign out");
    // No bottom blocks when signed in.
    expect(
      await speechDetails.evaluate((pane) =>
        pane.lastElementChild?.hasAttribute("data-meters"),
      ),
    ).toBe(true);

    const paneBox = (await speechDetails.boundingBox())!;
    const headerBox = (await speechHeader.boundingBox())!;
    const metersBox = (await speechMeters.boundingBox())!;
    const headingBox = (await speechHeading.boundingBox())!;
    const refreshBox = (await speechRefresh.boundingBox())!;
    const signOutBox = (await speechSignOut.boundingBox())!;

    expect(Math.round(paneBox.width)).toBe(216);
    expect(headerBox.y + headerBox.height).toBeLessThanOrEqual(metersBox.y + 1);
    // Title, Refresh, and Sign out sit on the same line, within the pane, untruncated.
    expect(refreshBox.x).toBeGreaterThanOrEqual(
      headingBox.x + headingBox.width - 1,
    );
    expect(signOutBox.x).toBeGreaterThanOrEqual(
      refreshBox.x + refreshBox.width - 1,
    );
    expect(Math.abs(refreshBox.y - headingBox.y)).toBeLessThanOrEqual(6);
    expect(Math.abs(signOutBox.y - headingBox.y)).toBeLessThanOrEqual(6);
    expect(signOutBox.x + signOutBox.width).toBeLessThanOrEqual(
      paneBox.x + paneBox.width + 1,
    );
    expect(
      await speechHeading.evaluate((el) => el.scrollWidth <= el.clientWidth),
    ).toBe(true);

    // Keyboard Tab reaches Refresh -> Sign out -> Languages, and Shift+Tab returns.
    await page.keyboard.press("Tab");
    await expect(speechRefresh).toBeFocused();
    await page.keyboard.press("Tab");
    await expect(speechSignOut).toBeFocused();
    await page.keyboard.press("Tab");
    await expect(
      speechDetails.getByRole("button", { name: /Languages/ }),
    ).toBeFocused();
    await page.keyboard.press("Shift+Tab");
    await expect(speechSignOut).toBeFocused();
    await page.keyboard.press("Shift+Tab");
    await expect(speechRefresh).toBeFocused();
    await page.keyboard.press("Enter");
    await expect.poll(() => calls(page)).toEqual(["check_ai_plans"]);
    await page.keyboard.press("Escape");

    await expect(speechList).toHaveCount(0);
    // 2. Cleanup dropdown — Direct ChatGPT, Claude (with local Sign out), and Codex.
    const cleanupList = await openModels(page, "Cleanup");
    const cleanupDetails = cleanupList.locator("[data-details-pane]");
    const cleanupHeader = cleanupDetails.locator("[data-details-header]");
    const cleanupMeters = cleanupDetails.locator("[data-meters]");

    await cleanupList
      .getByRole("option", { name: "ChatGPT", exact: true })
      .hover();
    await expect(
      cleanupHeader.getByRole("heading", { name: "ChatGPT", exact: true }),
    ).toBeVisible();
    await expect(cleanupDetails.getByText("Signed in")).toHaveCount(0);
    await expect(
      cleanupDetails.locator('[title*="anshy@example.com"]'),
    ).toHaveCount(0);
    await expect(
      cleanupHeader.getByRole("button", { name: "Refresh" }),
    ).toHaveCount(0);
    const chatgptSignOut = cleanupHeader.getByRole("button", {
      name: "Sign out",
    });
    await expect(chatgptSignOut).toHaveAttribute("title", "Sign out");
    const cgHeaderBox = (await cleanupHeader.boundingBox())!;
    const cgMetersBox = (await cleanupMeters.boundingBox())!;
    expect(cgHeaderBox.y + cgHeaderBox.height).toBeLessThanOrEqual(
      cgMetersBox.y + 1,
    );

    // Claude signed-in: has Refresh and Sign out next to name, no version/status labels.
    await cleanupList
      .getByRole("option", { name: "Claude", exact: true })
      .hover();
    await expect(
      cleanupHeader.getByRole("heading", { name: "Claude", exact: true }),
    ).toBeVisible();
    await expect(cleanupDetails.getByText(/1\.2\.3/)).toHaveCount(0);
    await expect(cleanupDetails.locator('[title*="1.2.3"]')).toHaveCount(0);
    await expect(cleanupDetails.getByText("Signed in")).toHaveCount(0);
    await expect(
      cleanupHeader.getByRole("button", { name: "Refresh" }),
    ).toBeVisible();
    await expect(
      cleanupHeader.getByRole("button", { name: "Sign out" }),
    ).toHaveAttribute("title", "Sign out");

    // Codex in Cleanup: untruncated title + Refresh & Sign out on one line in 216px pane.
    await cleanupList
      .getByRole("option", { name: "ChatGPT", exact: true })
      .hover();
    await cleanupDetails.getByText("Codex", { exact: true }).click();
    const cleanupCodexHeading = cleanupHeader.getByRole("heading", {
      name: "ChatGPT",
    });
    await expect(cleanupCodexHeading).toBeVisible();
    const cleanupCodexRefresh = cleanupHeader.getByRole("button", {
      name: "Refresh",
    });
    const cleanupCodexSignOut = cleanupHeader.getByRole("button", {
      name: "Sign out",
    });
    await expect(cleanupDetails.getByText(/0\.177\.4/)).toHaveCount(0);
    const ccPaneBox = (await cleanupDetails.boundingBox())!;
    const ccHeaderBox = (await cleanupHeader.boundingBox())!;
    const ccMetersBox = (await cleanupMeters.boundingBox())!;
    const ccHeadingBox = (await cleanupCodexHeading.boundingBox())!;
    const ccRefreshBox = (await cleanupCodexRefresh.boundingBox())!;
    const ccSignOutBox = (await cleanupCodexSignOut.boundingBox())!;
    expect(Math.round(ccPaneBox.width)).toBe(216);
    expect(ccHeaderBox.y + ccHeaderBox.height).toBeLessThanOrEqual(
      ccMetersBox.y + 1,
    );
    expect(ccRefreshBox.x).toBeGreaterThanOrEqual(
      ccHeadingBox.x + ccHeadingBox.width - 1,
    );
    expect(ccSignOutBox.x).toBeGreaterThanOrEqual(
      ccRefreshBox.x + ccRefreshBox.width - 1,
    );
    expect(Math.abs(ccRefreshBox.y - ccHeadingBox.y)).toBeLessThanOrEqual(6);
    expect(Math.abs(ccSignOutBox.y - ccHeadingBox.y)).toBeLessThanOrEqual(6);
    expect(ccSignOutBox.x + ccSignOutBox.width).toBeLessThanOrEqual(
      ccPaneBox.x + ccPaneBox.width + 1,
    );
    expect(
      await cleanupCodexHeading.evaluate(
        (el) => el.scrollWidth <= el.clientWidth,
      ),
    ).toBe(true);

    await cleanupDetails.getByText("Regular", { exact: true }).click();
    // Direct ChatGPT icon sign-out calls sign_out_chatgpt directly without confirmation.
    await cleanupList
      .getByRole("option", { name: "ChatGPT", exact: true })
      .hover();
    await expect(
      cleanupHeader.getByRole("heading", { name: "ChatGPT", exact: true }),
    ).toBeVisible();
    await cleanupHeader.getByRole("button", { name: "Sign out" }).click();
    await expect(page.getByRole("dialog")).toHaveCount(0);
    await expect(cleanupDetails.getByText("Not signed in")).toHaveCount(0);
    await expect(
      cleanupDetails.getByRole("button", { name: "Sign in", exact: true }),
    ).toBeVisible();
    expect(await calls(page)).toEqual([
      "check_ai_plans",
      "change_ai_models_settings",
      'settings:{"cleanup_provider":"codex"}',
      "change_ai_models_settings",
      'settings:{"cleanup_provider":"chatgpt"}',
      "sign_out_chatgpt",
    ]);
  },
);

test("local Claude Code sign-out asks for confirmation warning about shared credentials, and Cancel does not sign out", async ({
  page,
}) => {
  const status = aiModelsStatus();
  Object.assign(
    status.text.find((one) => one.id === "claude_code")!,
    {
      ready: true,
      problem: null,
      action: null,
      version: "1.2.3",
      latest_version: "1.2.3",
      install: {
        command: "claude update",
        installing: false,
        failed: false,
      },
    },
  );
  status.cleanup = {
    provider: "claude_code",
    kind: "chat",
    model: "claude-haiku-4-5",
    ready: true,
    writing_style: true,
  };
  await mountAiModels(page, status);

  // Clicking Sign out closes the dropdown and shows the accessible confirmation.
  let list = await openModels(page, "Cleanup");
  await list.getByRole("button", { name: "Sign out" }).click();
  await expect(page.getByRole("listbox")).toHaveCount(0);
  const confirm = page.getByRole("dialog", { name: "Sign out of Claude?" });
  await expect(confirm).toBeVisible();
  await expect(confirm).toHaveAccessibleDescription(
    "This also signs you out of Claude Code on this computer.",
  );
  await expect(
    confirm.getByText(
      "This also signs you out of Claude Code on this computer.",
    ),
  ).toBeVisible();

  // Cancel closes without calling sign_out_claude_code.
  await confirm.getByRole("button", { name: "Cancel" }).click();
  await expect(confirm).toHaveCount(0);
  expect(await calls(page)).toEqual([]);
  await expect(
    page.getByRole("combobox", { name: "Cleanup", exact: true }),
  ).toHaveText("Claude");

  // Escape also cancels without signing out.
  list = await openModels(page, "Cleanup");
  await list.getByRole("button", { name: "Sign out" }).click();
  await expect(confirm).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(confirm).toHaveCount(0);
  expect(await calls(page)).toEqual([]);

  // Confirming Sign out invokes sign_out_claude_code and updates status.
  list = await openModels(page, "Cleanup");
  await list.getByRole("button", { name: "Sign out" }).click();
  await expect(confirm).toBeVisible();
  await confirm.getByRole("button", { name: "Sign out" }).click();
  await expect(confirm).toHaveCount(0);
  expect(await calls(page)).toEqual(["sign_out_claude_code"]);
  await expect(
    page.getByRole("combobox", { name: "Cleanup", exact: true }),
  ).toHaveText("S1-mini");

  list = await openModels(page, "Cleanup");
  await list.getByRole("option", { name: "Claude", exact: true }).hover();
  const details = list.locator("[data-details-pane]");
  await expect(
    details.getByRole("heading", { name: "Claude", exact: true }),
  ).toBeVisible();
  await expect(details.getByRole("button", { name: "Sign out" })).toHaveCount(
    0,
  );
  await expect(details.getByRole("button", { name: "Sign in" })).toBeVisible();
  await expect(details.getByText("Not signed in")).toHaveCount(0);
});

test(
  "model details stay to the right and stack when narrow",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountAiModels(page, aiModelsStatus(), { width: "100%" });
    for (const width of [1280, 720, 350]) {
      await page.setViewportSize({ width, height: 800 });
      for (const kind of ["Speech", "Cleanup"] as const) {
        const list = await openModels(page, kind);
        await list
          .getByRole("option", { name: "ChatGPT", exact: true })
          .hover();
        const details = list.locator("[data-details-pane]");
        await expect(
          details.getByRole("heading", { name: "ChatGPT" }),
        ).toBeVisible();
        await expect(list).toHaveAttribute(
          "data-layout",
          width === 350 ? "stack" : "trailing",
        );
        const choices = (await list.locator("[data-choices]").boundingBox())!;
        const box = (await details.boundingBox())!;
        if (width === 350) expect(box.y).toBeGreaterThan(choices.y);
        else
          expect(box.x).toBeGreaterThanOrEqual(choices.x + choices.width - 1);
        expect(box.x + box.width).toBeLessThanOrEqual(width);
        await page.keyboard.press("Escape");
        await expect(list).toHaveCount(0);
      }
    }
  },
);

/** Opens the Speech or Cleanup dropdown; returns its popup, which holds the
    list and the details beside it. */
const openModels = async (page: Page, title: "Speech" | "Cleanup") => {
  await page.getByRole("combobox", { name: title, exact: true }).click();
  return page.getByRole("listbox");
};

test("the Speech dropdown lists every model, with its details and languages beside it", async ({
  page,
}) => {
  await mountAiModels(
    page,
    aiModelsStatus({
      installed: [
        "cohere_transcribe_2_nano",
        "fluid_speech_pro",
        "rumble_2_flash",
      ],
      languages: { qwen3_asr: ["en", "de", "ja"] },
    }),
  );
  await expect(
    page.getByRole("combobox", { name: "Speech", exact: true }),
  ).toHaveText("Fluid Speech Pro");
  const list = await openModels(page, "Speech");
  // Every local model (those marked `more` too) plus ChatGPT under subscription.
  await expect(list.getByRole("option")).toHaveCount(5);
  // The model in use is described first; it cannot be deleted.
  await expect(list.getByRole("img", { name: "4/5" })).toBeVisible();
  await expect(
    list.getByRole("button", { name: "Delete Fluid Speech Pro" }),
  ).toHaveCount(0);
  // The one under the pointer is described, with its languages one step on.
  await list.getByRole("option", { name: /Qwen3-ASR/ }).hover();
  await expect(
    list.getByRole("heading", { name: "Qwen3-ASR 1.7B" }),
  ).toBeVisible();
  await list.getByRole("option", { name: /Cohere Transcribe 2 Nano/ }).hover();
  await expect(
    list.getByRole("button", { name: "Delete Cohere Transcribe 2 Nano" }),
  ).toBeVisible();

  await list.getByRole("option", { name: /Rumble 2 Flash/ }).click();
  await expect(
    page.getByRole("combobox", { name: "Speech", exact: true }),
  ).toHaveText("Rumble 2 Flash");
  // The new speech model is also got ready for the first dictation.
  expect(await calls(page)).toEqual([
    "change_ai_models_settings",
    'settings:{"speech_model":"rumble_2_flash"}',
    "prepare_speech_model:rumble_2_flash",
  ]);
});

test(
  "Delete stays the looked-at model's while the pointer crosses others",
  { tag: "@webkit" },
  async ({ page }) => {
    await page.clock.install({ time: new Date("2026-01-01T11:59:00Z") });
    await mountAiModels(
      page,
      aiModelsStatus({
        installed: [
          "cohere_transcribe_2_nano",
          "fluid_speech_pro",
          "rumble_2_flash",
        ],
      }),
    );
    const list = await openModels(page, "Speech");
    await list
      .getByRole("option", { name: /Cohere Transcribe 2 Nano/ })
      .hover();
    const remove = list.getByRole("button", {
      name: "Delete Cohere Transcribe 2 Nano",
    });
    await expect(remove).toBeVisible();
    // On its way to Delete the pointer crosses another model: it does not
    // rest there, so the details, and Delete, stay as they were.
    const other = await list
      .getByRole("option", { name: /Rumble 2 Flash/ })
      .boundingBox();
    const target = await remove.boundingBox();
    // A busy runner must not turn a passing pointer into a long hover.
    await page.clock.pauseAt(new Date("2026-01-01T12:00:00Z"));
    await page.mouse.move(other!.x + 20, other!.y + other!.height / 2);
    await page.mouse.move(
      target!.x + target!.width / 2,
      target!.y + target!.height / 2,
      { steps: 5 },
    );
    await page.clock.resume();
    await page.mouse.down();
    await page.mouse.up();
    // It shows as deleted at once; its file goes when the toast ends.
    await expect(
      page
        .getByLabel("Notifications")
        .getByText("Deleted “Cohere Transcribe 2 Nano”"),
    ).toBeVisible();
    await expect(remove).toHaveCount(0);
    expect(await calls(page)).toEqual([]);
    await page.clock.fastForward(6000);
    await expect
      .poll(() => calls(page))
      .toContain("remove_ai_model:cohere_transcribe_2_nano:unused");
    expect(await calls(page)).not.toContain(
      "remove_ai_model:rumble_2_flash:unused",
    );
  },
);

test(
  "a new model for the one in use is a page of What's new: Download shows its progress and uses it",
  { tag: "@webkit" },
  async ({ page }) => {
    const status = aiModelsStatus();
    status.new_models = ["cohere_transcribe_2_nano"];
    await mountAiModels(page, status);
    const dialog = page.getByRole("dialog", { name: "What’s new" });
    await expect(dialog.getByRole("heading")).toHaveText("New speech model");
    await expect(dialog).toContainText("Cohere Transcribe 2 Nano");
    // The only page: no counter, and Got it is the main button.
    await expect(dialog.getByText(/ of /)).toHaveCount(0);
    const gotIt = dialog.getByRole("button", { name: "Got it" });
    await expect(gotIt).toBeFocused();

    const update = (change: object) =>
      page.evaluate((change) => {
        const models = (window as any).aiModels;
        Object.assign(
          models.status.models.find(
            (one: any) => one.id === "cohere_transcribe_2_nano",
          ),
          change,
        );
        models.push();
      }, change);
    await page.evaluate(() => ((window as any).aiModels.holdDownloads = true));
    const download = dialog.getByRole("button", { name: "Download" });
    await download.click();
    const progress = dialog.getByRole("progressbar");
    await expect(progress).toHaveText("0%");
    await expect(gotIt).toBeFocused();
    await update({ downloading: 0.42 });
    await expect(progress).toHaveText("42%");

    // It stops: said once, and offered again.
    await update({ downloading: null });
    await expect(
      page.getByText("Couldn't download Cohere Transcribe 2 Nano"),
    ).toBeVisible();
    await download.click();
    await update({ downloading: 0.5 });
    await expect(progress).toHaveText("50%");

    // It goes on once the window is closed, and is used when it is there.
    await gotIt.click();
    await expect(dialog).toHaveCount(0);
    expect(await calls(page)).toContain(
      'settings:{"answered_new_models":["cohere_transcribe_2_nano"]}',
    );
    await update({ downloading: null, installed: true });
    await expect(
      page.getByRole("combobox", { name: "Speech", exact: true }),
    ).toHaveText("Cohere Transcribe 2 Nano");
    await expect(dialog).toHaveCount(0);
  },
);

test("closing What's new keeps the model in use, and the new one is not offered again", async ({
  page,
}) => {
  const status = aiModelsStatus();
  status.new_models = ["cohere_transcribe_2_nano"];
  await mountAiModels(page, status);
  const dialog = page.getByRole("dialog", { name: "What’s new" });
  await dialog.getByRole("button", { name: "Close" }).click();
  await expect(dialog).toHaveCount(0);
  await expect(
    page.getByRole("combobox", { name: "Speech", exact: true }),
  ).toHaveText("Fluid Speech Pro");
  const made = await calls(page);
  expect(made).not.toContain("download_ai_model:cohere_transcribe_2_nano");
  expect(made).toContain(
    'settings:{"answered_new_models":["cohere_transcribe_2_nano"]}',
  );
});

test("an S1-mini user is offered MiniDictate 01 once, keeps S1-mini, and sees both in Cleanup", async ({
  page,
}) => {
  const status = aiModelsStatus();
  const s1Mini = status.models.find((one) => one.id === "s1_mini")!;
  status.models.splice(status.models.indexOf(s1Mini), 0, {
    ...s1Mini,
    id: "minidictate_01",
    name: "MiniDictate 01",
    installed: false,
  });
  tell(status, "minidictate_01", { replaces: ["s1_mini"] });
  tell(status, "s1_mini", { recommended: false });
  for (const id of [
    "cohere_transcribe_2_nano",
    "minidictate_01",
    "s1_mini",
    "emberon_2",
  ])
    tell(status, id, { talkmate: true });
  status.new_models = ["minidictate_01"];
  await mountAiModels(page, status);

  const dialog = page.getByRole("dialog", { name: "What’s new" });
  await expect(dialog.getByRole("heading")).toHaveText("New cleanup model");
  await expect(dialog).toContainText("MiniDictate 01");
  await dialog.getByRole("button", { name: "Got it" }).click();
  await expect(dialog).toHaveCount(0);
  await expect(
    page.getByRole("combobox", { name: "Cleanup", exact: true }),
  ).toHaveText("S1-mini");

  const list = await openModels(page, "Cleanup");
  await expect(list.getByRole("option", { name: /S1-mini/ })).toBeVisible();
  await list.getByRole("option", { name: /MiniDictate 01/ }).hover();
  const details = list.locator("[data-details-pane]");
  await expect(
    details.getByRole("heading", { name: "MiniDictate 01" }),
  ).toBeVisible();
  // A fine-tune of S1-mini, it runs at S1-mini's speed.
  await expect(
    details.getByRole("img", { name: "4/5" }),
  ).toHaveAccessibleDescription(
    "Estimated speed · about 52 ms on short samples. Varies by computer.",
  );
  const made = await calls(page);
  expect(made).not.toContain("download_ai_model:minidictate_01");
  expect(made).toContain('settings:{"answered_new_models":["minidictate_01"]}');
});

test("another computer's new models are not offered here", async ({ page }) => {
  const status = aiModelsStatus();
  status.new_models = ["cohere_transcribe_2_nano"];
  status.linked = true;
  await mountAiModels(page, status);
  await expect(
    page.getByRole("combobox", { name: "Speech", exact: true }),
  ).toBeVisible();
  await expect(page.getByRole("dialog")).toHaveCount(0);
});

/** Gives model `id` of `status` more of its card. */
const tell = (status: AiModelsFixture, id: string, more: object) =>
  Object.assign(
    status.models.find((model) => model.id === id)!,
    more,
  );

test(
  "the lists show TalkMate's models and the one in use, and More models sits in its own final group in Speech",
  { tag: "@webkit" },
  async ({ page }) => {
    const status = aiModelsStatus();
    for (const id of ["cohere_transcribe_2_nano", "s1_mini", "emberon_2"])
      tell(status, id, { talkmate: true });
    await mountAiModels(page, status);
    const list = await openModels(page, "Speech");
    await expect(list.getByRole("option")).toHaveText([
      "Cohere Transcribe 2 Nano",
      "Fluid Speech Pro",
      "ChatGPT",
      "More models",
    ]);
    const choices = list.locator("[data-choices]");
    const groups = choices.getByRole("group");
    await expect(groups).toHaveCount(3);
    await expect(
      choices
        .getByRole("group", { name: "On this computer" })
        .getByRole("option"),
    ).toHaveText(["Cohere Transcribe 2 Nano", "Fluid Speech Pro"]);
    await expect(
      choices
        .getByRole("group", { name: "Your AI accounts" })
        .getByRole("option"),
    ).toHaveText(["ChatGPT"]);
    await expect(groups.nth(2)).not.toHaveAttribute("aria-labelledby");
    await expect(groups.nth(2).getByRole("option")).toHaveText(["More models"]);
    // Standalone final group has an unlabeled separator above it and no extra heading.
    const separator = choices.locator('> [role="none"][aria-hidden="true"]');
    await expect(separator).toHaveCount(1);
    const codexBox = (await groups
      .nth(1)
      .getByRole("option", { name: "ChatGPT" })
      .boundingBox())!;
    const sepBox = (await separator.boundingBox())!;
    const moreBox = (await groups
      .nth(2)
      .getByRole("option", { name: "More models" })
      .boundingBox())!;
    expect(sepBox.y).toBeGreaterThanOrEqual(codexBox.y + codexBox.height - 1);
    expect(moreBox.y).toBeGreaterThanOrEqual(sepBox.y + sepBox.height - 1);
    await expect(groups.nth(2)).toHaveText("More models");

    await list.getByRole("option", { name: "More models" }).hover();
    const details = list.locator("[data-details-pane]");
    await expect(
      details.getByText("Explore all available models."),
    ).toBeVisible();
    await expect(details.getByText(/ServeMate/i)).toHaveCount(0);
    await list.getByRole("option", { name: "More models" }).click();
    expect(await calls(page)).toEqual(["open_ai_models_page"]);
    await expect(
      page.getByRole("combobox", { name: "Speech", exact: true }),
    ).toHaveText("Fluid Speech Pro");
    // Every cleanup model is TalkMate's: there are no more.
    const cleanup = await openModels(page, "Cleanup");
    await expect(
      cleanup.getByRole("option", { name: /S1-mini/ }),
    ).toBeVisible();
    await expect(
      cleanup.getByRole("option", { name: "More models" }),
    ).toHaveCount(0);
    await page.keyboard.press("Escape");

    // When all speech models are shown, no third group or separator appears.
    await mountAiModels(page, aiModelsStatus());
    const allSpeech = await openModels(page, "Speech");
    await expect(
      allSpeech.getByRole("option", { name: "More models" }),
    ).toHaveCount(0);
    await expect(
      allSpeech.locator("[data-choices]").getByRole("group"),
    ).toHaveCount(2);
    await expect(
      allSpeech
        .locator("[data-choices]")
        .locator('> [role="none"][aria-hidden="true"]'),
    ).toHaveCount(0);
  },
);

test("a ServeMate's new and deprecated models say so", async ({ page }) => {
  const status = aiModelsStatus();
  tell(status, "qwen3_asr", { retires: "2027-03-01" });
  tell(status, "rumble_2_flash", { new: true });
  await mountAiModels(page, status);
  const list = await openModels(page, "Speech");
  const option = (name: RegExp) => list.getByRole("option", { name });
  await expect(option(/Qwen3-ASR/)).toContainText("Deprecated");
  await expect(option(/Rumble 2 Flash/)).toContainText("New");
  await expect(option(/Fluid Speech Pro/)).not.toContainText(/New|Deprecated/);
  await option(/Qwen3-ASR/).hover();
  await expect(
    list.getByText("Retires on Mar 1, 2027. Then you move to a newer model."),
  ).toBeVisible();
});

test("a speech model's languages show beside its details, including Codex speech on hover and click", async ({
  page,
}) => {
  await mountAiModels(
    page,
    aiModelsStatus({
      languages: { cohere_transcribe_2_nano: ["en", "de", "ja"] },
    }),
  );
  const list = await openModels(page, "Speech");
  await list.getByRole("option", { name: /Cohere Transcribe 2 Nano/ }).hover();
  const details = list.locator("[data-details-pane]");
  await expect(
    details.getByRole("heading", { name: "Cohere Transcribe 2 Nano" }),
  ).toBeVisible();
  // Local speech keeps Speed, Accuracy, Languages in order, without Memory or estimate notes.
  const localLabels = await details
    .locator("div.flex.flex-col > * > span:first-child")
    .allTextContents();
  expect(localLabels).toEqual(["Speed", "Accuracy", "Languages"]);
  await expect(details.getByText("Memory")).toHaveCount(0);
  await expect(details.getByText("Internet")).toHaveCount(0);
  await expect(details.getByRole("img", { name: "5/5" })).not.toHaveAttribute(
    "aria-describedby",
  );

  await list.getByRole("button", { name: /Languages/ }).click();
  await expect(list.getByText("3 languages")).toBeVisible();
  await expect(list.getByText("German")).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(list).toHaveCount(0);

  // Codex speech shows ONLY Speed, Accuracy, Languages (15+) — no Cleanup row —
  // and opens the Tested languages flyout on hover and on click.
  const hoverList = await openModels(page, "Speech");
  await hoverList.getByRole("option", { name: "ChatGPT", exact: true }).hover();
  const codexDetails = hoverList.locator("[data-details-pane]");
  await expect(
    codexDetails.getByRole("heading", { name: "ChatGPT" }),
  ).toBeVisible();
  const codexLabels = await codexDetails
    .locator("[data-meters] > * > span:first-child")
    .allTextContents();
  expect(codexLabels).toEqual(["Speed", "Accuracy", "Languages"]);
  await expect(codexDetails.getByText("Cleanup")).toHaveCount(0);
  await expect(codexDetails.getByText("Included")).toHaveCount(0);
  await codexDetails.getByRole("button", { name: /Languages/ }).hover();
  const extraPane = hoverList.locator("[data-extra-pane]");
  await expect(extraPane.getByText("Tested languages")).toBeVisible();
  const tested = await extraPane.locator("li").allTextContents();
  expect(tested).toEqual([
    "Arabic",
    "Chinese",
    "Dutch",
    "English",
    "French",
    "German",
    "Greek",
    "Italian",
    "Japanese",
    "Polish",
    "Portuguese",
    "Russian",
    "Spanish",
    "Turkish",
    "Vietnamese",
  ]);
  await page.keyboard.press("Escape");
  await expect(hoverList).toHaveCount(0);

  // Also verify opening the Tested languages flyout via click.
  const clickList = await openModels(page, "Speech");
  await clickList.getByRole("option", { name: "ChatGPT", exact: true }).click();
  await clickList.getByRole("button", { name: /Languages/ }).click();
  await expect(
    clickList.locator("[data-extra-pane]").getByText("Tested languages"),
  ).toBeVisible();
  await expect(
    clickList.locator("[data-extra-pane]").getByText("Japanese"),
  ).toBeVisible();
});

test("Cleanup shows unified Speed, Lists, and Writing style across local models, server-reported speed, unknowns, and locked fallback", async ({
  page,
}) => {
  const status = aiModelsStatus();
  status.models.push(
    {
      ...status.models.find((one) => one.id === "s1_mini")!,
      id: "server_timed_local",
      name: "Server Timed",
      meters: [
        { label: "Speed", value: 3 },
        { label: "Makes lists", value: 3 },
        { label: "Writing style", value: true },
      ],
      writing_style: true,
    },
    {
      ...status.models.find((one) => one.id === "emberon_2")!,
      id: "unknown_local_text",
      name: "Unknown Local",
      meters: [{ label: "Makes lists", value: 2 }],
      writing_style: false,
    },
  );
  status.text.push({
    id: "custom_plan",
    name: "Custom Plan",
    kind: "chat",
    ready: true,
    problem: null,
    action: null,
    link: null,
    writing_style: false,
    account: null,
    models: [],
    default_model: null,
    install: null,
    version: null,
    latest_version: null,
  });
  await mountAiModels(page, status);
  const list = await openModels(page, "Cleanup");
  const details = list.locator("[data-details-pane]");
  const s1SpeedNote =
    "Estimated speed · about 52 ms on short samples. Varies by computer.";
  const emberonSpeedNote =
    "Estimated speed · about 40 ms on short samples. Varies by computer.";

  // S1-mini: Speed 4/5 (estimated), Lists Yes, Writing style Yes.
  await expect(details.getByRole("heading", { name: "S1-mini" })).toBeVisible();
  expect(
    await details
      .locator("[data-meters] > * > span:first-child")
      .allTextContents(),
  ).toEqual(["Speed", "Lists", "Writing style"]);
  await expect(details.getByText("Short messages")).toHaveCount(0);
  await expect(details.getByText("Long dictation")).toHaveCount(0);
  await expect(details.getByText("Memory")).toHaveCount(0);
  await expect(details.getByText("Internet")).toHaveCount(0);
  await expect(
    details.getByRole("img", { name: "4/5" }),
  ).toHaveAccessibleDescription(s1SpeedNote);
  await expect(details.locator(`[title="${s1SpeedNote}"]`)).toHaveCount(1);
  await expect(details.getByText("Yes")).toHaveCount(2);

  // Emberon-2: Speed 5/5 (estimated), Lists No (—), Writing style No (—).
  await list.getByRole("option", { name: /Emberon-2/ }).hover();
  await expect(
    details.getByRole("heading", { name: "Emberon-2" }),
  ).toBeVisible();
  await expect(
    details.getByRole("img", { name: "5/5" }),
  ).toHaveAccessibleDescription(emberonSpeedNote);
  await expect(details.locator(`[title="${emberonSpeedNote}"]`)).toHaveCount(1);
  await expect(details.getByLabel("No", { exact: true })).toHaveCount(2);
  await expect(details.getByText("Yes")).toHaveCount(0);

  // Server-reported Speed on a local model takes precedence with no estimate note.
  await list.getByRole("option", { name: "Server Timed", exact: true }).hover();
  await expect(details.getByRole("img", { name: "3/5" })).not.toHaveAttribute(
    "aria-describedby",
  );
  await expect(details.getByText("Yes")).toHaveCount(2);

  // Unknown local text model shows honest "Varies" for Speed, derives Lists & Writing style.
  await list
    .getByRole("option", { name: "Unknown Local", exact: true })
    .hover();
  await expect(details.getByText("Varies", { exact: true })).toBeVisible();
  await expect(details.getByText("Yes")).toHaveCount(1);
  await expect(details.getByLabel("No", { exact: true })).toHaveCount(1);

  // Unknown chat provider shows "Varies" for Speed, Lists Yes, Writing style from provider.writing_style.
  await list.getByRole("option", { name: "Custom Plan", exact: true }).hover();
  await expect(
    details.getByRole("heading", { name: "Custom Plan", exact: true }),
  ).toBeVisible();
  await expect(details.getByText("Varies", { exact: true })).toBeVisible();
  await expect(details.getByText("Yes")).toHaveCount(1);
  await expect(details.getByLabel("No", { exact: true })).toHaveCount(1);
  await page.keyboard.press("Escape");

  const fallbackStatus = aiModelsStatus();
  fallbackStatus.text = fallbackStatus.text.filter((one) => one.id !== "codex");
  await mountAiModels(page, fallbackStatus, { cloudSpeech: "codex" });
  await expect(
    page.getByRole("combobox", { name: "Cleanup", exact: true }),
  ).toBeDisabled();
});

test("a download shows its progress, can be cancelled, and is used once it is there", async ({
  page,
}) => {
  await mountAiModels(page, aiModelsStatus());
  await page.evaluate(() => ((window as any).aiModels.holdDownloads = true));
  const cleanup = page.getByRole("combobox", { name: "Cleanup", exact: true });
  let list = await openModels(page, "Cleanup");
  await list.getByRole("option", { name: /Emberon-2/ }).click();
  await page.evaluate(() =>
    (window as any).aiModels.progress("emberon_2", 0.42),
  );
  await expect(cleanup).toHaveText("Emberon-2 42%");
  list = await openModels(page, "Cleanup");
  // The pointer is still where Emberon-2 was chosen: it moves onto it again.
  await list.getByRole("option", { name: "Off" }).hover();
  await list.getByRole("option", { name: /Emberon-2/ }).hover();
  await list.getByRole("button", { name: "Cancel Emberon-2 download" }).click();
  await page.keyboard.press("Escape");
  await expect(cleanup).toHaveText("S1-mini");
  // A cancelled download is not put in use, and is no failure.
  await expect(page.locator("[data-slot=toast]")).toHaveCount(0);

  // The writing style shows only for a model that follows it, with the
  // three styles from least to most formal, each named in its own style.
  const style = page.getByRole("combobox", { name: "Writing style" });
  await expect(style).toHaveText("Casual");
  await style.click();
  await expect(page.getByRole("option")).toHaveText([
    "very casual",
    "Casual",
    "Formal.",
  ]);
  await page.getByRole("option", { name: "Formal." }).click();
  await expect(style).toHaveText("Formal.");
  expect(await calls(page)).toContain('settings:{"writing_style":"formal"}');
  list = await openModels(page, "Cleanup");
  await list.getByRole("option", { name: /Emberon-2/ }).click();
  await page.evaluate(() =>
    (window as any).aiModels.finishDownload("emberon_2"),
  );
  await expect(cleanup).toHaveText("Emberon-2");
  await expect(style).toHaveCount(0);

  // A download that stops says so.
  await page.evaluate(() => {
    const models = (window as any).aiModels;
    models.status.models.find((one: any) => one.id === "s1_mini").installed =
      false;
    models.push();
  });
  list = await openModels(page, "Cleanup");
  await list.getByRole("option", { name: /S1-mini/ }).click();
  await page.evaluate(() => {
    (window as any).aiModels.progress("s1_mini", 0.1);
    (window as any).aiModels.finishDownload("s1_mini", false);
  });
  await expect(
    page.getByLabel("Notifications").getByText("Couldn't download S1-mini"),
  ).toBeVisible();
});

test("a saved old lowest style reads as very casual", async ({ page }) => {
  await mountAiModels(page, {
    ...aiModelsStatus(),
    writing_style: "casual",
  });
  await expect(
    page.getByRole("combobox", { name: "Writing style" }),
  ).toHaveText("very casual");
});

test(
  "a plan shows its action directly, and can be chosen once signed in",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountAiModels(page, aiModelsStatus());
    const list = await openModels(page, "Cleanup");
    const details = list.locator("[data-details-pane]");
    await list.getByRole("option", { name: "Claude" }).hover();
    await expect(
      details.getByRole("heading", { name: "Claude", exact: true }),
    ).toBeVisible();
    await expect(details.getByText("Not installed")).toHaveCount(0);
    await expect(
      details.getByRole("button", { name: "Install" }),
    ).toBeVisible();
    // A plan that is not ready cannot be chosen: its details stay.
    await list.getByRole("option", { name: "ChatGPT", exact: true }).click();
    await expect(
      details.getByRole("heading", { name: "ChatGPT", exact: true }),
    ).toBeVisible();
    await expect(details.getByText("Not signed in")).toHaveCount(0);
    await details.getByRole("button", { name: "Sign in" }).click();
    await expect.poll(() => calls(page)).toEqual(["sign_in_chatgpt"]);

    // Signed in in the browser: ChatGPT swaps to Sign out, and waits to be chosen.
    await page.evaluate(() => {
      const models = (window as any).aiModels;
      Object.assign(models.status.text[0], {
        ready: true,
        problem: null,
        action: null,
      });
      models.push();
    });
    await expect(details.getByText("Signed in")).toHaveCount(0);
    await expect(
      details.getByRole("button", { name: "Sign out" }),
    ).toBeVisible();
    expect(await calls(page)).toEqual(["sign_in_chatgpt"]);
    await list.getByRole("option", { name: "ChatGPT", exact: true }).click();
    await expect(
      page.getByRole("combobox", { name: "Cleanup", exact: true }),
    ).toHaveText("ChatGPT");
    expect(await calls(page)).toContain(
      'settings:{"cleanup_provider":"chatgpt"}',
    );
    await expect(
      page.getByRole("combobox", { name: "Writing style" }),
    ).toBeVisible();
  },
);

test(
  "Off turns cleanup off, and any other choice turns it on",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountAiModels(page, aiModelsStatus());
    const cleanup = page.getByRole("combobox", {
      name: "Cleanup",
      exact: true,
    });
    let list = await openModels(page, "Cleanup");
    await list.getByRole("option", { name: "Off" }).hover();
    await expect(
      list.getByText("Your words go in as you said them."),
    ).toBeVisible();
    await list.getByRole("option", { name: "Off" }).click();
    await expect(cleanup).toHaveText("Off");
    await expect(
      page.getByRole("combobox", { name: "Writing style" }),
    ).toHaveCount(0);
    list = await openModels(page, "Cleanup");
    await list.getByRole("option", { name: /S1-mini/ }).click();
    await expect(cleanup).toHaveText("S1-mini");
    expect(await calls(page)).toEqual([
      "change_ai_models_settings",
      'settings:{"cleanup_provider":"","cleanup_model":""}',
      "change_ai_models_settings",
      'settings:{"cleanup_provider":"local","cleanup_model":"s1_mini"}',
    ]);
  },
);

test(
  "cleanup says it skips other languages when the models' languages allow them",
  { tag: "@webkit" },
  async ({ page }) => {
    const caption = "Skips dictations that aren't in English.";
    await mountAiModels(page, {
      ...aiModelsStatus({
        installed: ["qwen3_asr", "s1_mini"],
        speech: "qwen3_asr",
        languages: { qwen3_asr: ["en", "de", "ja"] },
      }),
      dictation_languages: ["en", "hi"],
    });
    // Hindi is not the model's: English alone is left.
    await expect(page.getByText(caption)).toHaveCount(0);
    await page.evaluate(() => {
      const models = (window as any).aiModels;
      models.status.dictation_languages = ["en", "de"];
      models.push();
    });
    await expect(page.getByText(caption)).toBeVisible();
    // Auto-detect is any language.
    await page.evaluate(() => {
      const models = (window as any).aiModels;
      models.status.dictation_languages = ["en"];
      models.status.auto_detect_language = true;
      models.push();
    });
    await expect(page.getByText(caption)).toBeVisible();
  },
);

test("Dictation languages keeps picks for other models and supports auto-detection", async ({
  page,
}) => {
  await mountAiModels(page, {
    ...aiModelsStatus({ languages: { fluid_speech_pro: ["en", "de"] } }),
    dictation_languages: ["en", "hi"],
  });
  await page.getByRole("button", { name: /Dictation languages/ }).click();
  await page.getByRole("checkbox", { name: /German/ }).click();
  await expect
    .poll(() =>
      page.evaluate(() => (window as any).aiModels.status.dictation_languages),
    )
    .toEqual(["en", "hi", "de"]);
  await page.getByRole("switch", { name: "Auto-detect" }).click();
  await expect
    .poll(() =>
      page.evaluate(() => (window as any).aiModels.status.auto_detect_language),
    )
    .toBe(true);
});

test("Advanced settings opens the models' own page", async ({ page }) => {
  await mountAiModels(page, aiModelsStatus());
  await expect(page.getByText("Model sharing")).toHaveCount(0);
  await page.getByRole("button", { name: "Open", exact: true }).click();
  expect(await calls(page)).toEqual(["open_ai_models_page"]);
});

test(
  "Other devices shows one live pairing code, then lists the device it added",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountAiModels(page, aiModelsStatus(), { devices: true });
    // Opening the dialog and switching tabs must not consume countdown time.
    await page.clock.install({ time: new Date("2026-01-01T11:59:00Z") });
    await page.clock.pauseAt(new Date("2026-01-01T12:00:00Z"));
    const sharing = page.getByRole("region", { name: "Model sharing" });
    await expect(sharing.getByText("No devices yet")).toBeVisible();
    await sharing.getByRole("button", { name: "Add device" }).click();
    await page.getByRole("button", { name: /Yes, connect it/ }).click();
    const connect = page.getByRole("dialog", { name: "Connect a device" });
    // A phone scans the code; a computer types the same code.
    await expect(connect.getByText("Scan in the TalkMate app")).toBeVisible();
    await expect(
      connect.locator('svg[role="img"]:has(path[fill="#111111"])'),
    ).toBeVisible();
    await connect.getByRole("tab", { name: "Computer" }).click();
    await expect(connect.getByText("482 913")).toBeVisible();
    await page.clock.runFor(6000);
    await expect(connect.getByText("1:54")).toBeVisible();
    await page.clock.resume();

    // The device trades the code: the window closes and the list shows it.
    await page.evaluate(() => {
      const models = (window as any).aiModels;
      models.status.devices = [
        {
          id: "d1",
          name: "Anshy's iPhone",
          kind: "phone",
          system: "iPhone",
          created: Date.now() / 1000,
          active: Date.now() / 1000 - 7 * 3600,
        },
      ];
      models.push();
    });
    await expect(connect).toHaveCount(0);
    await expect(sharing.getByText("Active 7h ago")).toBeVisible();
    // The code does not outlive its window.
    await expect.poll(() => calls(page)).toContain("cancel_pairing_code");
    await expect(sharing.getByText("No devices yet")).toHaveCount(0);
    await sharing
      .getByRole("button", { name: "Remove Anshy's iPhone" })
      .click();
    await expect(sharing.getByText("No devices yet")).toBeVisible();
    expect(await calls(page)).toContain("disconnect_device:d1");
  },
);

test(
  "a connected computer shows the other computer's models and no devices",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountAiModels(page, {
      ...aiModelsStatus(),
      linked: true,
      computer: "Anshy's PC",
    });
    await expect(page.getByText("Models on Anshy's PC")).toBeVisible();
    await expect(page.getByText("Other devices")).toHaveCount(0);
    await expect(page.getByText("Advanced settings")).toHaveCount(0);
    await expect(
      page.getByRole("combobox", { name: "Speech", exact: true }),
    ).toBeVisible();
    await page.getByRole("button", { name: "Disconnect" }).click();
    expect(await calls(page)).toEqual(["disconnect_from_computer"]);
  },
);

test("a connected computer uses the other computer's API as it is, and can only leave it", async ({
  page,
}) => {
  const status = {
    ...aiModelsStatus({ installed: ["fluid_speech_pro", "s1_mini"] }),
    linked: true,
    computer: "Anshy's PC",
    cloud: {
      speech: "openai_api",
      openai_batch: false,
      gemini_batch: false,
      smart: true,
      delay: "",
    },
  };
  const chat = status.text.find((p) => p.id === "chatgpt")!;
  for (const id of ["openai_api", "gemini_api"])
    status.text.push({ ...chat, id, ready: true, problem: null, action: null });
  await mountAiModels(page, status);
  const speech = page.getByRole("combobox", { name: "Speech", exact: true });
  await expect(speech).toHaveText("ChatGPT");
  // Its model and timing are the owner's to change.
  await expect(
    page.getByRole("combobox", { name: "Speech model", exact: true }),
  ).toHaveCount(0);
  // It needs no local speech model there.
  expect(
    await page.evaluate(async () => {
      const path = "/src/stores/aiModelsStore.ts";
      const { missingModels } = await import(path);
      const { status } = (window as any).aiModels;
      const models = status.models.map((model: any) =>
        model.kind === "speech" ? { ...model, installed: false } : model,
      );
      return [
        missingModels({ ...status, models }),
        missingModels({
          ...status,
          models,
          cloud: { ...status.cloud, speech: "codex" },
        }),
      ];
    }),
  ).toEqual([null, "speech"]);

  // Only the one in use is listed, and picking it again changes nothing.
  let list = await openModels(page, "Speech");
  await expect(list.getByRole("option", { name: "Gemini" })).toHaveCount(0);
  await list.getByRole("option", { name: "ChatGPT", exact: true }).click();
  expect(await calls(page)).toEqual([]);
  await page.keyboard.press("Escape");
  list = await openModels(page, "Speech");
  await list.getByRole("option", { name: /Fluid Speech Pro/ }).click();
  await expect(speech).toHaveText("Fluid Speech Pro");
  expect(await calls(page)).toContain(
    'settings:{"speech_model":"fluid_speech_pro","cloud":{"speech":"local"}}',
  );
});

/** A paired computer that has the APIs, with what its owner has in use. */
function pairedWithApis(speech: string, cleanup?: string) {
  const status = {
    ...aiModelsStatus({ installed: ["fluid_speech_pro", "s1_mini"] }),
    linked: true,
    computer: "Office PC",
    cloud: {
      speech,
      openai_batch: false,
      gemini_batch: false,
      smart: false,
      delay: "",
    },
  };
  const chat = status.text.find((p) => p.id === "chatgpt")!;
  for (const id of ["openai_api", "gemini_api"])
    status.text.push({ ...chat, id, ready: true, problem: null, action: null });
  if (cleanup)
    status.cleanup = { ...status.cleanup!, provider: cleanup, model: null };
  return status;
}

/** The owner of the paired computer chooses what transcribes. */
const ownerPicks = (page: Page, speech: string) =>
  page.evaluate((speech) => {
    const models = (window as any).aiModels;
    models.status.cloud.speech = speech;
    models.push();
  }, speech);

const finishDownload = (page: Page, id: string) =>
  page.evaluate((id) => (window as any).aiModels.finishDownload(id), id);

const settingsCalls = async (page: Page) =>
  (await calls(page)).filter((call) => /^(settings|change_cloud)/.test(call));

test("a picked download never undoes the API the paired computer's owner chose since", async ({
  page,
}) => {
  await mountAiModels(page, pairedWithApis("local"));
  await page.evaluate(() => ((window as any).aiModels.holdDownloads = true));
  const speech = page.getByRole("combobox", { name: "Speech", exact: true });
  const pick = async (name: RegExp) => {
    const list = await openModels(page, "Speech");
    await list.getByRole("option", { name }).click();
    await page.keyboard.press("Escape");
  };

  // Picked over a local model, then over another API.
  await pick(/Rumble 2 Flash/);
  await ownerPicks(page, "openai_api");
  await finishDownload(page, "rumble_2_flash");
  await expect(speech).toHaveText("ChatGPT");
  await pick(/Cohere Transcribe 2 Nano/);
  await ownerPicks(page, "gemini_api");
  await finishDownload(page, "cohere_transcribe_2_nano");
  await expect(speech).toHaveText("Gemini");
  expect(await settingsCalls(page)).toEqual([]);

  // Picked while that API is in use, it takes its place.
  await pick(/Cohere Transcribe 2 Nano/);
  await expect(speech).toHaveText("Cohere Transcribe 2 Nano");
  expect(await settingsCalls(page)).toEqual([
    'settings:{"speech_model":"cohere_transcribe_2_nano","cloud":{"speech":"local"}}',
  ]);
});

test("a download nobody picked in Settings leaves a paired computer on its APIs", async ({
  page,
}) => {
  // What's New asks for them on this computer; the paired one then answers.
  const status = pairedWithApis("openai_api", "openai_api");
  await mountAiModels(page, { ...status, linked: false, cloud: undefined });
  await page.evaluate(
    async ({ cloud }) => {
      const models = (window as any).aiModels;
      models.holdDownloads = true;
      const path = "/src/stores/aiModelsStore.ts";
      const { downloadAndUse } = await import(path);
      await downloadAndUse("rumble_2_flash");
      await downloadAndUse("emberon_2");
      Object.assign(models.status, { linked: true, cloud });
      models.push();
      models.finishDownload("rumble_2_flash");
      models.finishDownload("emberon_2");
    },
    { cloud: status.cloud },
  );
  await expect(
    page.getByRole("combobox", { name: "Speech", exact: true }),
  ).toHaveText("ChatGPT");
  expect(await settingsCalls(page)).toEqual([]);

  // Only speech uses the owner's API. Separate cleanup stays on this computer.
  await expect(
    page.getByRole("combobox", { name: "Cleanup", exact: true }),
  ).toHaveText("On this computer");
  await expect(
    page.getByText(
      "Paired API cleanup is unavailable. TalkMate uses a local model if installed.",
    ),
  ).toBeVisible();
  // Picking one does change it.
  const list = await openModels(page, "Cleanup");
  await list.getByRole("option", { name: /Emberon-2/ }).click();
  await expect
    .poll(() => settingsCalls(page))
    .toEqual([
      'settings:{"cleanup_provider":"local","cleanup_model":"emberon_2"}',
    ]);
});

test("leaving this computer's Codex speech leaves the paired computer's API alone", async ({
  page,
}) => {
  await mountAiModels(page, pairedWithApis("openai_api"), {
    cloudSpeech: "codex",
  });
  const list = await openModels(page, "Speech");
  await list.getByRole("option", { name: /Fluid Speech Pro/ }).click();
  await expect
    .poll(() => settingsCalls(page))
    .toEqual([
      'settings:{"speech_model":"fluid_speech_pro"}',
      "change_cloud_speech:null",
    ]);
  await expect(
    page.getByRole("combobox", { name: "Speech", exact: true }),
  ).toHaveText("ChatGPT");
  expect(
    await page.evaluate(() => (window as any).aiModels.status.cloud.speech),
  ).toBe("openai_api");
});

test("a rejected speech provider leaves the current route in use", async ({
  page,
}) => {
  const status = { ...pairedWithApis("openai_api"), linked: false };
  status.text.find((p) => p.id === "gemini_api")!.ready = false;
  await mountAiModels(page, status);
  const result = await page.evaluate(async () => {
    const path = "/src/stores/aiModelsStore.ts";
    const { setCloudSpeech } = await import(path);
    const error = await setCloudSpeech("gemini_api");
    return [error?.problem, (window as any).aiModels.status.cloud.speech];
  });
  expect(result).toEqual(["not_available", "openai_api"]);
});

function cloudFixture() {
  const status = withAntigravity(true);
  status.text.find((p) => p.id === "antigravity")!.dictation_model =
    "gemini-4-neon";
  const codex = status.text.find((p) => p.id === "codex")!;
  Object.assign(codex, {
    ready: true,
    effort: "low",
    models: [
      {
        id: "gpt-6.3-astra",
        name: "GPT-6.3 Astra",
        efforts: ["low", "high", "ultra"],
      },
      { id: "gpt-6-luna", name: "GPT-6 Luna", efforts: ["low", "high"] },
    ],
  });
  for (const id of ["openai_api", "gemini_api", "claude_api"]) {
    status.text.push({
      ...codex,
      id,
      dictation_model: null,
      install: null,
      version: null,
      ready: id !== "claude_api",
      default_model: "haiku",
      ...{
        effort: "low",
        fast_allowed: true,
        models: [
          { id: "haiku", name: "Haiku 5.5" },
          { id: "opus", name: "Opus 5.5", fast: true },
        ],
      },
    });
  }
  return {
    ...status,
    cloud: {
      speech: "openai_api",
      delay: "low",
      smart: false,
      openai_batch: false,
      openai_realtime: false,
      gemini_batch: false,
    },
  };
}
test("GPT live, recorded speech and Gemini modes keep the standalone cleanup choice", async ({
  page,
}) => {
  await mountAiModels(page, cloudFixture());
  const picker = (name: string) =>
    page.getByRole("combobox", { name, exact: true });
  const cleanup = picker("Cleanup");
  await expect(cleanup).toHaveText("S1-mini");
  await expect(picker("Speech model")).toHaveText("GPT-Live-Transcribe");
  const delayHelp = "Lower shows words sooner. Higher can improve accuracy.";
  await expect(page.getByText(delayHelp)).toBeVisible();
  await expect(picker("Live text delay")).toHaveAccessibleDescription(
    delayHelp,
  );
  await picker("Live text delay").click();
  await page.getByRole("option", { name: "Extra high" }).click();
  await expect(picker("Live text delay")).toHaveText("Extra high");
  await picker("Speech model").click();
  await page
    .getByRole("option", { name: "GPT-Transcribe", exact: true })
    .click();
  await expect(picker("Live text delay")).toHaveCount(0);
  const list = await openModels(page, "Speech");
  await list.getByRole("option", { name: "Gemini", exact: true }).hover();
  await expect(list.getByRole("heading", { name: "Gemini" })).toBeVisible();
  await list.getByText("API", { exact: true }).click();
  await expect(list.getByText("Stored key")).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(picker("Speech model")).toHaveText("Gemini Transcribe Live 1");
  await page.getByText("Smart", { exact: true }).click();
  await expect(cleanup).toHaveText("Gemini");
  await expect(cleanup).toBeDisabled();
  const smartHelp =
    "Verbatim keeps your wording and lets you choose Cleanup. Smart cleans up the text for you.";
  await expect(page.getByText(smartHelp)).toBeVisible();
  await expect(
    page.getByLabel("Transcription", { exact: true }),
  ).toHaveAccessibleDescription(smartHelp);
  await page.getByText("Verbatim", { exact: true }).click();
  await expect(cleanup).toHaveText("S1-mini");
  await expect(cleanup).toBeEnabled();
});

test("GPT-Realtime-2.1 locks Cleanup to ChatGPT at Low effort, hides Live text delay, and keeps Writing style", async ({
  page,
}) => {
  const status = cloudFixture();
  status.cleanup = null;
  await mountAiModels(page, status);
  const picker = (name: string) =>
    page.getByRole("combobox", { name, exact: true });
  const cleanup = picker("Cleanup");
  await expect(cleanup).toHaveText("Off");
  await expect(picker("Speech model")).toHaveText("GPT-Live-Transcribe");
  await expect(picker("Live text delay")).toBeVisible();
  await expect(picker("Writing style")).toHaveCount(0);

  await picker("Speech model").click();
  await page
    .getByRole("option", { name: "GPT-Realtime-2.1", exact: true })
    .click();
  await expect(picker("Speech model")).toHaveText("GPT-Realtime-2.1");
  await expect(picker("Live text delay")).toHaveCount(0);
  await expect(cleanup).toBeDisabled();
  await expect(cleanup).toHaveText("ChatGPT");
  await expect(picker("Model")).toHaveText("GPT-Realtime-2.1");
  await expect(picker("Model")).toBeDisabled();
  await expect(picker("Effort")).toHaveText("Low");
  await expect(picker("Effort")).toBeDisabled();
  await expect(picker("Writing style")).toBeVisible();
  const explanation =
    "GPT-Realtime-2.1 transcribes and cleans up together using your active window and vocabulary while Context awareness is on.";
  await expect(page.getByText(explanation)).toBeVisible();
  await expect(cleanup).toHaveAccessibleDescription(explanation);

  await picker("Speech model").click();
  await page
    .getByRole("option", { name: "GPT-Live-Transcribe", exact: true })
    .click();
  await expect(cleanup).toBeEnabled();
  await expect(cleanup).toHaveText("Off");
  await expect(picker("Live text delay")).toBeVisible();
  await expect(picker("Writing style")).toHaveCount(0);
});
for (const [provider, model, effort, label] of [
  ["claude_api", "claude-haiku-5-5", "off", "Off"],
  ["claude_api", "claude-sonnet-5-5", "minimal", "Minimal"],
] as const) {
  test(`Cleanup shows a chosen ${label} and lets the user return to Low for ${model}`, async ({
    page,
  }) => {
    const status = cloudFixture();
    Object.assign(
      status.text.find((p) => p.id === provider)!,
      {
        ready: true,
        default_model: model,
        effort,
        models: [{ id: model, name: model, efforts: [effort, "low", "high"] }],
      },
    );
    status.cleanup = {
      provider,
      kind: "chat",
      model,
      ready: true,
      writing_style: true,
    };
    await mountAiModels(page, status);
    const picker = page.getByRole("combobox", { name: "Effort" });
    await expect(picker).toHaveText(label);
    await picker.click();
    await page.getByRole("option", { name: "Low", exact: true }).click();
    await expect(picker).toHaveText("Low");
  });
}

test("one ChatGPT row selects Codex cleanup models and supported effort independently", async ({
  page,
}) => {
  const status = cloudFixture();
  status.cleanup = {
    provider: "codex",
    kind: "chat",
    model: "gpt-6.3-astra",
    ready: true,
    writing_style: true,
  };
  await mountAiModels(page, status);
  const list = await openModels(page, "Cleanup");
  await expect(list.getByRole("option", { name: "ChatGPT" })).toHaveCount(1);
  for (const label of ["Regular", "Codex", "API"])
    await expect(list.getByText(label, { exact: true })).toBeVisible();
  await page.keyboard.press("Escape");
  const model = page.getByRole("combobox", { name: "Cleanup model" });
  await expect(model).toBeEnabled();
  await model.click();
  await page.getByRole("option", { name: "GPT-6 Luna" }).click();
  await expect(model).toHaveText("GPT-6 Luna");
  const effort = page.getByRole("combobox", { name: "Effort" });
  await effort.click();
  await expect(page.getByRole("option", { name: "Ultra" })).toHaveCount(0);
  await page.getByRole("option", { name: "High", exact: true }).click();
  await expect(effort).toHaveText("High");
  const speech = await openModels(page, "Speech");
  await speech.getByText("Codex", { exact: true }).click();
  await page.keyboard.press("Escape");
  await expect(effort).toHaveText("Low");
  await expect(effort).toBeDisabled();
  await openModels(page, "Speech");
  await speech.getByText("API", { exact: true }).click();
  await page.keyboard.press("Escape");
  await expect(model).toHaveText("GPT-6 Luna");
  await expect(effort).toHaveText("High");
});
for (const [allowed, refused, explanation] of [
  [true, false, "Fast uses Claude usage credits."],
  [false, true, "Claude did not allow Fast on this account."],
  [false, false, "Fast needs Claude usage credits."],
] as const) {
  test(`Claude Code shows the Speed explanation: ${explanation}`, async ({
    page,
  }) => {
    const status = aiModelsStatus();
    Object.assign(
      status.text.find((p) => p.id === "claude_code")!,
      {
        ready: true,
        problem: null,
        action: null,
        models: [{ id: "opus", name: "Opus 5.5", fast: true }],
        default_model: "opus",
        fast_allowed: allowed,
        fast_refused: refused,
      },
    );
    status.cleanup = {
      provider: "claude_code",
      kind: "chat",
      model: "opus",
      ready: true,
      writing_style: true,
    };
    await mountAiModels(page, status);
    const list = await openModels(page, "Cleanup");
    const speed = list.getByRole("group", { name: "Speed", exact: true });
    await expect(list.getByText(explanation, { exact: true })).toBeVisible();
    await expect(speed).toHaveAccessibleDescription(explanation);
    await expect(speed.getByText("Fast", { exact: true })).toBeEnabled({
      enabled: allowed,
    });
    await expect(speed.getByText("Normal", { exact: true })).toBeEnabled();
  });
}

test("Codex offers Fast on the ChatGPT plan and keeps the choice", async ({
  page,
}) => {
  const status = cloudFixture();
  Object.assign(
    status.text.find((p) => p.id === "codex")!,
    {
      ready: true,
      problem: null,
      action: null,
      models: [{ id: "gpt-6.3-astra", name: "GPT-6.3 Astra", fast: true }],
      default_model: "gpt-6.3-astra",
      fast: true,
      fast_allowed: true,
    },
  );
  status.cleanup = {
    provider: "codex",
    kind: "chat",
    model: "gpt-6.3-astra",
    ready: true,
    writing_style: true,
  };
  await mountAiModels(page, status);
  const list = await openModels(page, "Cleanup");
  const speed = list.getByRole("group", { name: "Speed", exact: true });
  await expect(speed).toHaveAccessibleDescription("");
  const fast = speed.getByText("Fast", { exact: true });
  const normal = speed.getByText("Normal", { exact: true });
  await expect(fast).toHaveAttribute("aria-pressed", "true");
  await normal.click();
  await expect(normal).toHaveAttribute("aria-pressed", "true");
  await expect(fast).toHaveAttribute("aria-pressed", "false");
});

test("API keys stay masked and only eligible Claude models offer Fast", async ({
  page,
}) => {
  await mountAiModels(page, cloudFixture());
  const list = await openModels(page, "Cleanup");
  await list.getByRole("option", { name: "Claude" }).hover();
  await list.getByText("API", { exact: true }).click();
  await list.getByText("Enter API key").click();
  const dialog = page.getByRole("dialog");
  await dialog.locator("input[type=password]").fill("example-test-key");
  await dialog.getByRole("button", { name: "Save" }).click();
  await expect(dialog).toHaveCount(0);
  await expect(
    page.getByRole("combobox", { name: "Cleanup model" }),
  ).toHaveText("Haiku 5.5");
  await openModels(page, "Cleanup");
  await expect(list.getByText("Stored key")).toBeVisible();
  await expect(list.getByText("Fast", { exact: true })).toHaveCount(0);
  await page.keyboard.press("Escape");
  await page.getByRole("combobox", { name: "Cleanup model" }).click();
  await page.getByRole("option", { name: "Opus 5.5" }).click();
  await openModels(page, "Cleanup");
  // Speed is labelled and explained in view, above its choices.
  const cost = "Fast uses more API credits.";
  const speed = list.getByRole("group", { name: "Speed", exact: true });
  const labelId = await speed.getAttribute("aria-labelledby");
  const label = list.locator(`[id="${labelId}"]`);
  await expect(label).toBeVisible();
  await expect(list.getByText(cost, { exact: true })).toBeVisible();
  await expect(speed).toHaveAccessibleDescription(cost);
  await expect(
    list.getByRole("button", { name: "More information" }),
  ).toHaveCount(0);
  await expect(speed.getByText("Fast", { exact: true })).toHaveCSS(
    "font-size",
    "12px",
  );
  await list.getByText("Fast", { exact: true }).click();
  await expect(list.getByText("Fast", { exact: true })).toHaveAttribute(
    "aria-pressed",
    "true",
  );
  await list.getByText("Replace").click();
  await expect(dialog.locator("input")).toHaveValue("");
  await dialog.getByRole("button", { name: "Remove" }).click();
  await dialog.getByRole("button", { name: "Remove" }).click();
  await expect(dialog).toHaveCount(0);
  await expect(
    page.getByRole("combobox", { name: "Cleanup", exact: true }),
  ).toHaveText("Off");
  await openModels(page, "Cleanup");
  await expect(list.getByRole("option", { name: "Off" })).toBeFocused();
  await page.keyboard.press("ArrowUp");
  await page.keyboard.press("ArrowUp");
  await expect(list.getByRole("option", { name: "Claude" })).toBeFocused();
  await list.getByText("API", { exact: true }).click();
  await expect(list.getByText("Enter API key")).toBeVisible();
});

test("a new API key is saved and chosen only after its provider accepts it", async ({
  page,
}) => {
  await mountAiModels(page, cloudFixture());
  const list = await openModels(page, "Cleanup");
  await list.getByRole("option", { name: "Claude" }).hover();
  await list.getByText("API", { exact: true }).click();
  await list.getByText("Enter API key").click();
  const dialog = page.getByRole("dialog");
  const input = dialog.locator("input[type=password]");
  const save = dialog.getByRole("button", { name: "Save" });

  // Rejected: the dialog stays, says why, and nothing is chosen.
  await page.evaluate(
    () => ((window as any).aiModels.keyCheck = "key_rejected"),
  );
  await input.fill("synthetic-wrong-key");
  await save.click();
  await expect(dialog.getByRole("alert")).toHaveText(
    "Claude did not accept this key. Check it and try again.",
  );
  await expect(input).toHaveAttribute("aria-invalid", "true");
  // Typing again clears the old answer.
  await input.fill("synthetic-other-key");
  await expect(dialog.getByRole("alert")).toHaveCount(0);

  for (const [problem, text] of [
    ["key_restricted", "Claude denied access to its model list."],
    ["key_unreachable", "Could not reach Claude to check the key."],
    ["key_unchecked", "Claude could not check the key right now."],
  ]) {
    await page.evaluate(
      (problem) => ((window as any).aiModels.keyCheck = problem),
      problem,
    );
    await save.click();
    await expect(dialog.getByRole("alert")).toContainText(text);
  }
  expect(await calls(page)).not.toContain("change_cloud_speech:claude_api");
  expect(
    (await calls(page)).filter((call) => call.startsWith("change_ai_models")),
  ).toEqual([]);

  // Accepted: the check shows while it runs, a second submit is ignored,
  // and the key is chosen once it is saved.
  await page.evaluate(() => {
    const models = (window as any).aiModels;
    models.keyCheck = null;
    models.holdKeyCheck = true;
  });
  await input.fill("synthetic-good-key");
  await input.press("Enter");
  await input.press("Enter");
  await expect(dialog.getByRole("status")).toHaveText(
    "Checking the key with Claude…",
  );
  await expect(
    dialog.getByRole("button", { name: "Checking…" }),
  ).toBeDisabled();
  await expect(dialog.getByRole("button", { name: "Cancel" })).toBeDisabled();
  expect(
    (await calls(page)).filter((call) => call === "save_api_key"),
  ).toHaveLength(5);
  await page.evaluate(() => (window as any).aiModels.finishKeyCheck());
  await expect(dialog).toHaveCount(0);
  await expect(
    page.getByRole("combobox", { name: "Cleanup model" }),
  ).toHaveText("Haiku 5.5");
});

test("a stored key is kept when its replacement is refused, and removing it needs no check", async ({
  page,
}) => {
  await mountAiModels(page, cloudFixture());
  let list = await openModels(page, "Cleanup");
  await list.getByRole("option", { name: "Claude" }).hover();
  await list.getByText("API", { exact: true }).click();
  await list.getByText("Enter API key").click();
  const dialog = page.getByRole("dialog");
  const input = dialog.locator("input[type=password]");
  await input.fill("synthetic-good-key");
  await dialog.getByRole("button", { name: "Save" }).click();
  await expect(dialog).toHaveCount(0);

  list = await openModels(page, "Cleanup");
  await list.getByText("Replace").click();
  await page.evaluate(
    () => ((window as any).aiModels.keyCheck = "key_rejected"),
  );
  await input.fill("synthetic-wrong-key");
  await dialog.getByRole("button", { name: "Save" }).click();
  await expect(dialog.getByRole("alert")).toHaveText(
    "Claude did not accept this key. Check it and try again. Your stored key is unchanged.",
  );
  await dialog.getByRole("button", { name: "Cancel" }).click();
  await expect(
    page.getByRole("combobox", { name: "Cleanup model" }),
  ).toHaveText("Haiku 5.5");

  // Removing works even when no provider can be reached.
  await page.evaluate(
    () => ((window as any).aiModels.keyCheck = "key_unreachable"),
  );
  list = await openModels(page, "Cleanup");
  await expect(list.getByText("Stored key")).toBeVisible();
  await list.getByText("Replace").click();
  await dialog.getByRole("button", { name: "Remove" }).click();
  await dialog.getByRole("button", { name: "Remove" }).click();
  await expect(dialog).toHaveCount(0);
  await expect(
    page.getByRole("combobox", { name: "Cleanup", exact: true }),
  ).toHaveText("Off");
});

test("a speech API key can be corrected and retried after a failed check", async ({
  page,
}) => {
  const status = cloudFixture();
  status.cloud.speech = "local";
  status.text.find((p) => p.id === "openai_api")!.ready = false;
  await mountAiModels(page, status);
  const list = await openModels(page, "Speech");
  await list.getByRole("option", { name: "ChatGPT", exact: true }).hover();
  await list.getByText("API", { exact: true }).click();
  await list.getByText("Enter API key").click();
  const dialog = page.getByRole("dialog");
  const input = dialog.locator("input[type=password]");
  await input.fill("short");
  await input.press("Enter");
  await expect(dialog.getByRole("alert")).toContainText("not a valid API key");
  await page.evaluate(
    () => ((window as any).aiModels.keyCheck = "invoke_error"),
  );
  await input.fill("synthetic-key");
  await input.press("Enter");
  await expect(dialog.getByRole("alert")).toHaveText("Something went wrong");
  await page.evaluate(() => {
    const models = (window as any).aiModels;
    models.keyCheck = null;
    models.holdKeyCheck = true;
  });
  await input.press("Enter");
  await expect(dialog.getByRole("status")).toHaveText(
    "Checking the key with OpenAI…",
  );
  expect(await calls(page)).not.toContain("change_cloud_speech:openai_api");
  await page.evaluate(() => (window as any).aiModels.finishKeyCheck());
  await expect(dialog).toHaveCount(0);
  await expect(
    page.getByRole("combobox", { name: "Speech model", exact: true }),
  ).toHaveText("GPT-Live-Transcribe");
});

test("a stored key needs an explicit API choice when Codex is signed out", async ({
  page,
}) => {
  const status = cloudFixture();
  status.cloud.speech = "local";
  status.text.find((p) => p.id === "codex")!.ready = false;
  await mountAiModels(page, status);
  const list = await openModels(page, "Speech");
  await list.getByRole("option", { name: "ChatGPT", exact: true }).click();
  await expect(list.getByText("Codex", { exact: true })).toHaveAttribute(
    "aria-pressed",
    "true",
  );
  expect(await calls(page)).not.toContain("change_cloud_speech:openai_api");
  await list.getByText("API", { exact: true }).click();
  await expect(list.getByText("Stored key")).toBeVisible();
  await expect(
    page.getByRole("combobox", { name: "Speech model", exact: true }),
  ).toHaveText("GPT-Live-Transcribe");
  expect(await calls(page)).toContain("change_cloud_speech:openai_api");
});

test("a configured cloud route only requires downloads for models it uses", async ({
  page,
}) => {
  const status = cloudFixture();
  status.models.forEach((m) => {
    m.installed = false;
  });
  await mountAiModels(page, status);
  const results = await page.evaluate(async () => {
    const path = "/src/stores/aiModelsStore.ts";
    const { missingModels, useAiModelsStore } = await import(path);
    const status = useAiModelsStore.getState().status;
    const missing = (speech: string, smart = false) =>
      missingModels({ ...status, cloud: { ...status.cloud, speech, smart } });
    return [
      missing("local"),
      missing("codex"),
      missing("openai_api"),
      missing("gemini_api"),
      missing("gemini_api", true),
    ];
  });
  expect(results).toEqual(["speech", null, "cleanup", "cleanup", null]);
});

test("desktop selects models imported through ServeMate", async ({ page }) => {
  const status = aiModelsStatus();
  const id = "custom-example";
  status.models.push({
    ...status.models.find((model) => model.id === "s1_mini")!,
    id,
    name: "My cleanup",
    recommended: false,
    writing_style: false,
    meters: [],
  });
  tell(status, id, { talkmate: true });
  await mountAiModels(page, status);
  const list = await openModels(page, "Cleanup");
  await list.getByRole("option", { name: "My cleanup" }).click();
  await expect(
    page.getByRole("combobox", { name: "Cleanup", exact: true }),
  ).toHaveText("My cleanup");
  expect(await calls(page)).toContain(
    'settings:{"cleanup_provider":"local","cleanup_model":"custom-example"}',
  );
});
