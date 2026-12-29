import { test, expect, type BrowserContext, type Page } from "@playwright/test";
import { aiModelsStatus } from "./aiModels";

const SPEECH = "fluid_speech_pro";

type Request = {
  id: number;
  setup_step: number | null;
  section: string | null;
  reveal: boolean;
  all_set?: boolean;
};

async function desktop(
  context: BrowserContext,
  main: Page,
  os: string,
  completed: boolean,
  speechInstalled: boolean,
  startHidden = false,
  holdPreparation = false,
  cleanupOff = false,
  {
    holdModels = false,
    failOnce = [],
    permissions = "granted",
    bindings = {},
  }: {
    /** The bridge answers `get_ai_models` only once released. */
    holdModels?: boolean;
    failOnce?: string[];
    /** What the startup permission checks find, or that they fail.
        Windows alone can answer "unknown". */
    permissions?: "granted" | "denied" | "unknown" | "error";
    /** The shortcuts `get_app_settings` reports. */
    bindings?: Record<string, unknown>;
  } = {},
) {
  // Dictation readiness, which the home screen and the setup modal follow.
  const preparation = {
    ready: speechInstalled && !holdPreparation,
  };
  const completion = { reject: false, rejectWindow: false };
  let releaseModels = () => {};
  const models = {
    answered: false,
    gate: holdModels
      ? new Promise<void>((resolve) => {
          releaseModels = resolve;
        })
      : undefined,
  };
  const download = {
    fail: false,
    gate: undefined as Promise<void> | undefined,
  };
  // The app's models, as the bridge reports them. The cleanup model is
  // there, unless cleanup is off.
  const cleanupModels = cleanupOff ? [] : ["s1_mini"];
  const status = aiModelsStatus({
    installed: speechInstalled ? [SPEECH, ...cleanupModels] : cleanupModels,
    speech: speechInstalled ? SPEECH : null,
    cleanup: cleanupOff ? null : "s1_mini",
  });
  const speech = status.models.find((model) => model.id === SPEECH)!;
  // Getting the speech model ready fails while `fail`.
  const prepare = { fail: false, rejectActivation: false };
  const setup = await context.newPage();
  let request: Request = {
    id: 0,
    setup_step: null,
    section: null,
    reveal: false,
  };
  const visible = { main: false, setup: false };
  const calls: { label: "main" | "setup"; command: string; args: any }[] = [];
  const errors: string[] = [];
  for (const page of [main, setup])
    page.on("pageerror", (error) => errors.push(error.message));
  const select = async (
    step: number | null,
    section: string | null = null,
    reveal = true,
    allSet = false,
  ) => {
    visible.main = false;
    visible.setup = false;
    request = {
      id: request.id + 1,
      setup_step: step,
      section,
      reveal,
      all_set: allSet,
    };
    await Promise.all(
      [main, setup].map((page) =>
        page.evaluate((request) => {
          (window as any).dispatchPresentation?.(request);
        }, request),
      ),
    );
  };
  /** Tells both windows the models' status, as the bridge does. */
  const push = () =>
    Promise.all(
      [main, setup].map((page) =>
        page.evaluate(
          (status) => (window as any).emitTauri?.("ai-models-status", status),
          status,
        ),
      ),
    );
  await context.exposeBinding(
    "nativeInvoke",
    async ({ page }, command: string, args: any) => {
      const label = page === setup ? "setup" : "main";
      calls.push({ label, command, args });
      if (failOnce.includes(command)) {
        failOnce.splice(failOnce.indexOf(command), 1);
        return { nativeFailure: command };
      }
      if (command === "get_window_presentation") return request;
      if (command === "complete_window_startup") {
        if (request.id === 0)
          await select(
            args.setupStep,
            null,
            args.recovery || (!startHidden && (os !== "macos" || !completed)),
          );
        return null;
      }
      if (command === "open_setup_assistant") {
        await select(0);
        return null;
      }
      if (command === "show_main_window_command") {
        await select(null);
        return null;
      }
      if (command === "window_content_ready") {
        const target = request.setup_step === null ? "main" : "setup";
        if (args.id === request.id && label === target)
          visible[label] = request.reveal;
        return null;
      }
      if (command === "finish_setup_window") {
        if (completion.rejectWindow) throw "Window transition failed";
        if (request.id === args.id && request.setup_step !== null)
          await select(null, "home", true, args.allSet);
        return null;
      }
      if (command === "plugin:window|hide") visible[label] = false;
      if (command === "plugin:window|set_size")
        await page.setViewportSize(args.value.Logical);
      if (command === "get_app_settings")
        return {
          onboarding_completed: completed,
          app_language: "en",
          bindings,
        };
      if (command === "get_ai_models") {
        await models.gate;
        models.answered = true;
        return status;
      }
      if (command === "get_dictation_readiness")
        return preparation.ready ? "ready" : "preparing";
      if (command === "download_ai_model") {
        // The command answers at once; the download goes on behind it.
        const requested = status.models.find((model) => model.id === args.id)!;
        requested.downloading = 0;
        await push();
        void (async () => {
          await download.gate;
          requested.downloading = null;
          if (download.fail) download.fail = false;
          else requested.installed = true;
          await push();
        })();
        return null;
      }
      if (command === "change_ai_models_settings") {
        if (prepare.rejectActivation)
          throw { problem: "failed", message: "Cannot activate" };
        if (args.change.speech_model) status.speech = args.change.speech_model;
        await push();
        return null;
      }
      if (command === "prepare_speech_model") {
        if (prepare.fail) throw { problem: "failed", message: "" };
        speech.preparing = holdPreparation;
        await push();
        return null;
      }
      if (command === "complete_talkmate_onboarding") {
        if (completion.reject) {
          completion.reject = false;
          preparation.ready = false;
          throw "Models are not ready";
        }
        completed = true;
      }
      if (command === "get_windows_microphone_permission_status") {
        if (permissions === "error") throw "Permission check failed";
        return {
          supported: true,
          overall_access: permissions === "granted" ? "allowed" : permissions,
        };
      }
      if (
        command.includes("check_accessibility_permission") ||
        command.includes("check_microphone_permission")
      ) {
        if (permissions === "error") throw "Permission check failed";
        return permissions === "granted";
      }
      if (
        command === "get_available_microphones" ||
        command === "get_available_output_devices" ||
        command === "get_personal_vocabulary" ||
        command === "get_notes" ||
        command === "get_voice_shortcuts"
      )
        return [];
      return null;
    },
  );
  await context.addInitScript((os) => {
    const callbacks = new Map<number, (event: unknown) => void>();
    const listeners = new Map<string, number[]>();
    let nextId = 0;
    Object.assign(window, {
      // Delivers a native event, as the app's backend would.
      emitTauri: (event: string, payload?: unknown) =>
        listeners
          .get(event)
          ?.forEach((handler) => callbacks.get(handler)?.({ event, payload })),
      __TAURI_OS_PLUGIN_INTERNALS__: { platform: os, os_type: os },
      __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
      __TAURI_INTERNALS__: {
        metadata: {
          currentWindow: {
            label: location.search.includes("setup") ? "setup" : "main",
          },
        },
        transformCallback: (callback: (event: unknown) => void) => {
          callbacks.set(++nextId, callback);
          return nextId;
        },
        invoke: async (command: string, args: any) => {
          if (command === "plugin:event|listen") {
            if (args.event === "window-presentation") {
              (window as any).dispatchPresentation = (request: Request) =>
                callbacks.get(args.handler)?.({ payload: request });
            }
            listeners.set(args.event, [
              ...(listeners.get(args.event) ?? []),
              args.handler,
            ]);
            return args.handler;
          }
          const result = await (window as any).nativeInvoke(
            command,
            JSON.parse(JSON.stringify(args ?? {})),
          );
          if (result?.nativeFailure) throw result.nativeFailure;
          return result;
        },
      },
    });
  }, os);
  await main.setViewportSize({ width: 1280, height: 800 });
  await setup.setViewportSize({ width: 520, height: 340 });
  await main.goto("/");
  // Start the setup webview after the initial request, exercising its snapshot handshake.
  const startSetup = async () => {
    await expect.poll(() => request.id).toBeGreaterThan(0);
    await setup.goto("/?window=setup");
  };
  // Held models hold the initial request too, until they are released.
  if (!holdModels) await startSetup();
  return {
    setup,
    status,
    push,
    visible,
    calls,
    errors,
    select,
    preparation,
    completion,
    download,
    prepare,
    models,
    /** Answers the held `get_ai_models` calls, then starts setup. */
    releaseModels: () => {
      releaseModels();
      return startSetup();
    },
    /** Moves the speech model's download on. */
    progress: (fraction: number) => {
      speech.downloading = fraction;
      return push();
    },
    /** The speech model is ready. */
    finishPreparing: () => {
      speech.preparing = false;
      return push();
    },
    holdDownload: () => {
      let release!: () => void;
      download.gate = new Promise<void>((resolve) => {
        release = resolve;
      });
      return release;
    },
    emit: (event: string, payload?: unknown) =>
      main.evaluate(
        ({ event, payload }) => (window as any).emitTauri(event, payload),
        { event, payload },
      ),
    request: () => request,
  };
}

