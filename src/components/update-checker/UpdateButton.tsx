import React, { useState } from "react";
import { DownloadIcon, RefreshIcon, RestartIcon } from "../icons/sf";
import { useTranslation } from "react-i18next";
import { useSettingsStore } from "@/stores/settingsStore";
import { useUpdateStatus } from "./updateStatus";

/**
 * The small round update button at the foot of the Settings sidebar. Its icon is
 * the updater's state: arrows to check (spinning while checking), a ringed
 * download while the update downloads, and a restart arrow with a tick once
 * it is ready. Pressing it checks, or opens the ready update's dialog.
 * With automatic updates on there is nothing to check by hand, so it shows
 * only once an update is ready.
 */
export const UpdateButton: React.FC = () => {
  const automatic = useSettingsStore(
    (state) => state.settings?.update_checks_enabled ?? false,
  );
  const ready = useUpdateStatus(({ status }) => status.kind === "ready");
  return automatic && !ready ? null : <Button />;
};

const Button: React.FC = () => {
  const { t } = useTranslation();
  const { status, press } = useUpdateStatus();

  // A check can finish within a blink, so the spin always completes its turn.
  // Without motion there is no turn to wait for.
  const checking = status.kind === "checking";
  const [spinning, setSpinning] = useState(false);
  if (
    checking &&
    !spinning &&
    !window.matchMedia("(prefers-reduced-motion: reduce)").matches
  )
    setSpinning(true);
  const showsCheck = checking || spinning;

  const label = showsCheck
    ? t("footer.checkingUpdates")
    : status.kind === "downloading"
      ? t("footer.preparing")
      : status.kind === "ready"
        ? t("footer.updateReadyMessage", { version: status.version })
        : status.kind === "idle" && status.upToDate
          ? t("footer.upToDate")
          : t("tray.checkUpdates");
  const canPress =
    !showsCheck && (status.kind === "idle" || status.kind === "ready");
  const hasUpdate = !showsCheck && status.kind !== "idle";

  return (
    <button
      type="button"
      // Not `disabled`: the tip must still show what the button is doing.
      aria-disabled={!canPress}
      aria-label={label}
      data-tip={label}
      onClick={() => {
        if (canPress) press();
      }}
      className={`relative flex h-6 w-6 shrink-0 items-center justify-center rounded-md bg-surface-raised transition-[color,background-color,scale] duration-100 ${
        hasUpdate ? "text-text-primary" : "text-text-secondary"
      } ${
        canPress
          ? "cursor-pointer hover:bg-surface-hover hover:text-text-primary active:scale-[0.94]"
          : "cursor-default"
      }`}
    >
      {showsCheck || status.kind === "idle" ? (
        <RefreshIcon
          className={spinning ? "animate-spin" : undefined}
          onAnimationIteration={() => setSpinning(checking)}
        />
      ) : status.kind === "downloading" ? (
        <>
          {/* The download reports no progress, so the ring only turns. */}
          <svg
            aria-hidden
            viewBox="0 0 32 32"
            className="pointer-events-none absolute inset-0 h-full w-full motion-safe:animate-spin"
          >
            <circle
              cx="16"
              cy="16"
              r="14"
              fill="none"
              stroke="currentColor"
              strokeOpacity="0.22"
              strokeWidth="1.5"
            />
            <circle
              cx="16"
              cy="16"
              r="14"
              fill="none"
              stroke="currentColor"
              strokeWidth="1.5"
              strokeLinecap="round"
              strokeDasharray="22 66"
            />
          </svg>
          <DownloadIcon size={12} />
        </>
      ) : (
        <>
          <RestartIcon />
          <span className="absolute right-0.5 bottom-0.5 flex h-2 w-2 items-center justify-center rounded-full bg-accent text-action-text ring-[1.5px] ring-surface-raised">
            {/* Too small for the icon set: a heavy tick drawn for 6px. */}
            <svg
              aria-hidden
              viewBox="0 0 24 24"
              className="h-1.5 w-1.5"
              fill="none"
              stroke="currentColor"
              strokeWidth={4}
              strokeLinecap="round"
              strokeLinejoin="round"
            >
              <path d="M4.5 12.5 9.5 17.5 19.5 6.5" />
            </svg>
          </span>
        </>
      )}
    </button>
  );
};
