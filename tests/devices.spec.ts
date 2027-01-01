import { reactBoot } from "./reactBoot";
import { test, expect, type Page } from "@playwright/test";

/** Mounts Settings → Devices, with network sync's commands stood in for
    (src-tauri/src/commands/network_sync.rs). `window.devicesTest.calls`
    records what the screen asked for. */
async function mountDevices(page: Page, models = false) {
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
      kinds: ["shortcut", "vocabulary", "note", "dictation", "clipboard"],
      devices: [] as unknown[],
      pairing: false,
      pairing_digits: false,
    };
    let delayPairingEvent = false;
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
        case "set_network_sync_kind": {
          const device = status.devices.find(
            (item: any) => item.id === args.id,
          ) as any;
          if (args.kind === "transcription") device.transcription = args.on;
          else
            device.kinds = args.on
              ? [...device.kinds, args.kind]
              : device.kinds.filter((k: string) => k !== args.kind);
          break;
        }
        case "find_sync_computers":
          return [{ id: "desk", name: "Desk PC", system: "Windows" }];
        case "create_pairing_code":
          return {
            code: "123456",
            link: "talkmate://pair?v=2&code=y",
            expires_in: 100,
          };
        case "create_sync_code":
          status.pairing = true;
          status.pairing_digits = true;
          if (!delayPairingEvent) emit();
          return {
            code: "482913",
            link: "talkmate://sync?v=1&code=x",
            expires_in: 120,
          };
        case "copy_sync_code":
          if ((window as any).devicesTest.failCopy) throw "clipboard is busy";
          return null;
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
              kinds: status.kinds,
              transcription: false,
              model_device: null,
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
      devicesTest: {
        calls,
        announceCode() {
          delayPairingEvent = false;
          emit();
        },
        spendDigits() {
          delayPairingEvent = true;
          status.pairing_digits = false;
          emit();
        },
        turnOff() {
          status.enabled = false;
          status.listening = false;
          status.pairing = false;
          emit();
        },
        pairPhones() {
          status.devices = ["iPhone", "iPad"].map((name) => ({
            id: name,
            name,
            kind: "phone",
            system: name,
            model_device: name + "-models",
            state: "up_to_date",
            kinds: status.kinds,
            transcription: false,
            last_synced: Date.now(),
          }));
          status.pairing = false;
          emit();
        },
      },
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
      ${reactBoot}
      const { useSettingsStore } = await import('/src/stores/settingsStore.ts');
      useSettingsStore.setState({ isLoading: false, settings: { app_language: 'en' } });
      const { useAiModelsStore } = await import('/src/stores/aiModelsStore.ts');
      if (${models}) useAiModelsStore.setState({ status: { linked: false, devices: [{id:"iPhone-models",name:"iPhone",kind:"phone"},{id:"iPad-models",name:"iPad",kind:"phone"}] } });
      const { DevicesSettings } = await import('/src/components/settings/devices/DevicesSettings.tsx');
      const { AppToaster } = await import('/src/components/AppToaster.tsx');
      const { CopyToaster } = await import('/src/components/CopyToaster.tsx');
      ReactDOM.createRoot(document.getElementById('root')).render(React.createElement('div', { style: { width: 720, padding: 24 } }, [React.createElement(DevicesSettings, { key: 'screen' }), React.createElement(AppToaster, { key: 'toaster' }), React.createElement(CopyToaster, { key: 'copy-toaster' })]));
    </script></body></html>`,
    }),
  );
  await page.goto("/devices-test");
  await expect(
    page.getByRole("switch", { name: "Network access" }),
  ).toBeEnabled({ timeout: 15_000 });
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
    .getByRole("region", { name: "Paired devices" })
    .getByRole("button", { name: "Add device" })
    .click();

test("Network access starts off and each device has its own switches", async ({
  page,
}) => {
  await mountDevices(page);
  const access = page.getByRole("switch", { name: "Network access" });
  await expect(access).not.toBeChecked();
  await expect(
    page.getByRole("heading", { name: "What to sync" }),
  ).toBeHidden();
  const add = page
    .getByRole("region", { name: "Paired devices" })
    .getByRole("button", { name: "Add device" });
  await expect(page.getByText("Paired devices")).toHaveCount(0);
  await expect(page.getByText("No devices yet")).toHaveCount(0);
  await expect(add).toHaveCount(0);
  await access.click();
  await expect(access).toBeChecked();
  await expect(add).toBeEnabled();
  await expect(page.getByText("No devices yet")).toBeVisible();

  await page.evaluate(() => (window as any).devicesTest.pairPhones());
  await page.getByRole("button", { name: /iPhone/ }).click();
  for (const name of [
    "Shortcuts",
    "Vocabulary",
    "Notes",
    "Recent dictations",
    "Clipboard",
  ])
    await expect(page.getByRole("switch", { name })).toBeChecked();
  const transcription = page.getByRole("switch", {
    name: "Transcribe for this iPhone",
  });
  await expect(transcription).not.toBeChecked();
  await transcription.click();
  await page.getByRole("switch", { name: "Clipboard" }).click();
  expect(await calls(page, "set_network_sync_kind")).toEqual([
    { id: "iPhone", kind: "transcription", on: true },
    { id: "iPhone", kind: "clipboard", on: false },
  ]);
  await page.getByRole("button", { name: "Devices", exact: true }).click();
  await access.click();
  await expect(access).not.toBeChecked();
  await expect(add).toHaveCount(0);
  await page.getByRole("button", { name: /iPad/ }).click();
  await expect(page.getByRole("switch", { name: "Clipboard" })).toBeChecked();
  await expect(
    page.getByRole("switch", { name: "Transcribe for this iPad" }),
  ).not.toBeChecked();
});

test("a computer pairs at a typed address, and a wrong code says so and clears the digits", async ({
  page,
}) => {
  await mountDevices(page);
  await page.getByRole("switch", { name: "Network access" }).click();
  await addSyncDevice(page);
  const dialog = page.getByRole("dialog");
  await dialog.getByRole("tab", { name: "Computer" }).click();
  // The same code, now the whole of it; no QR code to scan.
  await expect(dialog.getByText("482 913")).toBeVisible();
  await expect(dialog.getByRole("img", { includeHidden: false })).toHaveCount(
    0,
  );
  expect(await calls(page, "create_sync_code")).toHaveLength(1);
  await dialog.getByRole("button", { name: "Enter a code instead" }).click();
  await expect(page.getByRole("radio", { name: /Desk PC/ })).toBeVisible();

  await page.getByLabel("Or type its address").fill("100.101.7.3");
  // A typed address wins over the computer found.
  await expect(page.getByRole("radio", { name: /Desk PC/ })).not.toBeChecked();
  const pair = page.getByRole("button", { name: "Pair", exact: true });
  await expect(pair).toBeDisabled();

  await page.getByLabel("Digit 1").fill("000000");
  await pair.click();
  const notifications = page.locator(".toasts");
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
  await page.getByRole("button", { name: /Desk PC/ }).click();
  await page.getByRole("button", { name: "Remove device" }).click();
  const confirm = page.getByRole("dialog", { name: "Remove Desk PC?" });
  await expect(confirm).toBeVisible();
  expect(await calls(page, "remove_sync_device")).toEqual([]);
  await confirm.getByRole("button", { name: "Remove", exact: true }).click();
  await expect(page.getByRole("button", { name: /Desk PC/ })).toHaveCount(0);
  expect(await calls(page, "remove_sync_device")).toEqual([{ id: "desk" }]);
});

test(
  "one QR code and a copyable six-digit code without setup choices",
  { tag: "@webkit" },
  async ({ page }) => {
    await mountDevices(page, true);
    await page.getByRole("switch", { name: "Network access" }).click();
    await addSyncDevice(page);
    const dialog = page.getByRole("dialog");
    await expect(dialog.getByRole("switch")).toHaveCount(0);
    await expect(page.getByText("Model sharing")).toHaveCount(0);
    await expect(
      dialog.locator('svg[role="img"]:has(path[fill="#111111"])'),
    ).toHaveCount(1);
    await expect(dialog.getByText("482 913")).toBeVisible();
    expect(await calls(page, "create_sync_code")).toEqual([
      { models: "talkmate://pair?v=2&code=y" },
    ]);
    await dialog.getByRole("button", { name: "Copy code" }).click();
    // A toast says so; the dialog stays for the other device.
    const toast = page.locator(".confirm-toast");
    await expect(toast).toHaveText("Copied");
    // Going to the app the code is for does not keep the toast.
    await page.evaluate(() => window.dispatchEvent(new Event("blur")));
    await expect(dialog.getByText("482 913")).toBeVisible();
    await expect(toast).toHaveCount(0);
    // A failure goes with the code it would copy again.
    await page.evaluate(() => ((window as any).devicesTest.failCopy = true));
    await dialog.getByRole("button", { name: "Copy code" }).click();
    await expect(toast).toContainText("Something went wrong");
    await dialog.getByRole("button", { name: "Close" }).click();
    await expect(toast).toHaveCount(0);
    expect(await calls(page, "copy_sync_code")).toHaveLength(2);
    await expect.poll(() => calls(page, "cancel_pairing_code")).toHaveLength(1);
    expect(await calls(page, "cancel_sync_code")).toHaveLength(1);
  },
);

test("turning off Network access closes the code and keeps only saved devices", async ({
  page,
}) => {
  await mountDevices(page, true);
  await page.getByRole("switch", { name: "Network access" }).click();
  await addSyncDevice(page);
  await expect(page.getByText("482 913")).toBeVisible();
  await page.evaluate(() => (window as any).devicesTest.turnOff());
  await expect(page.getByRole("dialog")).toHaveCount(0);
  await expect(page.getByText("Add device")).toHaveCount(0);
  await expect(page.getByText("Model sharing")).toHaveCount(0);
  await expect(page.getByText("Finish pairing")).toHaveCount(0);
  await expect(page.getByText("Not syncing")).toHaveCount(2);
  await expect.poll(() => calls(page, "cancel_pairing_code")).toHaveLength(1);
  expect(await calls(page, "cancel_sync_code")).toHaveLength(1);
});

test("a phone finishing pairing closes the window and opens its settings without pairing again", async ({
  page,
}) => {
  await mountDevices(page, true);
  await page.getByRole("switch", { name: "Network access" }).click();
  await addSyncDevice(page);
  await expect(page.getByText("482 913")).toBeVisible();
  await page.evaluate(() => (window as any).devicesTest.pairPhones());
  await expect(page.getByRole("dialog")).toHaveCount(0);
  await page.getByRole("button", { name: /iPhone/ }).click();
  await expect(page.getByRole("switch", { name: "Vocabulary" })).toBeChecked();
  expect(await calls(page, "create_sync_code")).toHaveLength(1);
});

test("an interrupted pairing hides spent codes until a new one is requested", async ({
  page,
}) => {
  await mountDevices(page);
  await page.getByRole("switch", { name: "Network access" }).click();
  await addSyncDevice(page);
  await expect(page.getByText("482 913")).toBeVisible();
  await page.evaluate(() => (window as any).devicesTest.spendDigits());
  await expect(page.getByText("482 913")).toHaveCount(0);
  await expect(page.getByRole("button", { name: "Copy code" })).toHaveCount(0);
  await expect(page.getByRole("dialog").getByRole("img")).toHaveCount(0);
  expect(await calls(page, "cancel_sync_code")).toHaveLength(0);
  await page.getByRole("button", { name: "New code" }).click();
  await expect(page.getByText("482 913")).toBeVisible();
  expect(await calls(page, "create_sync_code")).toHaveLength(2);
  // The command returned before its status event. Cancellation of the old
  // code must not close the new dialog.
  await page.evaluate(() => (window as any).devicesTest.announceCode());
  await expect(page.getByRole("dialog")).toBeVisible();
  await page.evaluate(() => (window as any).devicesTest.pairPhones());
  await expect(page.getByRole("dialog")).toHaveCount(0);
});