test("main retries failed input and window reveal without restarting working shortcuts", async ({
  context,
  page,
}) => {
  const app = await desktop(
    context,
    page,
    "windows",
    true,
    true,
    false,
    false,
    false,
    {
      failOnce: ["initialize_enigo", "window_content_ready"],
    },
  );
  await expect.poll(() => app.visible.main).toBe(true);
  const count = (name: string) =>
    app.calls.filter(
      ({ label, command }) => label === "main" && command === name,
    ).length;
  await expect.poll(() => count("initialize_enigo")).toBe(2);
  expect(count("initialize_shortcuts")).toBe(1);
  expect(count("window_content_ready")).toBe(2);
  expect(app.errors).toEqual([]);
});

test("first launch retries a failed Setup reveal", async ({
  context,
  page,
}) => {
  const app = await desktop(
    context,
    page,
    "windows",
    false,
    true,
    false,
    false,
    false,
    { failOnce: ["window_content_ready"] },
  );
  await expect.poll(() => app.visible.setup).toBe(true);
  expect(app.visible.main).toBe(false);
  expect(
    app.calls.filter(
      ({ label, command }) =>
        label === "setup" && command === "window_content_ready",
    ),
  ).toHaveLength(2);
  expect(app.errors).toEqual([]);
});

test("failed startup requests recover instead of leaving both windows hidden", async ({
  context,
  page,
}) => {
  const app = await desktop(
    context,
    page,
    "windows",
    true,
    true,
    false,
    false,
    false,
    {
      failOnce: ["complete_window_startup"],
    },
  );
  await expect.poll(() => app.visible.main).toBe(true);
  expect(
    app.calls
      .filter(({ command }) => command === "complete_window_startup")
      .map((call) => call.args.recovery),
  ).toEqual([false, true]);
  expect(app.errors).toEqual([]);
});

