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

// A resolved native failure must stop a sequence just like a rejected promise.
const attempted: string[] = [];
await assert.rejects(async () => {
  attempted.push("speech");
  unwrapCommand({ status: "error", error: "download failed" });
  attempted.push("cleanup");
});
assert.deepEqual(attempted, ["speech"]);
console.log("Settings recovery: all assertions passed");
