import { test, expect } from "@playwright/test";
import { aiModelsStatus, installAiModels } from "./aiModels";

for (const os of ["macos", "windows", "linux"]) {
  test(`setup adapts across steps, refreshes and reopening on ${os}`, async ({
    page,
  }) => {
    // The whole flow, every step and the practice reveal, in one go.
    test.slow();
    const savedTheme = os === "windows" ? "dark" : "light";
    const maximizedSize = { width: 1280, height: 800 };
    let visible = false;
    let reveals = 0;
    const resizeCommands: string[] = [];
    await page.setViewportSize(maximizedSize);
    // The native owner sizes setup before revealing. The webview must fill the
    // frame without issuing its own size or position commands.
    await page.exposeFunction("nativeWindow", async (command: string) => {
      if (command === "hide") visible = false;
      if (command === "window_content_ready") {
        visible = true;
        reveals++;
      }
      if (
        [
          "set_size",
          "set_min_size",
          "center",
          "maximize",
          "unmaximize",
        ].includes(command)
      )
        resizeCommands.push(command);
    });
    const expectFits = async () => {
      const dimensions = await page
        .locator("[data-setup-assistant]")
        .boundingBox();
      expect(dimensions?.width).toBe(page.viewportSize()!.width);
      expect(dimensions?.height).toBe(page.viewportSize()!.height);
      expect(
        await page.evaluate(
          () => document.documentElement.scrollWidth <= innerWidth,
        ),
      ).toBe(true);
      const action = page.locator(".setup-button").last();
      if (await action.count()) await expect(action).toBeInViewport();
    };
    // A new computer: no model is downloaded or in use.
    await page.addInitScript(
      installAiModels,
      aiModelsStatus({ installed: [], speech: null, cleanup: null }),
    );
    await page.addInitScript((os) => {
      let micAllowed = false;
      let selectedMicrophone = "default";
      let clamshellMicrophone: string | null = "USB microphone";
      let nextCallback = 1;
      const callbacks = new Map<number, (event: any) => void>();
      const listeners = new Map<number, { event: string; handler: number }>();
      const streams = new Map<string, ReturnType<typeof setInterval>>();
      const check = {
        streams,
        starts: [] as string[],
        stops: [] as string[],
        mode: "silent",
        silentSamples: 0,
        usbConnected: true,
        lidClosed: false,
        release: undefined as (() => void) | undefined,
      };
      (window as any).micCheck = check;
      // Models download offline-first, so the paused state shows before a retry.
      const models = (window as any).aiModels;
      models.offline = true;
      models.emit = (status: unknown) =>
        (window as any).emitNative("ai-models-status", status);
      const invoked: string[] = [];
      (window as any).invoked = invoked;
      const requestFrame = window.requestAnimationFrame.bind(window);
      window.requestAnimationFrame = (callback) =>
        (window as any).nativeHidden ? 0 : requestFrame(callback);
      const fontsReady = document.fonts.ready;
      const delayedFonts = new Promise<void>((resolve) => {
        (window as any).finishLoadingFonts = () => fontsReady.then(resolve);
      });
      Object.defineProperty(document.fonts, "ready", {
        get: () => delayedFonts,
      });
      Object.assign(window, {
        emitNative: (event: string, payload: unknown) => {
          for (const [id, listener] of listeners) {
            if (listener.event === event)
              callbacks.get(listener.handler)?.({ id, event, payload });
          }
        },
        micLevelListenerCount: () =>
          [...listeners.values()].filter(
            (listener) => listener.event === "mic-level",
          ).length,
        __TAURI_OS_PLUGIN_INTERNALS__: { platform: os },
        __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
        __TAURI_INTERNALS__: {
          metadata: { currentWindow: { label: "setup" } },
          transformCallback: (callback: (event: any) => void) => {
            const id = nextCallback++;
            callbacks.set(id, callback);
            return id;
          },
          invoke: async (command: string, args: any) => {
            invoked.push(command);
            if (command === "set_onboarding_practice") {
              (window as any).practiceRound = args.round;
              (window as any).requiredDoubleTap = args.doubleTapBinding;
              return;
            }
            if (command === "plugin:window|hide") {
              (window as any).nativeHidden = true;
            }
            if (command.startsWith("plugin:window|")) {
              return (window as any).nativeWindow(
                command.split("|")[1],
                JSON.parse(JSON.stringify(args?.value ?? null)),
              );
            }
            if (command === "window_content_ready") {
              (window as any).nativeHidden = false;
              return (window as any).nativeWindow(command, null);
            }
            if (command === "plugin:event|listen") {
              const id = nextCallback++;
              listeners.set(id, args);
              return id;
            }
            if (command === "plugin:event|unlisten") {
              listeners.delete(args.eventId);
              return;
            }
            if (command === "get_paused") return false;
            if (command === "get_overlay_state") return { latched: false };
            if (command === "get_app_settings")
              return {
                app_language: "en",
                bindings: {
                  push_to_talk: {
                    id: "push_to_talk",
                    current_binding:
                      os === "macos"
                        ? "option"
                        : os === "linux"
                          ? "ctrl+shift+f8"
                          : "alt_left",
                  },
                  hands_free: {
                    id: "hands_free",
                    current_binding: "ctrl+space",
                  },
                  hands_free_2: {
                    id: "hands_free_2",
                    current_binding: "shift_right",
                    double_tap: true,
                  },
                },
                selected_microphone: selectedMicrophone,
                clamshell_microphone: clamshellMicrophone,
              };
            if (command === "get_available_microphones")
              return [
                { name: "Default", index: "default", is_default: true },
                { name: "Built-in microphone", index: "1", is_default: false },
                { name: "USB microphone", index: "2", is_default: false },
              ].filter(
                (device) =>
                  check.usbConnected || device.name !== "USB microphone",
              );
            if (command === "set_selected_microphone") {
              selectedMicrophone = args.deviceName;
              return;
            }
            if (command === "set_clamshell_microphone") {
              clamshellMicrophone =
                args.deviceName === "default" ? null : args.deviceName;
              return;
            }
            if (command === "get_microphone_check_input")
              return {
                setting:
                  check.lidClosed && clamshellMicrophone
                    ? "clamshell_microphone"
                    : "selected_microphone",
                default_device: "Built-in microphone",
              };
            if (command === "start_microphone_check") {
              check.starts.push(args.session);
              if (check.mode === "fail") throw "Device unavailable";
              if (check.mode === "pending")
                await new Promise<void>((resolve) => {
                  check.release = resolve;
                });
              check.release = undefined;
              streams.set(
                args.session,
                setInterval(() => {
                  if (check.mode === "disconnected") return;
                  if (check.mode === "silent") check.silentSamples++;
                  for (const [id, listener] of listeners) {
                    if (listener.event === "microphone-check-levels")
                      callbacks.get(listener.handler)?.({
                        id,
                        event: listener.event,
                        payload: {
                          session: args.session,
                          levels:
                            check.mode === "silent"
                              ? [0, 0, 0, 0]
                              : [0.1, 0.7, 0.4, 0.9],
                        },
                      });
                  }
                }, 60),
              );
              return;
            }
            if (command === "stop_microphone_check") {
              check.stops.push(args.session);
              clearInterval(streams.get(args.session));
              streams.delete(args.session);
              return;
            }
            if (
              command.includes("request_microphone_permission") ||
              command === "open_microphone_privacy_settings"
            ) {
              micAllowed = true;
              return;
            }
            if (command === "get_windows_microphone_permission_status") {
              return {
                supported: true,
                overall_access: micAllowed ? "allowed" : "denied",
              };
            }
            if (command.includes("check_microphone_permission"))
              return micAllowed;
            if (command.includes("request_accessibility_permission")) {
              (window as any).accessibilityAllowed = true;
              return;
            }
            if (command.includes("check_accessibility_permission"))
              return (window as any).accessibilityAllowed === true;
            return models.handle(command, args)?.value ?? null;
          },
        },
      });
    }, os);
    await page.route("**/setup-test", (route) =>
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
          const platform = window.__TAURI_OS_PLUGIN_INTERNALS__.platform;
          document.documentElement.dataset.platform = platform;
          document.documentElement.dataset.theme = "${savedTheme}";
          const { default: WindowControls } = await import('/src/components/WindowControls.tsx');
          await import('/src/App.css');
          const { applyLanguage } = await import('/src/i18n/index.ts');
          window.applyLanguage = applyLanguage;
          const { useSettings } = await import('/src/hooks/useSettings.ts');
          const { useSettingsStore } = await import('/src/stores/settingsStore.ts');
          window.useSettingsStore = useSettingsStore;
          const { followAiModels } = await import('/src/stores/aiModelsStore.ts');
          followAiModels();
          const { default: Wizard } = await import('/src/components/onboarding/OnboardingWizard.tsx');
          const root = ReactDOM.createRoot(document.getElementById('root'));
          // SetupWindow keeps onReady stable for one presentation. A new callback
          // on each settings update hides the window and drops animation frames.
          const onReady = () => window.__TAURI_INTERNALS__.invoke("window_content_ready");
          const TestWizard = ({ initialStep = 0 }) => {
            useSettings();
            return React.createElement(Wizard, { initialStep, onComplete: (practiced) => { window.completedWith = practiced; }, onReady });
          };
          window.mountWizard = (initialStep = 0) => root.render(React.createElement(React.StrictMode, null,
            React.createElement(TestWizard, { initialStep }),
            platform === 'windows' && React.createElement(WindowControls, { maximizable: false })
          ));
          window.closeWizard = () => root.render(null);
          window.refreshWizard = async () => {
            const updated = await import('/src/components/onboarding/OnboardingWizard.tsx?t=' + Date.now());
            RefreshRuntime.validateRefreshBoundaryAndEnqueueUpdate('setup-test', { default: Wizard }, updated);
          };
          window.mountWizard();
        </script></body></html>`,
      }),
    );
    await page.goto("/setup-test");
    await expect(
      page.getByRole("button", { name: "Get started" }),
    ).toBeVisible();
    // Font loading and Strict Mode must not reveal a stale presentation.
    await expect.poll(() => visible).toBe(false);
    expect(reveals).toBe(0);
    await page.evaluate(() => (window as any).finishLoadingFonts());
    await expect.poll(() => visible).toBe(true);
    expect(reveals).toBe(1);
    expect(resizeCommands).toEqual([]);
    await expectFits();

    const heading = page.getByRole("heading", { level: 1 });
    const stage = page.locator('[aria-current="step"]');
    await expect(stage).toHaveText("Welcome");
    await expect(heading).toHaveText(/Stop typing,\s*start talking\./);
    const [ink, accent, surface] = await page.evaluate(() => {
      const probe = document.body.appendChild(document.createElement("i"));
      const colours = ["text-primary", "action", "surface"].map((token) => {
        probe.style.color = `var(--color-${token})`;
        return getComputedStyle(probe).color;
      });
      probe.remove();
      return colours;
    });
    await expect(page.locator("html")).toHaveAttribute(
      "data-theme",
      savedTheme,
    );
    await expect(heading).toHaveCSS("font-family", /Fraunces/);
    await expect(heading).toHaveCSS("color", ink);
    await expect(heading.locator("em")).toHaveCSS("color", ink);
    const startButton = page.getByRole("button", { name: "Get started" });
    await expect(startButton).toHaveCSS("background-color", accent);
    await expect(page.locator(".setup-nav")).toHaveCSS(
      "background-color",
      surface,
    );

    if (os === "windows") {
      // Check a longer translation and right-to-left layout on a laptop.
      await page.setViewportSize({ width: 1038, height: 547 });
      for (const language of ["de", "ar"]) {
        await page.evaluate(
          (language) => (window as any).applyLanguage(language),
          language,
        );
        await expect(page.locator("html")).toHaveAttribute(
          "dir",
          language === "ar" ? "rtl" : "ltr",
        );
        await expect(heading).not.toContainText("Stop typing");
        await expect(heading).toBeInViewport({ ratio: 1 });
        await expect(page.getByRole("main").getByRole("button")).toBeInViewport(
          { ratio: 1 },
        );
        await expectFits();
      }
      await page.evaluate(() => (window as any).applyLanguage("en"));
      await page.setViewportSize(maximizedSize);
    }

    const next = page.getByRole("button", { name: "Continue", exact: true });
    const micAsk = {
      macos: "Let TalkMate hear you.",
      windows: "Let TalkMate hear you.",
      linux: "Say hello.",
    }[os];
    await page.getByRole("button", { name: "Get started" }).click();
    await expect(stage).toHaveText("Microphone");
    await expect(heading).toHaveText(micAsk!);
    await expectFits();
    // Resizing and a live refresh preserve both the step and the chosen frame.
    await page.setViewportSize({ width: 520, height: 480 });
    await expectFits();
    const beforeRefresh = reveals;
    await page.evaluate(() => (window as any).refreshWizard());
    await expect.poll(() => reveals).toBeGreaterThan(beforeRefresh);
    expect(resizeCommands).toEqual([]);
    await expect(heading).toHaveText(micAsk!);
    await expectFits();
    await page.setViewportSize(maximizedSize);
    // The models start downloading behind the first steps.
    await expect
      .poll(() =>
        page.evaluate(() =>
          (window as any).invoked.includes("download_ai_model"),
        ),
      )
      .toBe(true);
    await expect(page.getByRole("progressbar")).toHaveCount(0);

    if (os !== "linux") {
      expect(
        await page.evaluate(() => (window as any).micCheck.starts),
      ).toEqual([]);
      await page
        .getByRole("button", {
          name: os === "macos" ? "Allow microphone" : "Open Windows Settings",
        })
        .click();
    }
    // Access and the test share a screen: once granted, it listens.
    await expect(heading).toHaveText("Say hello.");
    await expect(next).toBeDisabled();
    await expectFits();
    await expect(
      page.getByRole("combobox", { name: "Microphone", exact: true }),
    ).toHaveText(/System Default|Use regular microphone/);
    const bars = page.locator("[data-audio-waveform] > i");
    await expect(bars).toHaveCount(10);
    const meter = page.locator("[data-audio-waveform]");
    // The capsule has one continuous row, including across the middle.
    const spacing = await bars.evaluateAll((elements) => {
      const x = elements.map((bar) => bar.getBoundingClientRect().x);
      return x.slice(1).map((left, i) => left - x[i]);
    });
    expect(Math.max(...spacing) - Math.min(...spacing)).toBeLessThan(0.1);
    const meterBox = (await meter.boundingBox())!;
    const picker = page.getByRole("combobox", {
      name: "Microphone",
      exact: true,
    });
    expect((await picker.boundingBox())!.y).toBeGreaterThanOrEqual(
      meterBox.y + meterBox.height,
    );
    const tallestBar = () =>
      bars.evaluateAll((elements) =>
        Math.max(
          ...elements.map((element) => element.getBoundingClientRect().height),
        ),
      );
    const dot = (await bars.first().boundingBox())!.width;
    await expect.poll(tallestBar).toBeCloseTo(dot, 1);
    await page.evaluate(() => {
      (window as any).micCheck.mode = "sound";
    });
    await expect(heading).toHaveText("Sounds good.");
    await expect(next).toBeEnabled();
    await expect.poll(tallestBar).toBeGreaterThan(dot * 3);
    // All platforms use the same meter. Sample its animation once.
    if (os === "windows") {
      // Twenty 60ms samples exceed the old 600ms expiry and 500ms timer cadence.
      // When speech stops, the bars glide down to dots: near the dot they
      // slow down, where the springs' fall used to drop straight onto it.
      const release = await page.evaluate(
        (dot) =>
          new Promise<[number, number][]>((resolve) => {
            const frames: [number, number][] = [];
            const bars = [
              ...document.querySelectorAll("[data-audio-waveform] > i"),
            ];
            const start = performance.now();
            (window as any).micCheck.silentSamples = 0;
            (window as any).micCheck.mode = "silent";
            const sample = (now: number) => {
              const height = Math.max(
                ...bars.map((bar) => bar.getBoundingClientRect().height),
              );
              frames.push([now, height]);
              if (now - start < 1500 && height > dot + 0.01)
                requestAnimationFrame(sample);
              else resolve(frames);
            };
            requestAnimationFrame(sample);
          }),
        dot,
      );
      expect(release.at(-1)![1]).toBeCloseTo(dot, 1);
      const fastestFinalFall = Math.max(
        ...release.slice(1).map(([time, height], i) => {
          const [lastTime, lastHeight] = release[i];
          return lastHeight - dot < 3
            ? (lastHeight - height) / (time - lastTime)
            : 0;
        }),
      );
      // In pixels per millisecond: the old fall was about 0.06.
      expect(fastestFinalFall).toBeLessThan(0.04);
      await expect
        .poll(() => page.evaluate(() => (window as any).micCheck.silentSamples))
        .toBeGreaterThanOrEqual(20);
      await expect.poll(tallestBar).toBeCloseTo(dot, 1);
      await expect(heading).toHaveText("Sounds good.");
    }
    if (os === "macos") {
      // Silence, so a meter that reopens stays on "Say hello." until sound returns.
      await page.evaluate(() => {
        (window as any).micCheck.mode = "silent";
        (window as any).micCheck.lidClosed = true;
      });
      await expect(
        page.getByRole("combobox", { name: "Microphone", exact: true }),
      ).toHaveText("USB microphone");
      await page
        .getByRole("combobox", { name: "Microphone", exact: true })
        .click();
      await page
        .getByRole("option", {
          name: "Built-in microphone",
          exact: true,
        })
        .click();
      await expect
        .poll(() =>
          page.evaluate(
            async () =>
              (
                await (window as any).__TAURI_INTERNALS__.invoke(
                  "get_app_settings",
                )
              ).clamshell_microphone,
          ),
        )
        .toBe("Built-in microphone");
      await page
        .getByRole("combobox", { name: "Microphone", exact: true })
        .click();
      await page
        .getByRole("option", { name: "Use regular microphone" })
        .click();
      await expect
        .poll(() =>
          page.evaluate(
            async () =>
              (
                await (window as any).__TAURI_INTERNALS__.invoke(
                  "get_app_settings",
                )
              ).clamshell_microphone,
          ),
        )
        .toBe(null);
      await page.evaluate(() => {
        (window as any).micCheck.lidClosed = false;
      });
      await expect(
        page.getByRole("combobox", { name: "Microphone", exact: true }),
      ).toHaveText(/System Default|Use regular microphone/);
      // Cover device loss and retries once, alongside the Mac lid change.
      let starts = await page.evaluate(
        () => (window as any).micCheck.starts.length,
      );
      await page
        .getByRole("combobox", { name: "Microphone", exact: true })
        .click();
      await page
        .getByRole("option", { name: "USB microphone", exact: true })
        .click();
      await expect
        .poll(() => page.evaluate(() => (window as any).micCheck.starts.length))
        .toBe(starts + 1);
      await expect(heading).toHaveText("Say hello.");
      await expect(
        page.getByRole("combobox", { name: "Microphone", exact: true }),
      ).toHaveText("USB microphone");
      // The meter reopens when a missing saved device returns, even though its
      // persisted preference never changed.
      await page.evaluate(() => {
        (window as any).micCheck.usbConnected = false;
      });
      await expect(
        page.getByRole("combobox", { name: "Microphone", exact: true }),
      ).toHaveText(/System Default|Use regular microphone/);
      await expect
        .poll(() => page.evaluate(() => (window as any).micCheck.starts.length))
        .toBe(starts + 2);
      await page.evaluate(() => {
        (window as any).micCheck.usbConnected = true;
      });
      await expect(
        page.getByRole("combobox", { name: "Microphone", exact: true }),
      ).toHaveText("USB microphone");
      await expect
        .poll(() => page.evaluate(() => (window as any).micCheck.starts.length))
        .toBe(starts + 3);
      starts += 3;
      // A dropped stream hints at another microphone, lets the user through,
      // and reopens by itself until sound comes back.
      await page.evaluate(() => {
        (window as any).micCheck.mode = "disconnected";
      });
      const hint = page.locator(".setup-hint");
      await expect(hint).toHaveText("Can't hear you. Try another microphone.", {
        timeout: 6000,
      });
      await expect(next).toBeEnabled();
      await page.evaluate(() => {
        (window as any).micCheck.mode = "fail";
      });
      // Allow two 2-second retries and time for the next poll on a busy runner.
      await expect
        .poll(
          () => page.evaluate(() => (window as any).micCheck.starts.length),
          {
            timeout: 8000,
          },
        )
        .toBeGreaterThan(starts + 1);
      await page.evaluate(() => {
        (window as any).micCheck.mode = "sound";
      });
      await expect(heading).toHaveText("Sounds good.", { timeout: 8000 });
      await expect(hint).toHaveText("");
    }
    await next.click();
    await expect(heading).toHaveText(
      os === "windows" ? "Bring your own AI." : "Let TalkMate type for you.",
    );
    await expect
      .poll(() =>
        page.evaluate(() => {
          const { starts, stops } = (window as any).micCheck;
          return starts.every((session: string) => stops.includes(session));
        }),
      )
      .toBe(true);
    // Returning to the check starts a fresh confirmation for the same microphone.
    await page.evaluate(() => {
      (window as any).micCheck.mode = "silent";
    });
    await page.getByRole("button", { name: "Back", exact: true }).click();
    await expect(heading).toHaveText("Say hello.");
    await page.evaluate(() => {
      (window as any).micCheck.mode = "sound";
    });
    await expect(heading).toHaveText("Sounds good.");
    await next.click();
    // Closing while the device is opening must release the eventual stream too.
    await page.evaluate(() => {
      (window as any).micCheck.mode = "pending";
    });
    await page.getByRole("button", { name: "Back", exact: true }).click();
    await expect
      .poll(() =>
        page.evaluate(() => Boolean((window as any).micCheck.release)),
      )
      .toBe(true);
    await expect(heading).toHaveText("Say hello.");
    await page.evaluate(() => (window as any).closeWizard());
    await expect(page.locator("[data-setup-assistant]")).toHaveCount(0);
    await expect(page.locator("html")).toHaveAttribute(
      "data-theme",
      savedTheme,
    );
    await page.evaluate(() => (window as any).micCheck.release());
    await expect
      .poll(() =>
        page.evaluate(() => {
          const { starts, stops } = (window as any).micCheck;
          return starts.every((session: string) => stops.includes(session));
        }),
      )
      .toBe(true);
    await expect
      .poll(() =>
        page.evaluate(() => {
          const check = (window as any).micCheck;
          return check.release === undefined && check.streams.size === 0;
        }),
      )
      .toBe(true);
    // Reopening setup goes straight to the test once access was granted.
    await page.evaluate(() => {
      (window as any).micCheck.mode = "sound";
    });
    await page.evaluate(() => (window as any).mountWizard());
    await expectFits();
    await page
      .getByRole("button", { name: "Get started", exact: true })
      .click();
    await expect(heading).toHaveText("Sounds good.");
    await next.click();

    if (os !== "windows") {
      await expect(heading).toHaveText("Let TalkMate type for you.");
      await page
        .getByRole("button", {
          name: os === "macos" ? "Open System Settings" : "Allow",
          exact: true,
        })
        .click();
      if (os === "macos") {
        await expect(heading).toHaveText("Ready to type.");
        await next.click();
      }
    }
    // Bringing an AI is optional.
    await expect(stage).toHaveText("Your AI");
    await expect(heading).toHaveText("Bring your own AI.");
    await expectFits();
    await page.getByRole("button", { name: "Not now", exact: true }).click();
    // Offline, the download pauses with a retry; once ready it moves on.
    await expect(heading).toHaveText("Download paused.");
    await expect(
      page.getByText("Check your internet connection."),
    ).toBeVisible();
    await expectFits();
    await page.evaluate(() => {
      (window as any).aiModels.offline = false;
    });
    await page.getByRole("button", { name: "Try again", exact: true }).click();
    const field = page.locator(".setup-spoken");
    const expectRound = (round: string | null) =>
      expect
        .poll(() => page.evaluate(() => (window as any).practiceRound))
        .toBe(round);
    const action = (name: string) =>
      page.getByRole("button", { name, exact: true });
    const practice = page.getByRole("main");
    const requiredDoubleTap = () =>
      page.evaluate(() => (window as any).requiredDoubleTap);
    const prompt = page.locator(".setup-prompt");
    const keys = prompt.locator(".setup-keys");
    const taps = prompt.locator(".setup-taps");
    /** The instruction: the words before the keys, the keys, the words after. */
    const expectCue = (before: string, key: string[], after: string) =>
      expect(prompt.locator(".setup-cue > span")).toHaveText([
        before,
        key.join(""),
        after,
      ]);
    const holdKey =
      os === "macos"
        ? ["⌥ Option"]
        : os === "linux"
          ? ["Ctrl", "Shift", "F8"]
          : ["Left Alt"];
    await expect(stage).toHaveText("Practice");
    // Setup ends with Practice: there is no Ready stage.
    await expect(page.locator(".setup-stages li").last()).toHaveText(
      "Practice",
    );
    await expect(heading).toHaveText("Reply to Maya.");
    await expect(practice.getByRole("region", { name: "Slack" })).toContainText(
      "Hey! When should we meet for our walk?",
    );
    await expectRound("question");
    await expect.poll(requiredDoubleTap).toBeNull();
    await expect(page.getByRole("textbox")).toHaveCount(0);
    // The writing area asks to be clicked before the instruction shows.
    await expect(prompt).toHaveCount(0);
    await expect(action("Click here to reply")).toBeFocused();
    await expect(action("Skip practice")).toBeVisible();
    // Setup's fixed frame, and that frame shrunk for a 1366×768 laptop at 125%.
    for (const viewport of [maximizedSize, { width: 1038, height: 547 }]) {
      await page.setViewportSize(viewport);
      await expectFits();
    }
    await page.setViewportSize(maximizedSize);
    await action("Click here to reply").click();
    await expect(action("Click here to reply")).toHaveCount(0);
    await expect(field).toBeFocused();
    await expect(field).toContainText(/can we meet by the lake/);
    await expect(field).toBeInViewport({ ratio: 1 });
    await expectCue("Hold", holdKey, "and read aloud.");
    await expect(taps).toHaveCount(0);
    await expect(page.getByText(/Listening/)).toHaveCount(0);
    const notifyPractice = (
      state: string,
      said = "",
      text = "",
      binding_id = "push_to_talk",
    ) =>
      page.evaluate(
        (payload) => (window as any).emitNative("practice-dictation", payload),
        { state, said, text, binding_id },
      );
    const flights = page.locator(".setup-flight");
    /** The removed phrases rest, with their butterflies, in the clearing:
        below the controls, between the flowers and apart from each other. */
    const expectLanded = async (phrases: string[]) => {
      await expect(flights).toHaveText(phrases);
      await expect(flights.locator(".setup-flutter")).toHaveCount(
        phrases.length,
      );
      await expect(page.locator(".setup-flight[data-landed]")).toHaveCount(
        phrases.length,
      );
      // A resized frame moves them on its next resize event.
      await expect(async () => {
        const boxes = await page.evaluate(() => {
          const box = (node: Element) => {
            const { left, right, top, bottom } = node.getBoundingClientRect();
            return { left, right, top, bottom };
          };
          return {
            words: Array.from(
              document.querySelectorAll(".setup-flight .setup-filler"),
              box,
            ),
            butterflies: Array.from(
              document.querySelectorAll(".setup-flight .setup-flutter"),
              box,
            ),
            flowers: Array.from(
              document.querySelectorAll(
                '.setup-scene[data-scene="practice"] :is(.setup-flora, .setup-verge)',
              ),
              box,
            ),
            controls: Array.from(
              document.querySelectorAll(
                ".setup-actions button, .setup-back, .setup-nav, .setup-app",
              ),
              box,
            ),
            width: innerWidth,
            height: innerHeight,
          };
        });
        type Box = (typeof boxes.words)[number];
        const apart = (a: Box, b: Box) =>
          a.right <= b.left ||
          b.right <= a.left ||
          a.bottom <= b.top ||
          b.bottom <= a.top;
        const parts = [...boxes.words, ...boxes.butterflies];
        for (const part of parts) {
          expect(part.left).toBeGreaterThanOrEqual(0);
          expect(part.right).toBeLessThanOrEqual(boxes.width);
          expect(part.top).toBeGreaterThanOrEqual(0);
          expect(part.bottom).toBeLessThanOrEqual(boxes.height);
          for (const other of [...boxes.flowers, ...boxes.controls])
            expect(apart(part, other)).toBe(true);
        }
        boxes.words.forEach((word, i) =>
          boxes.words
            .slice(i + 1)
            .forEach((other) => expect(apart(word, other)).toBe(true)),
        );
        // Together they sit at the bottom centre.
        const left = Math.min(...boxes.words.map((word) => word.left));
        const right = Math.max(...boxes.words.map((word) => word.right));
        expect(Math.abs((left + right) / 2 - boxes.width / 2)).toBeLessThan(
          boxes.width * 0.05,
        );
        for (const word of boxes.words)
          expect(word.top).toBeGreaterThan(boxes.height * 0.6);
      }).toPass();
    };
    const start = async () => {
      await notifyPractice("listening");
      await expect(practice).toHaveAttribute("data-state", "listening");
      await expect(field).toBeFocused();
      await expectCue("Release", holdKey, "to finish.");
      await expect(keys).toHaveAttribute("data-held", "true");
      // No label: the capsule shows the recording, and says so only to
      // screen readers.
      await expect(page.getByText("Listening…")).toHaveClass("sr-only");
      await expect(action("Stop recording")).toHaveCount(0);
      await expect(action("Continue")).toHaveCount(0);
      await expect(action("Skip practice")).toHaveCount(0);
      await expect(action("Back")).toHaveCount(0);
      await expect
        .poll(() =>
          page.evaluate(() => (window as any).micLevelListenerCount()),
        )
        .toBe(1);
    };
    const stop = async () => {
      await notifyPractice("processing");
      await expect(practice).toHaveAttribute("data-state", "processing");
      await expect(action("Continue")).toHaveCount(0);
      await expect
        .poll(() =>
          page.evaluate(() => (window as any).micLevelListenerCount()),
        )
        .toBe(0);
    };
    /** Opens the round's writing area, as the user clicks into it. */
    const focusIn = async (label: string) => {
      await expect(action(label)).toBeFocused();
      await action(label).click();
      await expect(field).toBeFocused();
    };
    if (os === "windows") {
      // Once the window has moved up for the instruction, it stays still.
      await page.waitForFunction(
        () =>
          document.querySelector(".setup-app")!.getAnimations().length === 0,
      );
      const prompted = await field.boundingBox();
      await start();
      expect(await field.boundingBox()).toEqual(prompted);
      await expect(bars).toHaveCount(10);
      await page.evaluate(() =>
        (window as any).emitNative("mic-level", [0.8, 0.7, 0.9]),
      );
      await expect.poll(tallestBar).toBeGreaterThan(10);
      await notifyPractice("interrupted");
      await expect(practice).toContainText("Keep holding while you speak.");
      await expectCue("Hold", holdKey, "and read aloud.");
      await start();
      // A second tap keeps a Push to talk recording going.
      await notifyPractice("latched");
      await expectCue("Tap", holdKey, "to finish.");
      await expect(keys).toHaveAttribute("data-held", "false");
      await expect(keys).toHaveAttribute("data-live", "true");
      await notifyPractice("cancelled");
      await expect(action("Skip practice")).toBeEnabled();
      // Another of the user's shortcuts shows its own keys.
      await notifyPractice("listening", "", "", "hands_free");
      await expectCue("Press", ["Ctrl", "Space"], "again to finish.");
      await notifyPractice("cancelled");
      await notifyPractice("listening", "", "", "hands_free_2");
      await expectCue("Double-tap", ["Right Shift"], "again to finish.");
      await expect(taps).toHaveAttribute("data-made", "2");
      await notifyPractice("cancelled");
      await expectCue("Hold", holdKey, "and read aloud.");
      await page.evaluate(() =>
        (window as any).emitNative("talkmate-paused-changed", true),
      );
      await expect(action("Resume")).toBeVisible();
      await page.evaluate(() =>
        (window as any).emitNative("talkmate-paused-changed", false),
      );
      await start();
      await stop();
      await notifyPractice("empty");
      await expect(action("Skip practice")).toBeEnabled();
      await start();
      // An unrelated history update must not end practice.
      await page.evaluate(() =>
        (window as any).emitNative("history-update-payload", {
          action: "added",
          entry: { transcription_text: "unrelated", post_processed_text: null },
        }),
      );
      await expectCue("Release", holdKey, "to finish.");
      await stop();
      await notifyPractice(
        "result",
        "um can we meet on Monday no Tuesday",
        "Can we meet on Tuesday?",
      );
      await expect(practice).toContainText("Can we meet on Tuesday?");
      await expectLanded(["um", "Monday no"]);
      // One way on: no Try again, and Skip has gone.
      await expect(action("Try again")).toHaveCount(0);
      await expect(action("Skip practice")).toHaveCount(0);
      await notifyPractice("cancelled");
      await expect(practice).toContainText("Can we meet on Tuesday?");
      await expectLanded(["um", "Monday no"]);
      await action("Continue").click();
      await expect(flights).toHaveCount(0);
      await expect(heading).toHaveText("Write an email hands-free.");
      await expect(
        practice.getByRole("region", { name: "Gmail" }),
      ).toContainText(/To:\s*Jordan\s*Subject:\s*Re: Project proposal/);
      await expectRound("email");
      await expect(action("Click here to write your email")).toBeFocused();
      await action("Back").click();
      await expect(heading).toHaveText("Reply to Maya.");
      await expectRound("question");
      await focusIn("Click here to reply");
      await start();
      await stop();
      await notifyPractice("result", "um are you free", "Are you free?");
      await expectLanded(["um"]);
      // Dictating again replaces the result.
      await notifyPractice("listening");
      await expect(flights).toHaveCount(0);
      await expect(field).toContainText(/can we meet by the lake/);
      await stop();
      await notifyPractice("result", "can we talk", "Can we talk?");
      // Nothing removed: the text shows as it did, with no flights.
      await expect(practice).toContainText("Can we talk?");
      await expect(flights).toHaveCount(0);
      await action("Continue").click();
      await expectRound("email");
      await focusIn("Click here to write your email");
      // The email teaches the double-tap: two marks under the key.
      await expectCue("Double-tap", holdKey, "and read aloud.");
      await expect.poll(requiredDoubleTap).toBe("push_to_talk");
      await expect(taps).toHaveAttribute("data-made", "0");
      await notifyPractice("first_tap");
      await expect(taps).toHaveAttribute("data-made", "1");
      await expect(bars).toHaveCount(0);
      await expect(action("Continue")).toHaveCount(0);
      await expect(practice).toContainText("Tap twice quickly.");
      await expectCue("Double-tap", holdKey, "and read aloud.");
      await expect(taps).toHaveAttribute("data-made", "0");
      await expect(action("Continue")).toHaveCount(0);
      await notifyPractice("first_tap");
      await notifyPractice("listening");
      await notifyPractice("latched");
      await expectCue("Tap", holdKey, "to finish.");
      await expect(taps).toHaveAttribute("data-made", "2");
      await stop();
      await notifyPractice(
        "result",
        "hi Priya um thanks for your help cheers Kai",
        "Hi Priya,\n\nThanks for your help.\n\nCheers,\nKai",
      );
      await expect(practice).toContainText("Hi Priya,");
      await expect(practice).toContainText("Thanks for your help.");
      await expect(practice).toContainText(/Cheers,\s*Kai/);
      await expectLanded(["um"]);
      await action("Continue").click();
      await expect(heading).toHaveText("Make a shopping list.");
      await expect(
        practice.getByRole("region", { name: "Notion" }),
      ).toContainText("Shopping list");
      await expectRound("list");
      await expect.poll(requiredDoubleTap).toBeNull();
      await focusIn("Click here to start your list");
      await expectCue("Hold or double-tap", holdKey, "and read your list.");
      await expect(field).toContainText(/things I need from the store/i);
      await page.setViewportSize({ width: 1038, height: 547 });
      await start();
      await stop();
      await notifyPractice(
        "result",
        "for the trip socks shoes keys sunglasses and a hat",
        "For the trip:\n• Socks\n• Shoes\n• Keys\n• Sunglasses\n• A hat",
      );
      await expect(practice).toContainText("For the trip:");
      await expect(practice.getByRole("listitem")).toHaveText([
        "Socks",
        "Shoes",
        "Keys",
        "Sunglasses",
        "A hat",
      ]);
      await expectLanded(["and"]);
      await expect(action("Continue")).toBeInViewport({ ratio: 1 });
      await action("Continue").click();
    } else {
      // A native shortcut starts the same workflow without a button click.
      await page.emulateMedia({
        reducedMotion: os === "macos" ? "reduce" : "no-preference",
      });
      await notifyPractice("listening");
      await expect(practice).toHaveAttribute("data-state", "listening");
      await expect(bars).toHaveCount(10);
      await notifyPractice("processing");
      await expect(page.getByText("Cleaning up…")).toHaveCount(1);
      await notifyPractice(
        "result",
        "um can you make this you know friendlier",
        "Can you make this friendlier?",
      );
      await expect(practice).toContainText("Can you make this friendlier?");
      if (os === "macos") {
        // Reduced motion goes straight to the cleaned result.
        await expect(flights).toHaveCount(0);
      } else {
        await expectLanded(["um", "you know"]);
        // A smaller frame moves them to its own clearing.
        await page.setViewportSize({ width: 1038, height: 547 });
        await expectLanded(["um", "you know"]);
        // A new recording clears them.
        await notifyPractice("listening");
        await expect(flights).toHaveCount(0);
        await notifyPractice("processing");
        await notifyPractice(
          "result",
          "well basically honestly I think you know we should I mean ship it",
          "I think we should ship it.",
        );
        await expectLanded(["well basically honestly", "you know", "I mean"]);
        await notifyPractice("listening");
        await notifyPractice("processing");
        const long = "A longer dictation. ".repeat(40);
        await notifyPractice("result", long, long);
        await expect(practice).toContainText("A longer dictation.");
        await expect(action("Continue")).toBeInViewport({ ratio: 1 });
      }
      await action("Continue").click();
      await expect(heading).toHaveText("Write an email hands-free.");
      await focusIn("Click here to write your email");
      if (os === "macos") {
        await expectCue("Double-tap", holdKey, "and read aloud.");
        await expect.poll(requiredDoubleTap).toBe("push_to_talk");
        await notifyPractice("first_tap");
        await expect(bars).toHaveCount(0);
        await notifyPractice("cancelled");
        await expect(taps).toHaveAttribute("data-made", "0");
      } else {
        // A hold shortcut with a key cannot double-tap: the email uses the
        // Hands-free shortcut instead.
        await expectCue("Press", ["Ctrl", "Space"], "and read aloud.");
        await expect.poll(requiredDoubleTap).toBeNull();
        // A separate hands-free key cannot be held to dictate. A short
        // press of the other shortcut must not teach that gesture here.
        await page.evaluate(() => {
          const store = (window as any).useSettingsStore;
          const { settings } = store.getState();
          const { push_to_talk, hands_free_2 } = settings.bindings;
          store.setState({
            settings: { ...settings, bindings: { push_to_talk, hands_free_2 } },
          });
        });
        await expectCue("Double-tap", ["Right Shift"], "and read aloud.");
        await expect.poll(requiredDoubleTap).toBe("hands_free_2");
        await notifyPractice("interrupted");
        await expectCue("Double-tap", ["Right Shift"], "and read aloud.");
        await expect(practice.locator(".setup-tip")).toHaveText(
          "Tap twice quickly.",
        );
        await notifyPractice("first_tap");
        await notifyPractice("listening", "", "", "hands_free_2");
        await expectCue("Double-tap", ["Right Shift"], "again to finish.");
        await notifyPractice("cancelled");
      }
      // A mouse button set for Push to talk also teaches hands-free.
      await page.evaluate(() => {
        const store = (window as any).useSettingsStore;
        const { settings } = store.getState();
        store.setState({
          settings: {
            ...settings,
            bindings: {
              ...settings.bindings,
              push_to_talk: { id: "push_to_talk", current_binding: "mousex1" },
            },
          },
        });
      });
      await expectCue("Double-tap", ["Mousex1"], "and read aloud.");
      await expect.poll(requiredDoubleTap).toBe("push_to_talk");

      // A returning user may only have a hands-free binding.
      await page.evaluate(() => {
        const store = (window as any).useSettingsStore;
        const { settings } = store.getState();
        store.setState({
          settings: {
            ...settings,
            bindings: {
              hands_free: { id: "hands_free", current_binding: "ctrl+space" },
            },
          },
        });
      });
      await expectCue(
        "Press",
        os === "macos" ? ["⌃ Control", "Space"] : ["Ctrl", "Space"],
        "and read aloud.",
      );
      await expect.poll(requiredDoubleTap).toBeNull();
      await notifyPractice("listening", "", "", "hands_free");
      await expect(prompt).toContainText("again to finish.");
      await notifyPractice("cancelled");
      await action("Skip practice").click();
    }
    expect(await page.evaluate(() => (window as any).invoked)).not.toContain(
      "toggle_transcription",
    );
    // Practice finished or skipped ends setup: the app greets the user.
    await expect
      .poll(() => page.evaluate(() => (window as any).completedWith))
      .toBe(true);
    expect(
      await page.evaluate(() =>
        (window as any).invoked.includes("complete_talkmate_onboarding"),
      ),
    ).toBe(true);
    // First runs on Windows start with Windows, instead of asking.
    expect(
      await page.evaluate(() =>
        (window as any).invoked.includes("change_autostart_setting"),
      ),
    ).toBe(os === "windows");
    await page.evaluate(() => (window as any).closeWizard());
    await expectRound(null);

    // Opening setup at the download, as a returning user missing a model
    // is, finishes setup once the models are ready, without Practice.
    await expect(page.locator("[data-setup-assistant]")).toHaveCount(0);
    await page.evaluate(() => {
      const invoked = (window as any).invoked as string[];
      invoked.splice(0, invoked.length);
      (window as any).mountWizard(4);
    });
    await expect(
      page.getByRole("heading", { name: "AI models ready" }),
    ).toBeVisible();
    await expect
      .poll(() =>
        page.evaluate(() =>
          (window as any).invoked.includes("complete_talkmate_onboarding"),
        ),
      )
      .toBe(true);
    // Only a download: no greeting over Home.
    await expect
      .poll(() => page.evaluate(() => (window as any).completedWith))
      .toBe(false);
    await expect(field).toHaveCount(0);
    await page.evaluate(() => (window as any).closeWizard());
    await expect
      .poll(() => page.evaluate(() => (window as any).micLevelListenerCount()))
      .toBe(0);
    expect(resizeCommands).toEqual([]);
  });
}
