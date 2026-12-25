import { useEffect, useRef, useState } from "react";
import { getVersion } from "@tauri-apps/api/app";
import { commands } from "@/bindings";
import { useSettings } from "../../hooks/useSettings";
import { UpdateSetupModal } from "./UpdateSetupModal";

/** Versions that show the setup modal once after an update, unless the models
 * are already ready. List an exact version only when Anshy asks. If that
 * preview never ships, move the entry to the version that does.
 *
 * Changing a default model doesn't open setup by itself. Listed or not, a
 * version opens setup at its download step when startup finds that a model
 * in use isn't downloaded (`missingModels`, called from App.tsx).
 *
 * A listed version gets no What's New tour (`TOURS` in whats-new/tours.tsx),
 * so the two never overlap. */
export const UPDATE_SETUP_VERSIONS: readonly string[] = [];

/** Decides once, the first time the main window is `revealed`: on a listed
 * version it hasn't decided for, the setup modal shows unless setup already
 * finished (a failed setup shows with Retry). When startup finds a missing
 * model, the app opens setup at its Downloading screen instead (App.tsx).
 * Fresh installs never see it: setup downloads their models, and they start
 * with the current version already marked as seen. `onSettled` runs once the
 * modal is closed, or it's clear that none shows. */
export function UpdateSetupGate({
  revealed,
  onSettled,
  versions = UPDATE_SETUP_VERSIONS,
}: {
  revealed: boolean;
  onSettled?: () => void;
  versions?: readonly string[];
}) {
  const { settings, isLoading, updateSetting } = useSettings();
  const [open, setOpen] = useState(false);
  const decidedRef = useRef(false);

  useEffect(() => {
    // A window launched hidden (into the tray) waits until it's first shown.
    if (!revealed || isLoading || !settings || decidedRef.current) return;
    decidedRef.current = true;
    const seen = settings.update_setup_seen_version ?? "";

    const decide = async () => {
      const version = await getVersion();
      const listed = versions.includes(version) && seen !== version;
      if (!listed) return onSettled?.();
      void updateSetting("update_setup_seen_version", version);
      const readiness = await commands
        .getDictationReadiness()
        .catch(() => "failed" as const);
      if (readiness === "ready") return onSettled?.();
      setOpen(true);
    };

    decide().catch((error) => {
      console.error("Failed to decide on the setup modal:", error);
      onSettled?.();
    });
  }, [revealed, isLoading, settings, versions, updateSetting, onSettled]);

  return open ? (
    <UpdateSetupModal
      onClose={() => {
        setOpen(false);
        onSettled?.();
      }}
    />
  ) : null;
}
