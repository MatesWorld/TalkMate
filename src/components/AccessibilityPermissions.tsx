import { useEffect, useState } from "react";
import { WarningIcon } from "./icons/sf";
import { useTranslation } from "react-i18next";
import { type } from "@tauri-apps/plugin-os";
import {
  checkAccessibilityPermission,
  requestAccessibilityPermission,
} from "tauri-plugin-macos-permissions-api";

// Define permission state type
type PermissionState = "request" | "verify" | "granted";

// A failed check leaves Fix available so the user can try again.
async function hasAccessibilityPermission(): Promise<boolean> {
  try {
    return await checkAccessibilityPermission();
  } catch (error) {
    console.warn("Failed to check accessibility permission:", error);
    return false;
  }
}

const AccessibilityPermissions: React.FC = () => {
  const { t } = useTranslation();
  const [permissionState, setPermissionState] =
    useState<PermissionState>("request");

  // Accessibility permissions are only required on macOS
  const isMacOS = type() === "macos";

  // Handle the unified button action based on current state
  const handleButtonClick = async (): Promise<void> => {
    if (permissionState === "request") {
      try {
        await requestAccessibilityPermission();
        setPermissionState("verify");
      } catch (error) {
        console.error("Error requesting permissions:", error);
      }
    } else if (permissionState === "verify") {
      // State is "verify" - check if permission was granted
      if (await hasAccessibilityPermission()) setPermissionState("granted");
    }
  };

  // On app boot - check permissions (only on macOS)
  useEffect(() => {
    if (!isMacOS) return;

    const initialSetup = async (): Promise<void> => {
      if (await hasAccessibilityPermission()) setPermissionState("granted");
    };

    initialSetup();
  }, [isMacOS]);

  // Skip rendering on non-macOS platforms or if permission is already granted
  if (!isMacOS || permissionState === "granted") {
    return null;
  }

  // Compact inline banner matching the native app:
  // "⚠ Accessibility access needed  Fix"
  return (
    <div className="flex items-center gap-3 rounded-lg border border-warning/40 bg-warning/10 px-4 py-3 text-[15px]">
      <WarningIcon className="text-warning" />
      <span className="flex-1 font-medium text-text-primary">
        {t("accessibility.accessNeeded")}
      </span>
      <button
        onClick={handleButtonClick}
        className="font-medium text-accent cursor-pointer underline underline-offset-2"
      >
        {t("accessibility.fix")}
      </button>
    </div>
  );
};

export default AccessibilityPermissions;
