import React from "react";
import ReactDOM from "react-dom/client";
import { platform } from "@tauri-apps/plugin-os";
import App from "./App";
import SetupWindow from "./components/onboarding/SetupWindow";
import WindowControls from "./components/WindowControls";
import { installCompatShims } from "./lib/compat";
import { followAiModels } from "./stores/aiModelsStore";
import { followNetworkSync } from "./stores/networkSyncStore";
import {
  applyTheme,
  getStoredTheme,
  syncThemeFromSettings,
} from "./lib/utils/theme";

installCompatShims();

// Set platform before render so CSS can scope per-platform (e.g. scrollbar styles)
document.documentElement.dataset.platform = platform();

// Apply the last-known theme synchronously before render to avoid a flash of
// the wrong palette, then reconcile with the persisted setting once it loads.
applyTheme(getStoredTheme());
syncThemeFromSettings();

// Initialize i18n
import "./i18n";

// Dev builds only: the UI SDK's agent bridge, as `window.agent`. A coding
// agent reads and operates the app's menus, dialogs and switches through it
// (`agent.snapshot()`, `agent.act(...)`) instead of through screenshots.
if (import.meta.env.DEV) {
  void import("@ui-sdk/react/agent").then(({ createAgent }) =>
    Object.assign(window, { agent: createAgent() }),
  );
}

// Hear about the AI models and the synced devices from the start, so
// Settings opens with them.
followAiModels();
followNetworkSync();

const isSetup =
  new URLSearchParams(window.location.search).get("window") === "setup";

ReactDOM.createRoot(document.getElementById("root") as HTMLElement).render(
  <React.StrictMode>
    {isSetup ? <SetupWindow /> : <App />}
    {platform() === "windows" && <WindowControls maximizable={!isSetup} />}
  </React.StrictMode>,
);
