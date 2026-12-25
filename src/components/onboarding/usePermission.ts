import { useEffect, useState } from "react";
import { toast } from "@ui-sdk/react/toast";
import {
  checkAccessibilityPermission,
  checkMicrophonePermission,
  requestAccessibilityPermission,
  requestMicrophonePermission,
} from "tauri-plugin-macos-permissions-api";
import { commands } from "@/bindings";

export type OSKey = "macos" | "windows" | "linux";
export type PermissionKind = "mic" | "accessibility" | "input";

/**
 * One OS grant: `granted` is null until first checked. Grants flip in system
 * settings, so macOS and Windows poll until they land. Linux has no grant to
 * check: the mic needs none, and the input step is acknowledged locally.
 */
export function usePermission(kind: PermissionKind, os: OSKey) {
  const pollable =
    kind === "accessibility" || (kind === "mic" && os !== "linux");
  const [granted, setGranted] = useState<boolean | null>(
    pollable ? null : kind === "mic",
  );

  useEffect(() => {
    if (!pollable || granted) return;
    let cancelled = false;
    const check = async () => {
      try {
        let ok: boolean;
        if (kind === "accessibility") {
          ok = await checkAccessibilityPermission();
          // Typing and the hotkey need the grant before practice starts.
          if (ok)
            await Promise.all([
              commands.initializeEnigo(),
              commands.initializeShortcuts(),
            ]).catch(() => {});
        } else if (os === "macos") {
          ok = await checkMicrophonePermission();
        } else {
          const status = await commands.getWindowsMicrophonePermissionStatus();
          ok = !status.supported || status.overall_access !== "denied";
        }
        if (!cancelled) setGranted(ok);
      } catch {
        // A mic check that cannot run must not block setup: the mic test
        // shows whether it works. Others keep polling.
        if (kind === "mic" && !cancelled) setGranted(true);
      }
    };
    void check();
    const id = setInterval(check, 1000);
    return () => {
      cancelled = true;
      clearInterval(id);
    };
  }, [pollable, granted, kind, os]);

  const request = async () => {
    try {
      if (kind === "accessibility") await requestAccessibilityPermission();
      else if (kind === "input") setGranted(true);
      else if (os === "macos") await requestMicrophonePermission();
      else await commands.openMicrophonePrivacySettings();
    } catch (error) {
      toast.error(String(error));
    }
  };

  return { granted, request };
}
