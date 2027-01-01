import { reactBoot } from "./reactBoot";
import { test, expect, type Page, type Locator } from "@playwright/test";

/** The prompt's button, once the update has downloaded. */
const ready = (dialog: Locator) =>
  dialog.getByRole("button", { name: "Update & restart" });

async function mountUpdater(
  page: Page,
  options: {
    available?: boolean;
    theme?: string;
    settings?: boolean;
    previewCode?: string;
    downloadFailures?: number;
    installError?: string;
    checkError?: string;
    /** The version a previous "Update & restart" was meant to start. */
    pendingUpdate?: string;
    /** Whether the update feed marks the version urgent. */
    urgent?: boolean;
    /** A dictation is being recorded. */
    recording?: boolean;
  } = {},
) {
  await page.addInitScript(
    ({
      available,
      theme,
      downloadFailures,
      installError,
      checkError,
      pendingUpdate,
      urgent,
      recording,
    }) => {
      if (pendingUpdate) {
        localStorage.setItem("talkmate.pendingUpdate", pendingUpdate);
      }
      const callbacks = new Map<number, (event: unknown) => void>();
      let nextId = 0;
      const updates = new Map<number, string>();
      const state = {
        available,
        held: null as string | null,
        stagedCodes: [] as (string | null)[],
        version: "1.0.12",
        urgent,
        recording,
        calls: [] as string[],
        manualCheck: () => {},
        dailyCheck: () => {},
        finishCheck: undefined as undefined | (() => void),
        delayCheck: false,
        downloadFailures,
        checkError,
        installError,
        delayDownload: false,
        finishDownload: undefined as undefined | (() => void),
        stageError: null as null | { kind: string; message: string },
      };
      Object.assign(window, {
        updaterTest: state,
        __TAURI_OS_PLUGIN_INTERNALS__: { platform: "macos", arch: "aarch64" },
        __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
        __TAURI_INTERNALS__: {
          transformCallback: (callback: (event: unknown) => void) => {
            callbacks.set(++nextId, callback);
            return nextId;
          },
          invoke: async (command: string, args: any) => {
            state.calls.push(command);
            if (command === "get_app_settings") return { app_language: "en" };
            if (command === "plugin:app|version") return "1.0.11";
            if (command === "plugin:event|listen") {
              if (args.event === "check-for-updates-automatically") {
                state.dailyCheck = () => callbacks.get(args.handler)?.({});
              }
              if (args.event === "check-for-updates") {
                state.manualCheck = () => callbacks.get(args.handler)?.({});
              }
              return args.handler;
            }
            if (command === "plugin:event|unlisten") {
              callbacks.delete(args.eventId);
            }
            if (command === "plugin:updater|check") {
              if (state.delayCheck) {
                await new Promise<void>((resolve) => {
                  state.finishCheck = resolve;
                });
              }
              if (state.checkError) throw state.checkError;
              if (!state.available) return null;
              const rid = ++nextId;
              updates.set(rid, state.version);
              return {
                rid,
                currentVersion: "1.0.11",
                version: state.version,
                rawJson: state.urgent ? { urgent: true } : {},
              };
            }
            if (command === "plugin:resources|close") updates.delete(args.rid);
            if (command === "is_recording") return state.recording;
            // The backend downloads and keeps the update, then installs it.
            if (command === "stage_update") {
              const version = updates.get(args.rid);
              if (!version) throw new Error("Unknown update resource");
              state.stagedCodes.push(args.previewCode);
              if (state.stageError) throw state.stageError;
              if (state.delayDownload) {
                await new Promise<void>((resolve) => {
                  state.finishDownload = resolve;
                });
              }
              if (state.downloadFailures > 0) {
                state.downloadFailures--;
                throw { kind: "download", message: "network connection lost" };
              }
              // It keeps one download: the newest.
              state.held = version;
            }
            if (command === "discard_update" && state.held === args.version)
              state.held = null;
            if (command === "restart_to_update") {
              if (state.held !== args.version)
                throw `TalkMate ${args.version} is not downloaded`;
              if (state.installError) throw state.installError;
            }
            return null;
          },
        },
      });
      document.addEventListener("DOMContentLoaded", () => {
        document.documentElement.dataset.theme = theme;
      });
    },
    {
      available: options.available ?? false,
      theme: options.theme ?? "dark",
      downloadFailures: options.downloadFailures ?? 0,
      installError: options.installError ?? "",
      checkError: options.checkError ?? "",
      pendingUpdate: options.pendingUpdate ?? "",
      urgent: options.urgent ?? false,
      recording: options.recording ?? false,
    },
  );
  await page.route("**/updates-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html><body><button id="previous">Check for updates</button><div id="root"></div><script type="module">
      ${reactBoot}
      const { useSettingsStore } = await import('/src/stores/settingsStore.ts');
      useSettingsStore.setState({ isLoading: false, settings: { update_checks_enabled: true, app_language: 'en', preview_code: ${JSON.stringify(options.previewCode ?? null)} } });
      window.setUpdateChecksEnabled = enabled => useSettingsStore.setState(state => ({ settings: { ...state.settings, update_checks_enabled: enabled } }));
      window.setPreviewCode = code => useSettingsStore.setState(state => ({ settings: { ...state.settings, preview_code: code } }));
      const { default: UpdateNotifier } = await import('/src/components/update-checker/UpdateNotifier.tsx');
      const { AppToaster } = await import('/src/components/AppToaster.tsx');
      document.getElementById('previous').focus();
      document.getElementById('previous').onclick = () => window.updaterTest.manualCheck();
      const children = [React.createElement(UpdateNotifier, { key: 'updater' }), React.createElement(AppToaster, { key: 'toaster' })];
      if (${options.settings ?? false}) {
        const { SettingsModal } = await import('/src/components/settings/SettingsModal.tsx');
        children.push(React.createElement(SettingsModal, { key: 'settings', category: 'about', onCategoryChange: () => {}, onClose: () => {} }));
      }
      ReactDOM.createRoot(document.getElementById('root')).render(React.createElement('div', { style: { height: '90vh' } }, children));
    </script></body></html>`,
    }),
  );
  await page.goto("/updates-test");
  await expect.poll(() => checks(page)).toBe(1);
}

test("Settings update button checks by hand only with automatic updates off, and always offers a ready update", async ({
  page,
}) => {
  await mountUpdater(page, { settings: true });
  await expect(
    page.getByText("TalkMate v1.0.11", { exact: true }),
  ).toBeVisible();
  // With automatic updates on there is nothing to check by hand.
  const check = page.getByRole("button", {
    name: /^(Check for updates|Checking|Up to date|Preparing)/,
  });
  const inSettings = page
    .getByRole("dialog")
    .filter({ hasText: "TalkMate v1.0.11" });
  await expect(inSettings.locator(check)).toHaveCount(0);
  await page.evaluate(() => (window as any).setUpdateChecksEnabled(false));
  // The check at launch found nothing newer. Checking again shows no dialog.
  const upToDate = page.getByRole("button", {
    name: "Up to date",
    exact: true,
  });
  await upToDate.click();
  await expect(upToDate).toBeVisible();
  await expect(page.getByRole("dialog", { name: "Up to date" })).toHaveCount(0);

  await page.evaluate(() => ((window as any).updaterTest.available = true));
  await upToDate.click();
  const dialog = page.getByRole("dialog", { name: "Update available" });
  await dialog.getByRole("button", { name: "Not now", exact: true }).click();
  const ready = page.getByRole("button", {
    name: "TalkMate 1.0.12 is ready to install.",
    exact: true,
  });
  await ready.click();
  await expect(dialog).toBeVisible();
  await page.keyboard.press("Escape");

  // With automatic updates on a ready update is still offered.
  await page.evaluate(() => (window as any).setUpdateChecksEnabled(true));
  await ready.click();
  await expect(dialog).toBeVisible();
});

test("an update found in the background shows its button only once it is ready", async ({
  page,
}) => {
  await mountUpdater(page, { settings: true });
  // Every label the button has had, so a moment of another one is caught.
  await page.evaluate(() => {
    const seen = new Set<string>();
    (window as any).updateLabels = seen;
    new MutationObserver(() => {
      for (const button of document.querySelectorAll("button[data-tip]"))
        seen.add(button.getAttribute("data-tip")!);
    }).observe(document.body, { childList: true, subtree: true });
    (window as any).updaterTest.available = true;
    (window as any).updaterTest.delayDownload = true;
    (window as any).updaterTest.dailyCheck();
  });
  await expect
    .poll(() =>
      page.evaluate(() => typeof (window as any).updaterTest.finishDownload),
    )
    .toBe("function");
  await page.evaluate(() => (window as any).updaterTest.finishDownload());
  await expect(
    page.getByRole("button", { name: "TalkMate 1.0.12 is ready to install." }),
  ).toBeVisible();
  const labels: string[] = await page.evaluate(() => [
    ...(window as any).updateLabels,
  ]);
  expect(
    labels.filter((label) => /check|prepar|up to date/i.test(label)),
  ).toEqual([]);
});

test(
  "five clicks on the sidebar version reveal the preview code",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountUpdater(page, { settings: true });
    await page
      .getByRole("button", { name: "About TalkMate v1.0.11", exact: true })
      .click();
    await expect(page.getByText("Preview code")).toHaveCount(0);
    await page
      .getByText("TalkMate v1.0.11", { exact: true })
      .click({ clickCount: 5 });
    await expect(page.getByText("Preview code")).toBeVisible();
  },
);

test(
  "automatic update downloads quietly, then installs only on request",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountUpdater(page, { available: true });
    const dialog = page.getByRole("dialog", { name: "Update available" });
    await expect(dialog).toBeVisible();
    // Measure once the panel has settled from its opening animation.
    await dialog.evaluate((el) =>
      Promise.all(el.getAnimations().map((animation) => animation.finished)),
    );
    const box = (await dialog.boundingBox())!;
    const viewport = page.viewportSize()!;
    expect(Math.abs(box.x + box.width / 2 - viewport.width / 2)).toBeLessThan(
      1,
    );
    expect(Math.abs(box.y + box.height / 2 - viewport.height / 2)).toBeLessThan(
      1,
    );
    await expect(ready(dialog)).toBeVisible();
    // It names no version, and a stray Enter installs nothing.
    await expect(dialog).not.toContainText("1.0.12");
    await page.keyboard.press("Enter");
    const beforeInstall = await page.evaluate(
      () => (window as any).updaterTest.calls,
    );
    expect(beforeInstall).toContain("stage_update");
    expect(beforeInstall).not.toContain("restart_to_update");
    await expect(page.locator("[data-slot=toast]")).toHaveCount(0);
    await page.keyboard.press("Tab");
    await expect(dialog.getByRole("button", { name: "Not now" })).toBeFocused();
    await page.keyboard.press("Shift+Tab");
    await expect(
      dialog.getByRole("button", { name: "Update & restart", exact: true }),
    ).toBeFocused();
    await page.keyboard.press("Tab");
    await expect(dialog.getByRole("button", { name: "Not now" })).toBeFocused();
    await dialog
      .getByRole("button", { name: "Update & restart", exact: true })
      .click();
    await expect(dialog).toHaveCount(0);
    await expect
      .poll(() => page.evaluate(() => (window as any).updaterTest.calls))
      .toContain("restart_to_update");
    const calls: string[] = await page.evaluate(
      () => (window as any).updaterTest.calls,
    );
    expect(calls.filter((call) => call === "stage_update")).toHaveLength(1);
    expect(calls.filter((call) => call === "restart_to_update")).toHaveLength(
      1,
    );
    expect(calls.indexOf("stage_update")).toBeLessThan(
      calls.indexOf("restart_to_update"),
    );
    // The backend holds the download: the plugin's own install is not used.
    expect(calls.join()).not.toContain("plugin:updater|download");
    expect(calls.join()).not.toContain("plugin:updater|install");
    expect(
      await page.evaluate(() => localStorage.getItem("talkmate.pendingUpdate")),
    ).toBe("1.0.12");
  },
);

test(
  "manual check shows up to date, keeps focus inside and restores it on dismiss",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountUpdater(page);
    await expect(page.getByRole("dialog")).toHaveCount(0);
    const trigger = page.getByRole("button", { name: "Check for updates" });
    await trigger.focus();
    await trigger.press("Enter");
    const dialog = page.getByRole("dialog", {
      name: "Up to date",
      exact: true,
    });
    await expect(dialog).toBeVisible();
    await expect(
      dialog.getByText("TalkMate 1.0.11 is the latest version."),
    ).toBeVisible();
    await page.keyboard.press("Tab");
    await expect(
      dialog.getByRole("button", { name: "OK", exact: true }),
    ).toBeFocused();
    await page.keyboard.press("Tab");
    await expect(
      dialog.getByRole("button", { name: "OK", exact: true }),
    ).toBeFocused();
    await page.keyboard.press("Escape");
    await expect(dialog).toHaveCount(0);
    await expect(
      page.getByRole("button", { name: "Check for updates" }),
    ).toBeFocused();
  },
);

test("closing a pending manual check keeps its result dismissed", async ({
  page,
}) => {
  await mountUpdater(page);
  await page.evaluate(() => {
    (window as any).updaterTest.delayCheck = true;
  });
  await page.getByRole("button", { name: "Check for updates" }).click();
  await expect(page.getByRole("dialog")).toBeVisible();
  await page.keyboard.press("Escape");
  await page.evaluate(() => {
    (window as any).updaterTest.available = true;
    (window as any).updaterTest.finishCheck();
  });
  await expect(page.getByRole("dialog")).toHaveCount(0);
  // A later explicit check can still show that update.
  await page.evaluate(() => {
    (window as any).updaterTest.delayCheck = false;
  });
  await page.getByRole("button", { name: "Check for updates" }).click();
  await expect(
    page.getByRole("dialog", { name: "Update available" }),
  ).toBeVisible();
  await page.getByRole("button", { name: "Not now", exact: true }).click();
  await expect(page.getByRole("dialog")).toHaveCount(0);
  expect(
    await page.evaluate(() => (window as any).updaterTest.calls),
  ).not.toContain("plugin:updater|download_and_install");
});

test("daily checks are silent when current, discover updates, and respect the setting", async ({
  page,
}) => {
  await mountUpdater(page);
  await page.evaluate(() => (window as any).updaterTest.dailyCheck());
  await expect.poll(() => checks(page)).toBe(2);
  await expect(page.getByRole("dialog")).toHaveCount(0);
  await page.evaluate(() => {
    (window as any).updaterTest.available = true;
    (window as any).updaterTest.dailyCheck();
  });
  await expect(
    page.getByRole("dialog", { name: "Update available" }),
  ).toBeVisible();
  await page.getByRole("button", { name: "Not now", exact: true }).click();
  await page.evaluate(() => (window as any).setUpdateChecksEnabled(false));
  await expect
    .poll(() =>
      page.evaluate(
        () =>
          (window as any).updaterTest.calls.filter(
            (call: string) => call === "plugin:event|unlisten",
          ).length,
      ),
    )
    .toBe(1);
  await page.evaluate(() => (window as any).updaterTest.dailyCheck());
  expect(await checks(page)).toBe(3);
  await expect(page.getByRole("dialog")).toHaveCount(0);
  // Off, a check by hand still runs and shows what it found.
  await page.getByRole("button", { name: "Check for updates" }).click();
  await expect(
    page.getByRole("dialog", { name: "Update available" }),
  ).toBeVisible();
});

test("daily checks cannot overlap a manual check", async ({ page }) => {
  await mountUpdater(page);
  await page.evaluate(() => {
    (window as any).updaterTest.delayCheck = true;
  });
  await page.getByRole("button", { name: "Check for updates" }).click();
  await expect(page.getByRole("dialog")).toBeVisible();
  await page.evaluate(() => (window as any).updaterTest.dailyCheck());
  expect(await checks(page)).toBe(2);
  await page.evaluate(() => (window as any).updaterTest.finishCheck());
  await expect(
    page.getByRole("dialog", { name: "Up to date", exact: true }),
  ).toBeVisible();
});

test(
  "failed manual check offers a retry; failed automatic checks stay silent",
  { tag: "@webkit" },
  async ({ page }) => {
    // Not a transport error, so retryDownload gives up at once (no backoff).
    await mountUpdater(page, { checkError: "Could not fetch a valid release" });
    // The launch check has already failed by now (mountUpdater waited for it).
    await expect(page.getByRole("dialog")).toHaveCount(0);
    await page.getByRole("button", { name: "Check for updates" }).click();
    const failed = page.getByRole("dialog", {
      name: "Couldn't check for updates",
      exact: true,
    });
    await expect(failed).toBeVisible();
    await page.evaluate(() => {
      (window as any).updaterTest.checkError = "";
    });
    const retry = failed.getByRole("button", {
      name: "Try again",
      exact: true,
    });
    await retry.focus();
    await retry.press("Enter");
    const upToDate = page.getByRole("dialog", {
      name: "Up to date",
      exact: true,
    });
    await expect(upToDate).toBeVisible();
    // The retry button unmounted under the keyboard; the dialog keeps focus.
    await page.keyboard.press("Escape");
    await expect(upToDate).toHaveCount(0);
  },
);

test("temporary update download failure retries without installing twice", async ({
  page,
}) => {
  await mountUpdater(page, { available: true, downloadFailures: 1 });
  await page
    .getByRole("button", { name: "Update & restart", exact: true })
    .click();
  await expect
    .poll(() => page.evaluate(() => (window as any).updaterTest.calls))
    .toContain("restart_to_update");
  const calls: string[] = await page.evaluate(
    () => (window as any).updaterTest.calls,
  );
  expect(calls.filter((call) => call === "stage_update")).toHaveLength(2);
  expect(calls.filter((call) => call === "restart_to_update")).toHaveLength(1);
  expect(calls).not.toContain("plugin:updater|download_and_install");
});

test("failed installation says so, keeps running and offers the download again", async ({
  page,
}) => {
  await mountUpdater(page, {
    available: true,
    installError: "installation timed out",
  });
  await page
    .getByRole("button", { name: "Update & restart", exact: true })
    .click();
  // The dialog comes back saying so, with the same download ready to retry.
  const failed = page.getByRole("dialog", {
    name: "Couldn't install the update",
    exact: true,
  });
  await expect(failed).toBeVisible();
  const calls: string[] = await page.evaluate(
    () => (window as any).updaterTest.calls,
  );
  expect(calls.filter((call) => call === "stage_update")).toHaveLength(1);
  expect(calls.filter((call) => call === "restart_to_update")).toHaveLength(1);
  // The download is kept for another try.
  expect(calls).not.toContain("discard_update");
  // E.g. a cancelled Linux password prompt: trying again needs no new check.
  await page.evaluate(() => {
    (window as any).updaterTest.installError = "";
  });
  await failed
    .getByRole("button", { name: "Update & restart", exact: true })
    .click();
  await expect
    .poll(() =>
      page.evaluate(
        () =>
          (window as any).updaterTest.calls.filter(
            (call: string) => call === "restart_to_update",
          ).length,
      ),
    )
    .toBe(2);
  const retried: string[] = await page.evaluate(
    () => (window as any).updaterTest.calls,
  );
  expect(retried.filter((call) => call === "stage_update")).toHaveLength(1);
  expect(retried.filter((call) => call === "restart_to_update")).toHaveLength(
    2,
  );
  expect(
    retried.filter((call) => call === "plugin:updater|check"),
  ).toHaveLength(1);
});

test("manual check shows the download, then the ready update", async ({
  page,
}) => {
  await mountUpdater(page);
  await page.evaluate(() => {
    const state = (window as any).updaterTest;
    state.available = true;
    state.delayDownload = true;
  });
  await page.getByRole("button", { name: "Check for updates" }).click();
  const dialog = page.getByRole("dialog", { name: "Update available" });
  await expect(dialog.getByText("Preparing...")).toBeVisible();
  await page.evaluate(() => (window as any).updaterTest.finishDownload());
  await expect(ready(dialog)).toBeVisible();
});

for (const timing of ["before Later", "after Later", "before download ends"]) {
  test(`Later keeps a tray download quiet with a background check ${timing}`, async ({
    page,
  }) => {
    await mountUpdater(page);
    await page.evaluate(() => {
      const state = (window as any).updaterTest;
      state.available = true;
      state.delayDownload = true;
      state.manualCheck();
    });
    const dialog = page.getByRole("dialog");
    await expect(dialog.getByRole("button", { name: "Later" })).toBeVisible();
    const delayCheck = async () => {
      await page.evaluate(
        () => ((window as any).updaterTest.delayCheck = true),
      );
      await scheduledCheck(page);
    };
    if (timing === "before Later") await delayCheck();
    await dialog.getByRole("button", { name: "Later" }).click();
    await expect(dialog).toHaveCount(0);
    // A background check during the download is not a request to reopen it.
    if (timing === "after Later") await delayCheck();
    if (timing === "before download ends") await scheduledCheck(page);
    await page.evaluate(() => (window as any).updaterTest.finishDownload());
    await expect
      .poll(() => page.evaluate(() => (window as any).updaterTest.held))
      .toBe("1.0.12");
    await page.evaluate(() => {
      const state = (window as any).updaterTest;
      state.delayCheck = false;
      state.finishCheck?.();
    });
    await expect
      .poll(() =>
        page.evaluate(
          () =>
            (window as any).updaterTest.calls.filter(
              (call: string) => call === "plugin:resources|close",
            ).length,
        ),
      )
      .toBe(2);
    expect(
      await page.evaluate(() => (window as any).updaterTest.calls),
    ).not.toContain("is_recording");
    await expect(dialog).toHaveCount(0);
    await page.getByRole("button", { name: "Check for updates" }).click();
    await expect(ready(dialog)).toBeVisible();
  });
}

for (const phase of ["check", "download"]) {
  test(`changing preview during a manual ${phase} respects automatic updates being off`, async ({
    page,
  }) => {
    await mountUpdater(page, { previewCode: "old" });
    await page.evaluate(() => (window as any).setUpdateChecksEnabled(false));
    await expect
      .poll(() => page.evaluate(() => (window as any).updaterTest.calls))
      .toContain("plugin:event|unlisten");
    await page.evaluate((phase) => {
      const state = (window as any).updaterTest;
      state.available = true;
      state.delayDownload = phase === "download";
      state.delayCheck = phase === "check";
      state.manualCheck();
    }, phase);
    await expect(page.getByRole("dialog")).toContainText(
      phase === "download" ? "Preparing" : "Checking",
    );
    await page.evaluate(() => (window as any).setPreviewCode(null));
    await page.evaluate(() => {
      const state = (window as any).updaterTest;
      state.delayCheck = state.delayDownload = false;
      (state.finishCheck ?? state.finishDownload)();
    });
    await expect(page.getByRole("dialog")).toHaveCount(0);
    expect(await checks(page)).toBe(2);
    expect(
      await page.evaluate(() => (window as any).updaterTest.held),
    ).toBeNull();
  });
}

for (const during of [true, false]) {
  test(`leaving preview ${during ? "during" : "after"} a download drops it and gets the regular release`, async ({
    page,
  }) => {
    await mountUpdater(page, { previewCode: "tester" });
    await page.evaluate((during) => {
      const state = (window as any).updaterTest;
      state.available = true;
      state.delayDownload = during;
      state.dailyCheck();
    }, during);
    const prompt = page.getByRole("dialog");
    if (during) {
      await expect
        .poll(() => page.evaluate(() => (window as any).updaterTest.calls))
        .toContain("stage_update");
    } else {
      await expect(prompt).toBeVisible();
    }
    await page.evaluate(() => {
      const state = (window as any).updaterTest;
      state.version = "1.0.13";
      state.delayDownload = false;
      (window as any).setPreviewCode(null);
    });
    await expect.poll(() => checks(page)).toBeGreaterThanOrEqual(3);
    if (during)
      await page.evaluate(() => (window as any).updaterTest.finishDownload());
    await expect
      .poll(() => page.evaluate(() => (window as any).updaterTest.held))
      .toBe("1.0.13");
    const state = await page.evaluate(() => (window as any).updaterTest);
    expect(state.stagedCodes).toEqual(["tester", null]);
    expect(state.calls).toContain("discard_update");
    await expect(prompt).toBeVisible();
  });
}

test("failed download offers a retry when watched and stays silent otherwise", async ({
  page,
}) => {
  await mountUpdater(page);
  // Not a transport error, so retryDownload gives up at once (no backoff).
  await page.evaluate(() => {
    const state = (window as any).updaterTest;
    state.available = true;
    state.stageError = { kind: "download", message: "404 Not Found" };
    state.dailyCheck();
  });
  await expect
    .poll(() =>
      page.evaluate(
        () =>
          (window as any).updaterTest.calls.filter(
            (call: string) => call === "stage_update",
          ).length,
      ),
    )
    .toBe(1);
  await expect(page.getByRole("dialog")).toHaveCount(0);
  await page.getByRole("button", { name: "Check for updates" }).click();
  const failed = page.getByRole("dialog", {
    name: "Couldn't install the update",
    exact: true,
  });
  await expect(failed).toBeVisible();
  await expect(
    failed.getByRole("button", { name: "Try again", exact: true }),
  ).toBeVisible();
});

test("an update the last restart did not install is reported once", async ({
  page,
}) => {
  await mountUpdater(page, { pendingUpdate: "1.0.12" });
  await expect(
    page.locator("[data-slot=toast]", {
      hasText: "Couldn't install the update",
    }),
  ).toBeVisible();
  expect(
    await page.evaluate(() => localStorage.getItem("talkmate.pendingUpdate")),
  ).toBeNull();
});

test("a failed installer is reported on an automatic check and never retried", async ({
  page,
}) => {
  await mountUpdater(page);
  await page.evaluate(() => {
    const state = (window as any).updaterTest;
    state.available = true;
    // Looks like a transport error, which a download would retry.
    state.stageError = { kind: "install", message: "operation timed out" };
    state.dailyCheck();
  });
  await expect(
    page.locator("[data-slot=toast]", {
      hasText: "Couldn't install the update",
    }),
  ).toBeVisible();
  await expect(page.getByRole("dialog")).toHaveCount(0);
  expect(
    (await page.evaluate(() => (window as any).updaterTest.calls)).filter(
      (call: string) => call === "stage_update",
    ),
  ).toHaveLength(1);
});

/** Counts the update checks made so far. */
const checks = (page: Page) =>
  page.evaluate(
    () =>
      (window as any).updaterTest.calls.filter(
        (call: string) => call === "plugin:updater|check",
      ).length,
  );

/** Runs a scheduled check and waits for it to finish. */
async function scheduledCheck(page: Page) {
  const before = await checks(page);
  await page.evaluate(() => (window as any).updaterTest.dailyCheck());
  await expect.poll(() => checks(page)).toBe(before + 1);
}

/** Moves the saved "Not now" back by `days`. */
const ageSnooze = (page: Page, days: number) =>
  page.evaluate((days) => {
    const saved = JSON.parse(localStorage.getItem("talkmate.updateSnooze")!);
    saved.at -= days * 24 * 60 * 60 * 1000;
    localStorage.setItem("talkmate.updateSnooze", JSON.stringify(saved));
  }, days);

for (const urgent of [false, true]) {
  test(`Not now hides ${urgent ? "an urgent" : "an"} update for ${urgent ? "a day" : "a week"}, and a newer version asks at once`, async ({
    page,
  }) => {
    await mountUpdater(page, { available: true, urgent });
    const prompt = page.getByRole("dialog", { name: "Update available" });
    await prompt.getByRole("button", { name: "Not now", exact: true }).click();
    await expect(prompt).toHaveCount(0);
    expect(
      await page.evaluate(() =>
        JSON.parse(localStorage.getItem("talkmate.updateSnooze")!),
      ),
    ).toMatchObject({ version: "1.0.12" });

    // Later checks find the same version and stay quiet.
    await scheduledCheck(page);
    await ageSnooze(page, urgent ? 0.9 : 6.9);
    await scheduledCheck(page);
    await expect(prompt).toHaveCount(0);
    await ageSnooze(page, 0.2);
    await scheduledCheck(page);
    await expect(prompt).toBeVisible();

    // Closing it with Escape is "Not now" too. A newer version asks again.
    await page.keyboard.press("Escape");
    await scheduledCheck(page);
    await expect(prompt).toHaveCount(0);
    await page.evaluate(() => {
      (window as any).updaterTest.version = "1.0.13";
    });
    await scheduledCheck(page);
    await expect(prompt).toBeVisible();
    // The newer download is the one kept, and none was dropped for it.
    const state = await page.evaluate(() => (window as any).updaterTest);
    expect(state.held).toBe("1.0.13");
    expect(state.calls).not.toContain("discard_update");
    // The downloaded update was never installed on the way.
    expect(
      await page.evaluate(() => (window as any).updaterTest.calls),
    ).not.toContain("restart_to_update");
  });
}

test("the prompt waits for a dictation to end, but a manual check shows at once", async ({
  page,
}) => {
  await page.clock.install();
  await mountUpdater(page, { available: true, recording: true });
  const prompt = page.getByRole("dialog", { name: "Update available" });
  await expect
    .poll(() => page.evaluate(() => (window as any).updaterTest.calls))
    .toContain("is_recording");
  await expect(prompt).toHaveCount(0);
  await page.evaluate(() => {
    (window as any).updaterTest.recording = false;
  });
  await page.clock.fastForward(5000);
  await expect(prompt).toBeVisible();
  await prompt.getByRole("button", { name: "Not now", exact: true }).click();

  // Asked for, it shows whatever else is going on, "Not now" or not.
  await page.evaluate(() => {
    (window as any).updaterTest.recording = true;
  });
  await page.getByRole("button", { name: "Check for updates" }).click();
  await expect(prompt).toBeVisible();
});

test("an older prompt waiting for dictation cannot reopen a dismissed download", async ({
  page,
}) => {
  await page.clock.install();
  await mountUpdater(page, { available: true, recording: true });
  await expect
    .poll(() => page.evaluate(() => (window as any).updaterTest.calls))
    .toContain("is_recording");
  await page.evaluate(() => {
    const state = (window as any).updaterTest;
    state.version = "1.0.13";
    state.delayDownload = true;
    state.manualCheck();
  });
  const dialog = page.getByRole("dialog");
  await dialog.getByRole("button", { name: "Later" }).click();
  await expect(dialog).toHaveCount(0);
  await page.evaluate(() => (window as any).updaterTest.finishDownload());
  await expect
    .poll(() => page.evaluate(() => (window as any).updaterTest.held))
    .toBe("1.0.13");
  await page.evaluate(() => ((window as any).updaterTest.recording = false));
  await page.clock.fastForward(5000);
  await expect(dialog).toHaveCount(0);
  await page.getByRole("button", { name: "Check for updates" }).click();
  await expect(ready(dialog)).toBeVisible();
});

test("the prompt never covers another dialog", async ({ page }) => {
  await mountUpdater(page, { settings: true });
  await page.evaluate(() => {
    (window as any).updaterTest.available = true;
  });
  await scheduledCheck(page);
  await expect
    .poll(() => page.evaluate(() => (window as any).updaterTest.calls))
    .toContain("stage_update");
  const prompt = page.getByRole("dialog", { name: "Update available" });
  await expect(
    page.getByRole("button", {
      name: "TalkMate 1.0.12 is ready to install.",
      exact: true,
    }),
  ).toBeVisible();
  await expect(prompt).toHaveCount(0);
});

for (const theme of ["light", "dark"]) {
  test(
    `${theme}: the prompt is the Hillside picture, one centred line and two answers`,
    { tag: "@webkit" },
    async ({ page }) => {
      await page.emulateMedia({ reducedMotion: "reduce" });
      await mountUpdater(page, { available: true, theme });
      const prompt = page.getByRole("dialog", { name: "Update available" });
      await expect(prompt).toBeVisible();
      const box = (await prompt.boundingBox())!;
      expect(box.width).toBe(440);
      // The picture runs edge to edge at the top, with nothing drawn over it.
      const picture = prompt.locator("[aria-hidden=true]").first();
      await expect(picture).toHaveCSS("background-image", /meadow-welcome/);
      const pictureBox = (await picture.boundingBox())!;
      expect(pictureBox.width).toBeGreaterThan(box.width - 3);
      expect(Math.abs(pictureBox.y - box.y)).toBeLessThan(2);
      await expect(picture.locator("*")).toHaveCount(0);
      // The words are centred, and the buttons are a quiet one then the main one.
      const heading = prompt.getByRole("heading", { name: "Update available" });
      await expect(heading).toHaveCSS("text-align", "center");
      const buttons = prompt.getByRole("button");
      await expect(buttons).toHaveText(["Not now", "Update & restart"]);
      const [quiet, main] = [buttons.nth(0), buttons.nth(1)];
      await expect(quiet).toHaveCSS("background-color", "rgba(0, 0, 0, 0)");
      await expect(main).not.toHaveCSS("background-color", "rgba(0, 0, 0, 0)");
      const quietBox = (await quiet.boundingBox())!;
      const mainBox = (await main.boundingBox())!;
      const middle = (quietBox.x + mainBox.x + mainBox.width) / 2;
      expect(Math.abs(middle - (box.x + box.width / 2))).toBeLessThan(1.5);
    },
  );
}

test("a check by hand during an automatic download ends at the ready prompt", async ({
  page,
}) => {
  await mountUpdater(page);
  await page.evaluate(() => {
    const state = (window as any).updaterTest;
    state.available = true;
    state.delayDownload = true;
    state.dailyCheck();
  });
  await expect
    .poll(() => page.evaluate(() => (window as any).updaterTest.calls))
    .toContain("stage_update");
  await page.getByRole("button", { name: "Check for updates" }).click();
  const dialog = page.getByRole("dialog", { name: "Update available" });
  await expect(dialog.getByText("Preparing...")).toBeVisible();
  await page.evaluate(() => (window as any).updaterTest.finishDownload());
  await expect(ready(dialog)).toBeVisible();
});

test("a check by hand during an automatic check shows checking, then the result", async ({
  page,
}) => {
  await mountUpdater(page);
  await page.evaluate(() => {
    const state = (window as any).updaterTest;
    state.delayCheck = true;
    state.dailyCheck();
  });
  await expect.poll(() => checks(page)).toBe(2);
  await page.getByRole("button", { name: "Check for updates" }).click();
  await expect(page.getByRole("dialog")).toContainText("Checking");
  await page.evaluate(() => {
    const state = (window as any).updaterTest;
    state.delayCheck = false;
    state.finishCheck();
  });
  await expect(page.getByRole("dialog", { name: "Up to date" })).toBeVisible();
  expect(await checks(page)).toBe(3);
});
