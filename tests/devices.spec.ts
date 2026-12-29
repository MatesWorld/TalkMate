import { test, expect, type Page } from "@playwright/test";

/** Mounts Settings → Devices, with network sync's commands stood in for
    (src-tauri/src/commands/network_sync.rs). `window.devicesTest.calls`
    records what the screen asked for. */
async function mountDevices(page: Page) {
  await page.addInitScript(() => {
    const callbacks = new Map<number, (event: unknown) => void>();
    const listeners = new Map<string, number[]>();
    let nextId = 0;
    const status = {
      enabled: false,
      listening: false,
      problem: null as string | null,
      name: "Studio Mac",
      addresses: [] as string[],
      kinds: ["shortcut", "vocabulary", "note", "dictation"],
      devices: [] as unknown[],
      pairing: false,
      pairing_digits: false,
    };
    const calls: [string, unknown][] = [];
    const emit = () =>
      listeners.get("network-sync-status")?.forEach((handler) =>
        callbacks.get(handler)?.({
          event: "network-sync-status",
          payload: structuredClone(status),
        }),
      );
    const handle = (command: string, args: any): unknown => {
      switch (command) {
        case "get_network_sync":
          return structuredClone(status);
        case "set_network_access":
          status.enabled = args.on;
          status.listening = args.on;
          status.addresses = args.on ? ["192.168.1.7:47821"] : [];
          break;
        case "set_network_sync_kind":
          status.kinds = args.on
            ? [...status.kinds, args.kind]
            : status.kinds.filter((kind) => kind !== args.kind);
          break;
        case "find_sync_computers":
          return [{ id: "desk", name: "Desk PC", system: "Windows" }];
        case "create_sync_code":
          status.pairing = true;
          status.pairing_digits = true;
          emit();
          return {
            code: "482913",
            link: "talkmate://sync?v=1&code=x",
            expires_in: 120,
          };
        case "cancel_sync_code":
          status.pairing = false;
          status.pairing_digits = false;
          break;
        case "pair_sync_computer":
          if (args.code === "000000")
            throw { problem: "wrong_code", message: "wrong code" };
          status.devices = [
            {
              id: "desk",
              name: "Desk PC",
              system: "Windows",
              kind: "computer",
              state: "waiting",
              last_synced: null,
            },
          ];
          emit();
          return "Desk PC";
        case "remove_sync_device":
          status.devices = status.devices.filter(
            (device: any) => device.id !== args.id,
          );
          break;
        default:
          return null;
      }
      emit();
      return null;
    };
    Object.assign(window, {
      devicesTest: { calls },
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
          calls.push([command, args]);
          return handle(command, args);
        },
      },
    });
  });
  await page.route("**/devices-test", (route) =>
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
      useSettingsStore.setState({ isLoading: false, settings: { app_language: 'en' } });
      const { DevicesSettings } = await import('/src/components/settings/devices/DevicesSettings.tsx');
      const { AppToaster } = await import('/src/components/AppToaster.tsx');
      ReactDOM.createRoot(document.getElementById('root')).render(React.createElement('div', { style: { width: 720, padding: 24 } }, [React.createElement(DevicesSettings, { key: 'screen' }), React.createElement(AppToaster, { key: 'toaster' })]));
    </script></body></html>`,
    }),
  );
  await page.goto("/devices-test");
  await expect(
    page.getByRole("switch", { name: "Network access" }),
  ).toBeEnabled();
}

const calls = (page: Page, command: string) =>
  page.evaluate(
    (command) =>
      (window as any).devicesTest.calls
        .filter(([name]: [string]) => name === command)
        .map(([, args]: [string, unknown]) => args),
    command,
  );

const addSyncDevice = (page: Page) =>
  page
    .getByRole("region", { name: "Device sync" })
    .getByRole("button", { name: "Add device" })
    .click();

test("Network access starts off, and Clipboard is the one kind not shared until turned on", async ({
  page,
}) => {
  await mountDevices(page);
  const access = page.getByRole("switch", { name: "Network access" });
  await expect(access).not.toBeChecked();
  await expect(
    page.getByRole("heading", { name: "What to sync" }),
  ).toBeHidden();
  const add = page
    .getByRole("region", { name: "Device sync" })
    .getByRole("button", { name: "Add device" });
  await expect(add).toBeDisabled();
  await access.click();
  await expect(access).toBeChecked();
  await expect(add).toBeEnabled();

  for (const kind of ["Shortcuts", "Vocabulary", "Notes", "Recent dictations"])
    await expect(page.getByRole("switch", { name: kind })).toBeChecked();
  const clipboard = page.getByRole("switch", { name: "Clipboard" });
  await expect(clipboard).not.toBeChecked();

  await clipboard.click();
  await expect(clipboard).toBeChecked();
  expect(await calls(page, "set_network_sync_kind")).toEqual([
    { kind: "clipboard", on: true },
  ]);
});

test("a computer pairs at a typed address, and a wrong code says so and clears the digits", async ({
  page,
}) => {
  await mountDevices(page);
  await page.getByRole("switch", { name: "Network access" }).click();
  await addSyncDevice(page);
  await page.getByRole("button", { name: /Enter a code/ }).click();
  await expect(page.getByRole("radio", { name: /Desk PC/ })).toBeVisible();

  await page.getByLabel("Or type its address").fill("100.101.7.3");
  // A typed address wins over the computer found.
  await expect(page.getByRole("radio", { name: /Desk PC/ })).not.toBeChecked();
  const pair = page.getByRole("button", { name: "Pair", exact: true });
  await expect(pair).toBeDisabled();

  await page.getByLabel("Digit 1").fill("000000");
  await pair.click();
  const notifications = page.locator("[data-slot=toast-region]");
  await expect(
    notifications.getByText(
      "That code is wrong or no longer works. Get a new code.",
    ),
  ).toBeVisible();
  await expect(page.getByLabel("Digit 1")).toHaveValue("");

  await page.getByLabel("Digit 1").fill("482913");
  await pair.click();
  await expect(notifications.getByText("Paired with Desk PC")).toBeVisible();
  expect((await calls(page, "pair_sync_computer")).at(-1)).toEqual({
    computer: null,
    address: "100.101.7.3",
    code: "482913",
  });

  await expect(page.getByText("Waiting to sync")).toBeVisible();
  await page.getByRole("button", { name: "Remove Desk PC" }).click();
  const dialog = page.getByRole("dialog", { name: "Remove Desk PC?" });
  await expect(dialog).toBeVisible();
  expect(await calls(page, "remove_sync_device")).toEqual([]);
  await dialog.getByRole("button", { name: "Remove", exact: true }).click();
  await expect(
    page.getByRole("button", { name: "Remove Desk PC" }),
  ).toHaveCount(0);
  expect(await calls(page, "remove_sync_device")).toEqual([{ id: "desk" }]);
});

test("showing a code offers a QR code for a phone and six digits for a computer, and cancels it on close", async ({
  page,
}) => {
  await mountDevices(page);
  await page.getByRole("switch", { name: "Network access" }).click();
  await addSyncDevice(page);
  await page.getByRole("button", { name: /Show a code/ }).click();
  await expect(page.getByText("Scan in the TalkMate app")).toBeVisible();
  await expect(
    page
      .getByRole("dialog")
      .locator('svg[role="img"]:has(path[fill="#111111"])'),
  ).toBeVisible();
  await page.getByRole("tab", { name: "Computer" }).click();
  await expect(page.getByLabel("4 8 2 9 1 3")).toBeVisible();
  await expect(page.getByText("192.168.1.7:47821")).toBeVisible();
  await page.getByRole("button", { name: "Close" }).click();
  await expect.poll(() => calls(page, "cancel_sync_code")).toHaveLength(1);
});
