import React from "react";
import ReactDOM from "react-dom/client";
import { emit, listen } from "@tauri-apps/api/event";
import { toast } from "@ui-sdk/react/toast";
import { commands, type Theme, type WriteNotice } from "@/bindings";
import { AppToaster } from "@/components/AppToaster";
import { deleteKey, deleteWithUndo } from "@/lib/undoDelete";
import {
  applyTheme,
  getStoredTheme,
  syncThemeFromSettings,
} from "@/lib/utils/theme";
import i18n, { syncLanguageFromSettings } from "@/i18n";
import type { BarDelete } from "./TalkMateBar";
import "@/App.css";

// The TalkMate Bar's toast window (bar_toast in overlay.rs): the app's own
// toasts at the screen's bottom-right corner, for a delete in a bar menu or
// a dictation saved from the Copy Fallback Modal, or a failed editor start.
// The window never takes focus. It shows only while a toast does, since
// shown, its empty part blocks clicks.

/** How long a closing toast takes to fade (`.toast` in controls.css). */
const FADE_MS = 250;

applyTheme(getStoredTheme());
syncThemeFromSettings();
listen<Theme>("theme-changed", (event) => applyTheme(event.payload));

let windowShown = false;
let hideTimer: ReturnType<typeof setTimeout> | undefined;
const showWindow = async () => {
  clearTimeout(hideTimer);
  if (windowShown) return;
  windowShown = true;
  await commands.setBarToastShown(true).catch(() => {});
};
// Hidden once the last toast, an error's too, has faded.
toast.subscribe(() => {
  if (toast.toasts().length > 0) return void showWindow();
  clearTimeout(hideTimer);
  hideTimer = setTimeout(() => {
    windowShown = false;
    void commands.setBarToastShown(false);
  }, FADE_MS);
});

/** Deletes the item for real; an error's text when that fails. */
const removeItem = async ({ kind, id }: BarDelete) => {
  const result =
    kind === "dictation"
      ? await commands.deleteHistoryEntry(Number(id))
      : kind === "shortcut"
        ? await commands.removeVoiceShortcut(id)
        : await commands.deleteClipboardEntry(id);
  return result.status === "ok" ? null : String(result.error);
};

// The bar hid the row already. Undo, or a failed delete, shows it again.
listen<BarDelete>("bar-delete", async ({ payload }) => {
  const key = deleteKey(payload.kind, payload.id);
  await Promise.all([showWindow(), syncLanguageFromSettings()]);
  deleteWithUndo({
    key,
    title: payload.title,
    undo: i18n.t("talkmateUi.common.undo"),
    run: () => removeItem(payload),
    onKept: () => void emit("bar-delete-kept", { key }),
  });
});

listen<"paste" | "copy">("bar-action-failed", async ({ payload }) => {
  await Promise.all([showWindow(), syncLanguageFromSettings()]);
  toast.error(
    i18n.t(
      payload === "paste"
        ? "errors.pasteFailedTitle"
        : "talkmateUi.fallback.copyFailed",
    ),
  );
});

// A shortcut conflict leaves the recording in ordinary dictation.
listen("write-switch-unavailable", async () => {
  await Promise.all([showWindow(), syncLanguageFromSettings()]);
  toast.error(i18n.t("write.switchUnavailable"));
});

// Keep the request and its cursor in place if dictation cannot start.
listen<WriteNotice | null>("write-editor-unavailable", async ({ payload }) => {
  await Promise.all([showWindow(), syncLanguageFromSettings()]);
  toast.error(
    i18n.t(
      payload === "needs_model"
        ? "write.notice.needsModel"
        : payload === "not_ready"
          ? "write.notice.notReady"
          : "modelReadiness.failed",
    ),
  );
});

// The Copy Fallback Modal's save shortcut. The modal has no room to say how
// it went, so a toast does.
listen<boolean>("saved-to-notes", async ({ payload: saved }) => {
  await Promise.all([showWindow(), syncLanguageFromSettings()]);
  if (saved) toast.success(i18n.t("home.savedToNotes"));
  else toast.error(i18n.t("talkmateUi.fallback.saveFailed"));
});

ReactDOM.createRoot(document.getElementById("root") as HTMLElement).render(
  <React.StrictMode>
    <AppToaster />
  </React.StrictMode>,
);