for (const os of ["macos", "windows", "linux"]) {
  test(`${os} returning-user startup enables shortcuts while installed models are still loading`, async ({
    context,
    page,
  }) => {
    const app = await desktop(context, page, os, true, true, false, true);
    await expect
      .poll(() =>
        app.calls.some(({ command }) => command === "initialize_shortcuts"),
      )
      .toBe(true);
    // The user can speak while the model loads: a dictation waits for it.
    await expect(
      page.getByRole("heading", { name: "TalkMate’s ready to listen" }),
    ).toBeVisible();
    await expect(page.getByText("Getting ready…")).toHaveCount(0);
    expect(app.errors).toEqual([]);
  });

  for (const completed of [false, true]) {
    test(`${os} ${completed ? "returning" : "new"} user switches independent windows without resizing main`, async ({
      context,
      page,
    }) => {
      // A returning user's app here started at login, in the tray.
      const app = await desktop(context, page, os, completed, true, completed);
      if (completed) {
        expect(app.visible.main).toBe(false);
        await app.select(0);
      }
      await expect.poll(() => app.visible.setup).toBe(true);
      for (const section of ["home", "vocabulary", "shortcuts", "settings"]) {
        // Background the setup page, then use the native tray navigation request.
        await page.bringToFront();
        await app.select(null, section);
        await expect.poll(() => app.visible.main).toBe(true);
        expect(app.visible.setup).toBe(false);
        await expect(page.locator("[data-setup-assistant]")).toHaveCount(0);
        await expect(app.setup.locator("[data-setup-assistant]")).toHaveCount(
          0,
        );
        await app.select(0);
        await expect.poll(() => app.visible.setup).toBe(true);
        expect(app.visible.main).toBe(false);
        await expect(
          app.setup.getByRole("button", { name: "Get started" }),
        ).toBeVisible();
      }
      expect(
        app.calls.filter(
          ({ label, command }) =>
            label === "main" && command.startsWith("plugin:window|set_"),
        ),
      ).toEqual([]);
      expect(app.errors).toEqual([]);
    });
  }

  test(`${os} returning user gets shortcuts before the installed models answer`, async ({
    context,
    page,
  }) => {
    // The speech model is missing, and the models have not answered yet.
    const app = await desktop(
      context,
      page,
      os,
      true,
      false,
      false,
      false,
      false,
      {
        holdModels: true,
      },
    );
    const mainCalls = (command: string) =>
      app.calls.filter(
        (call) => call.label === "main" && call.command === command,
      );
    await expect.poll(() => mainCalls("initialize_shortcuts").length).toBe(1);
    expect(mainCalls("initialize_enigo")).toHaveLength(1);
    expect(app.models.answered).toBe(false);
    // The device lists wait for the main app.
    expect(mainCalls("get_available_microphones")).toEqual([]);
    expect(mainCalls("complete_window_startup")).toEqual([]);
    // A dictation that fails meanwhile still says why.
    await app.emit("recording-error", {
      error_type: "no_input_device",
      detail: null,
    });
    await expect(
      page.getByText("No Microphone Found", { exact: true }),
    ).toBeVisible();
    // The models answer: setup still downloads the missing one first.
    await app.releaseModels();
    await expect
      .poll(() => mainCalls("complete_window_startup")[0]?.args)
      .toEqual({ setupStep: 4, recovery: true });
    await expect.poll(() => app.visible.main, { timeout: 15_000 }).toBe(true);
    expect(
      app.calls
        .filter(({ command }) => command === "download_ai_model")
        .map(({ args }) => args.id),
    ).toEqual([SPEECH]);
    expect(app.visible.setup).toBe(false);
    expect(
      app.calls.some(
        ({ command, args }) =>
          command === "set_onboarding_practice" && args.round,
      ),
    ).toBe(false);
    // Input started once, even across the switch from setup to Home.
    expect(mainCalls("initialize_shortcuts")).toHaveLength(1);
    expect(mainCalls("initialize_enigo")).toHaveLength(1);
    expect(app.errors).toEqual([]);
  });
  test(`${os} hidden first launch stays hidden until setup is explicitly requested`, async ({
    context,
    page,
  }) => {
    const app = await desktop(context, page, os, false, true, true);
    await expect
      .poll(() =>
        app.calls.some(
          ({ label, command }) =>
            label === "setup" && command === "window_content_ready",
        ),
      )
      .toBe(true);
    expect(app.visible).toEqual({ main: false, setup: false });
    // Closing an incomplete setup keeps both windows hidden and must not start
    // the microphone or global shortcuts on the unseen home screen.
    await app.select(null, null, false);
    await expect
      .poll(() =>
        app.calls.some(
          ({ label, command, args }) =>
            label === "main" &&
            command === "window_content_ready" &&
            args.id === app.request().id,
        ),
      )
      .toBe(true);
    expect(
      app.calls.some(({ command }) => command === "initialize_shortcuts"),
    ).toBe(false);
    expect(
      app.calls.some(({ command }) => command === "get_available_microphones"),
    ).toBe(false);
    await app.select(0);
    await expect.poll(() => app.visible.setup).toBe(true);
  });
}

