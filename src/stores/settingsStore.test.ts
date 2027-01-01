import assert from "node:assert/strict";
import { commands, type AppSettings, type Result } from "@/bindings";
import { useSettingsStore } from "./settingsStore";
import { unwrapCommand } from "@/lib/commandResult";

// Exercise the actual store/command boundary without native devices or a webview.
const logs: unknown[] = [];
Object.assign(globalThis, {
  window: {
    __TAURI_INTERNALS__: {
      invoke: async (command: string, args: unknown) => {
        assert.equal(command, "plugin:log|log");
        logs.push(args);
      },
    },
  },
});
const settings = {
  selected_microphone: "Working microphone",
  audio_feedback: false,
} as AppSettings;
useSettingsStore.setState({ settings, isUpdating: {} });

let finishMicrophone!: (result: Result<null, string>) => void;
let microphoneCalls = 0;
commands.setSelectedMicrophone = async () => {
  microphoneCalls++;
  return new Promise((resolve) => {
    finishMicrophone = resolve;
  });
};
commands.changeAudioFeedbackSetting = async () => ({
  status: "ok",
  data: null,
});

const change = useSettingsStore
  .getState()
  .updateSetting("selected_microphone", "Broken microphone");
await useSettingsStore
  .getState()
  .updateSetting("selected_microphone", "Another microphone");
assert.equal(microphoneCalls, 1);
await useSettingsStore.getState().updateSetting("audio_feedback", true);
finishMicrophone({ status: "error", error: "Could not open microphone" });
await change;
assert.equal(
  useSettingsStore.getState().settings?.selected_microphone,
  "Working microphone",
);
assert.equal(useSettingsStore.getState().settings?.audio_feedback, true);
assert.equal(useSettingsStore.getState().isUpdating.selected_microphone, false);
assert.equal(logs.length, 1);

commands.setSelectedMicrophone = async () => {
  throw new Error("Native command unavailable");
};
await useSettingsStore
  .getState()
  .updateSetting("selected_microphone", "Broken microphone");
assert.equal(
  useSettingsStore.getState().settings?.selected_microphone,
  "Working microphone",
);

const selected: string[] = [];
commands.setSelectedMicrophone = async (name) => {
  selected.push(name);
  return { status: "ok", data: null };
};
for (const name of ["Default", null, "USB"]) {
  await useSettingsStore.getState().updateSetting("selected_microphone", name);
}
assert.deepEqual(selected, ["default", "default", "USB"]);

assert.throws(
  () => unwrapCommand({ status: "error", error: "download failed" }),
  { name: "Error", message: "download failed" },
);
// App and Home mount together. A change during the first read must win.
const handlers = new Map<string, (event: unknown) => void>();
const callbacks: ((event: unknown) => void)[] = [];
const subscriptions: string[] = [];
Object.assign(window, {
  __TAURI_INTERNALS__: {
    transformCallback(callback: (event: unknown) => void) {
      return callbacks.push(callback) - 1;
    },
    async invoke(command: string, args: { event: string; handler: number }) {
      assert.equal(command, "plugin:event|listen");
      subscriptions.push(args.event);
      handlers.set(args.event, callbacks[args.handler]);
      return args.handler;
    },
  },
});
let reads = 0;
let scans = 0;
let finishRead!: (result: Result<AppSettings, string>) => void;
const first = new Promise<Result<AppSettings, string>>((resolve) => {
  finishRead = resolve;
});
commands.getAppSettings = async () => {
  assert.deepEqual([...handlers.keys()], ["settings-changed"]);
  if (++reads === 1) return first;
  return { status: "ok", data: { ...settings, selected_microphone: "New" } };
};
commands.getAvailableMicrophones = async () => {
  scans++;
  return { status: "ok", data: [] };
};
const { initialize } = useSettingsStore.getState();
const app = initialize();
const home = initialize();
await new Promise((resolve) => setTimeout(resolve, 0));
assert.equal(reads, 1);
assert.equal(scans, 0);
handlers.get("settings-changed")!({
  payload: { setting: "selected_microphone" },
});
finishRead({ status: "ok", data: settings });
await Promise.all([app, home, initialize()]);
assert.deepEqual(subscriptions, ["settings-changed"]);
assert.equal(reads, 2);
assert.equal(scans, 1);
assert.equal(useSettingsStore.getState().settings?.selected_microphone, "New");

// A bar hotkey can change visibility while Settings is already open.
for (const shown of [false, true]) {
  commands.getAppSettings = async () => ({
    status: "ok",
    data: { ...settings, show_talkmate_bar: shown },
  });
  handlers.get("settings-changed")!({
    payload: { setting: "show_talkmate_bar", value: shown },
  });
  await new Promise((resolve) => setTimeout(resolve, 0));
  assert.equal(useSettingsStore.getState().settings?.show_talkmate_bar, shown);
  assert.equal(scans, 1);
}

console.log("Settings recovery: all assertions passed");