test("a returning user with cleanup off downloads only the speech model", async ({
  context,
  page,
}) => {
  const app = await desktop(
    context,
    page,
    "windows",
    true,
    false,
    false,
    false,
    true,
  );
  await expect.poll(() => app.visible.main, { timeout: 15_000 }).toBe(true);
  expect(
    app.calls
      .filter(({ command }) => command === "download_ai_model")
      .map(({ args }) => args.id),
  ).toEqual([SPEECH]);
  // Cleanup stays off.
  expect(
    app.calls.filter(
      ({ command, args }) =>
        command === "change_ai_models_settings" && args.change.cleanup_provider,
    ),
  ).toEqual([]);
  expect(app.errors).toEqual([]);
});

for (const os of ["macos", "windows"]) {
  test(`${os} returning user without permissions gets no shortcuts until setup`, async ({
    context,
    page,
  }) => {
    const app = await desktop(
      context,
      page,
      os,
      true,
      true,
      false,
      false,
      false,
      {
        permissions: "denied",
      },
    );
    const startup = app.calls.find(
      ({ command }) => command === "complete_window_startup",
    );
    expect(startup?.args).toEqual({ setupStep: 1, recovery: true });
    await expect.poll(() => app.visible.setup).toBe(true);
    expect(
      app.calls.filter(
        ({ label, command }) =>
          label === "main" &&
          (command === "initialize_shortcuts" ||
            command === "initialize_enigo" ||
            command === "get_available_microphones"),
      ),
    ).toEqual([]);
    expect(app.errors).toEqual([]);
  });

  for (const permissions of os === "windows"
    ? (["error", "unknown"] as const)
    : (["error"] as const))
    test(`${os} a permission check that finds ${permissions} starts shortcuts only once the app opens`, async ({
      context,
      page,
    }) => {
      const app = await desktop(
        context,
        page,
        os,
        true,
        true,
        false,
        false,
        false,
        {
          holdModels: true,
          permissions,
        },
      );
      const mainCommands = () =>
        app.calls
          .filter(({ label }) => label === "main")
          .map(({ command }) => command);
      await expect
        .poll(() =>
          mainCommands().some(
            (command) =>
              command.includes("check_microphone_permission") ||
              command === "get_windows_microphone_permission_status",
          ),
        )
        .toBe(true);
      expect(mainCommands()).not.toContain("initialize_shortcuts");
      await app.releaseModels();
      await expect
        .poll(() => mainCommands().includes("initialize_shortcuts"))
        .toBe(true);
      // Shortcuts waited for the startup to finish.
      expect(mainCommands().indexOf("initialize_shortcuts")).toBeGreaterThan(
        mainCommands().indexOf("complete_window_startup"),
      );
      expect(
        mainCommands().filter((command) => command === "initialize_shortcuts"),
      ).toHaveLength(1);
      if (os === "macos") {
        const fix = page.getByRole("button", { name: "Fix", exact: true });
        await fix.click();
        await expect
          .poll(() =>
            mainCommands().some((command) =>
              command.includes("request_accessibility_permission"),
            ),
          )
          .toBe(true);
        const checks = () =>
          mainCommands().filter((command) =>
            command.includes("check_accessibility_permission"),
          ).length;
        const before = checks();
        await fix.click();
        await expect.poll(checks).toBeGreaterThan(before);
        await expect(fix).toBeVisible();
      }
      expect(app.errors).toEqual([]);
    });

  test(`${os} setup gets the downloaded model ready and retries without another download`, async ({
    context,
    page,
  }) => {
    const app = await desktop(context, page, os, false, false, false, true);
    const release = app.holdDownload();
    app.prepare.fail = true;
    await app.select(4);
    const heading = app.setup.getByRole("heading", { level: 1 });
    const progress = app.setup.getByRole("progressbar");
    await expect(heading).toHaveText("Preparing dictation.");
    await expect(progress).toBeVisible();
    await expect(progress).toHaveAttribute("aria-valuenow", "0");
    release();
    // The model could not be got ready.
    await expect(heading).toHaveText("Download paused.");
    await expect(app.setup.locator("[data-slot=toast]")).toHaveCount(0);
    app.prepare.fail = false;
    await app.setup
      .getByRole("button", { name: "Try again", exact: true })
      .click();
    // Getting ready is no download, and can take a while the first time.
    await expect(heading).toHaveText("Preparing dictation.");
    await expect(progress).toHaveAttribute("aria-valuenow", "95");
    await app.finishPreparing();
    // Ready models open the app by themselves.
    await expect.poll(() => app.visible.main).toBe(true);
    expect(
      app.calls.filter(({ command }) => command === "download_ai_model"),
    ).toHaveLength(1);
    expect(app.errors).toEqual([]);
  });

  test(`${os} reopening setup prepares existing files before the app opens`, async ({
    context,
    page,
  }) => {
    const app = await desktop(context, page, os, true, true, false, true);
    // The setup assistant's Downloading screen.
    await app.select(4);
    await expect(app.setup.getByRole("heading", { level: 1 })).toHaveText(
      "Preparing dictation.",
    );
    await expect
      .poll(() =>
        app.calls.some(({ command }) => command === "prepare_speech_model"),
      )
      .toBe(true);
    expect(
      app.calls.some(({ command }) => command.startsWith("download_")),
    ).toBe(false);
    await app.finishPreparing();
    await expect.poll(() => app.visible.main).toBe(true);
    expect(app.errors).toEqual([]);
  });
}

test("recovering missing cleanup keeps ready cloud speech", async ({
  context,
  page,
}) => {
  const app = await desktop(context, page, "windows", false, false);
  Object.assign(app.status, { cloud: { speech: "openai_api" } });
  app.status.text.push({
    ...app.status.text[0],
    id: "openai_api",
    ready: true,
  });
  app.status.models.find((model) => model.id === "s1_mini")!.installed = false;
  await app.push();
  await app.select(4);
  await expect.poll(() => app.visible.main).toBe(true);
  expect(
    app.calls
      .filter(({ command }) => command === "download_ai_model")
      .map(({ args }) => args.id),
  ).toEqual(["s1_mini"]);
  expect(
    app.calls.filter(({ command }) =>
      [
        "change_ai_models_settings",
        "change_cloud_speech",
        "prepare_speech_model",
      ].includes(command),
    ),
  ).toEqual([]);
  expect(app.errors).toEqual([]);
});

for (const installed of [true, false]) {
  test(
    "setup retries failed activation " +
      (installed ? "of an installed model" : "after download"),
    async ({ context, page }) => {
      const app = await desktop(context, page, "windows", false, false);
      app.status.models.find((model) => model.id === SPEECH)!.installed =
        installed;
      app.prepare.rejectActivation = true;
      await app.push();
      await app.select(4);
      const retry = app.setup.getByRole("button", { name: "Try again" });
      await expect(retry).toBeVisible();
      app.prepare.rejectActivation = false;
      await retry.click();
      await expect.poll(() => app.visible.main).toBe(true);
      expect(
        app.calls.filter(({ command }) => command === "download_ai_model"),
      ).toHaveLength(installed ? 0 : 1);
      expect(app.status.speech).toBe(SPEECH);
      expect(app.errors).toEqual([]);
    },
  );
}

test("a rejected window transition can be retried", async ({
  context,
  page,
}) => {
  const app = await desktop(context, page, "windows", true, true);
  app.completion.rejectWindow = true;
  await app.select(4);
  const retry = app.setup.getByRole("button", { name: "Try again" });
  await expect(retry).toBeVisible({ timeout: 10000 });
  await expect(app.setup.getByRole("heading", { level: 1 })).toHaveText(
    "Something went wrong",
  );
  app.completion.rejectWindow = false;
  await retry.click();
  await expect.poll(() => app.visible.main).toBe(true);
  expect(
    app.calls.filter(
      ({ command }) => command === "complete_talkmate_onboarding",
    ),
  ).toHaveLength(1);
  expect(
    app.calls.filter(({ command }) => command === "finish_setup_window"),
  ).toHaveLength(2);
  expect(app.errors).toEqual([]);
});

test("reopening setup for permissions leaves cleanup off", async ({
  context,
  page,
}) => {
  const app = await desktop(
    context,
    page,
    "windows",
    true,
    true,
    false,
    false,
    true,
  );
  await app.select(1);
  await expect
    .poll(() =>
      app.calls.some(({ command }) => command === "prepare_speech_model"),
    )
    .toBe(true);
  expect(
    app.calls.filter(({ command }) =>
      ["download_ai_model", "change_ai_models_settings"].includes(command),
    ),
  ).toEqual([]);
});

test("setup on a paired computer's API downloads and changes nothing there", async ({
  context,
  page,
}) => {
  const app = await desktop(context, page, "windows", false, false);
  Object.assign(app.status, {
    linked: true,
    computer: "Office PC",
    cloud: {
      speech: "openai_api",
      openai_batch: false,
      gemini_batch: false,
      smart: false,
      delay: "",
    },
  });
  app.preparation.ready = true;
  await app.push();
  await app.select(4);
  await expect.poll(() => app.visible.main, { timeout: 15_000 }).toBe(true);
  const commands = app.calls.map(({ command }) => command);
  expect(commands).toContain("complete_talkmate_onboarding");
  for (const command of [
    "download_ai_model",
    "change_ai_models_settings",
    "change_cloud_speech",
  ])
    expect(commands).not.toContain(command);
  expect(app.errors).toEqual([]);
});

for (const [os, push_to_talk, keys] of [
  ["macos", "option", "⌥ Option"],
  ["macos", "option_right", "Right ⌥ Option"],
  ["windows", "alt_left", "Left Alt"],
  ["linux", "ctrl+shift+f8", "Ctrl+Shift+F8"],
] as const) {
  test(`${os} finishing practice greets the user once over Home with ${push_to_talk}`, async ({
    context,
    page,
  }) => {
    const dark = os === "windows";
    await page.emulateMedia({ colorScheme: dark ? "dark" : "light" });
    const app = await desktop(
      context,
      page,
      os,
      false,
      true,
      false,
      false,
      false,
      {
        bindings: {
          push_to_talk: { id: "push_to_talk", current_binding: push_to_talk },
        },
      },
    );
    await expect.poll(() => app.visible.setup).toBe(true);
    const finish = (allSet: boolean) =>
      app.setup.evaluate(
        ({ id, allSet }) =>
          (window as any).__TAURI_INTERNALS__.invoke("finish_setup_window", {
            id,
            allSet,
          }),
        { id: app.request().id, allSet },
      );
    const dialog = page.getByRole("dialog", { name: "You’re all set." });

    await finish(true);
    await expect.poll(() => app.visible.main).toBe(true);
    await expect(dialog).toBeVisible();
    await expect(page.locator(".all-set-panel")).toHaveCSS(
      "background-color",
      dark ? "rgb(32, 29, 29)" : "rgb(255, 255, 255)",
    );
    await expect(dialog.locator("h2")).toHaveCSS(
      "color",
      dark ? "rgb(253, 252, 252)" : "rgb(28, 28, 28)",
    );
    await expect(dialog).toContainText("Click where you’d normally type.");
    await expect(dialog.locator("kbd")).toHaveText(keys.split("+"));
    await expect(dialog).toContainText(/Hold\s*\S.*and speak\./);
    await expect(
      dialog.getByRole("button", { name: /open talkmate/i }),
    ).toHaveCount(0);
    await page.keyboard.press("Escape");
    await expect(dialog).toHaveCount(0);
    if (os === "windows") {
      await expect(page.locator("main kbd")).toHaveText("Left Alt");
    } else if (push_to_talk === "option_right") {
      await expect(page.locator("main kbd")).toHaveText("⌥");
      await expect(page.getByText("Hold the Right Option")).toBeVisible();
    }

    // Moving around the app never brings it back.
    await app.select(null, "vocabulary");
    await app.select(null, "home");
    await expect(page.getByRole("dialog")).toHaveCount(0);

    // Each finished practice greets once more: the close button closes it.
    await app.select(0);
    await finish(true);
    await expect(dialog).toBeVisible();
    await dialog.getByRole("button", { name: "Close" }).click();
    await expect(dialog).toHaveCount(0);

    // So does a click outside it.
    await app.select(0);
    await finish(true);
    await expect(dialog).toBeVisible();
    await page.mouse.click(8, 400);
    await expect(dialog).toHaveCount(0);

    // Setup closed without practice opens Home with no greeting.
    await app.select(0);
    await finish(false);
    await expect.poll(() => app.visible.main).toBe(true);
    await expect(page.getByRole("dialog")).toHaveCount(0);
    expect(app.errors).toEqual([]);
  });
}

test("a failed model download offers Try again, which downloads again", async ({
  context,
  page,
}) => {
  const app = await desktop(context, page, "windows", false, false);
  app.download.fail = true;
  await app.select(4);
  const heading = app.setup.getByRole("heading", { level: 1 });
  await expect(heading).toHaveText("Download paused.");
  await app.setup
    .getByRole("button", { name: "Try again", exact: true })
    .click();
  await expect.poll(() => app.visible.main).toBe(true);
  expect(
    app.calls.filter(({ command }) => command === "download_ai_model"),
  ).toHaveLength(2);
  expect(app.errors).toEqual([]);
});

test("rejected completion checks the models again, then opens the app", async ({
  context,
  page,
}) => {
  const app = await desktop(context, page, "macos", true, true);
  app.completion.reject = true;
  await app.select(4);
  // Each attempt has its own preparation and ready delays. Verify the
  // second check before waiting for setup to hand off to the main window.
  await expect
    .poll(() =>
      app.calls.filter(
        ({ label, command }) =>
          label === "setup" && command === "prepare_speech_model",
      ),
    )
    .toHaveLength(2);
  await expect.poll(() => app.visible.main).toBe(true);
  expect(
    app.calls.filter(
      ({ command }) => command === "complete_talkmate_onboarding",
    ),
  ).toHaveLength(2);
  await expect(app.setup.locator("[data-slot=toast]")).toHaveCount(0);
  expect(app.errors).toEqual([]);
});

test("a pause from the tray shows once on Home, and as a banner on other pages", async ({
  context,
  page,
}) => {
  const app = await desktop(context, page, "macos", true, true);
  const paused = page.getByText("TalkMate is paused", { exact: true });
  const banner = page
    .getByRole("status")
    .filter({ hasText: "TalkMate is paused" });
  await expect(
    page.getByRole("heading", { name: "TalkMate’s ready to listen" }),
  ).toBeVisible();

  await app.emit("talkmate-paused-changed", true);
  await expect(paused).toHaveCount(1);
  await expect(banner).toHaveCount(0);

  await page.getByRole("button", { name: "Notes", exact: true }).click();
  await expect(banner).toBeVisible();
  await app.emit("talkmate-paused-changed", false);
  await expect(banner).toHaveCount(0);
  expect(app.errors).toEqual([]);
});
