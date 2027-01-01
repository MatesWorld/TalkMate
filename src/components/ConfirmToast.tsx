import React from "react";
import { CheckmarkIcon, ErrorCircleIcon } from "./icons/sf";

/** How long a toast that says a copy or a save is done stays. */
export const CONFIRM_TOAST_MS = 2000;

/**
 * Says that what the user just asked for is done: a tick and a word or two.
 * With `retry` it says the copy failed, and waits for the user. The floating
 * cards and the app draw the same one (`.confirm-toast` in
 * confirm-toast.css).
 */
export const ConfirmToast: React.FC<{
  children: React.ReactNode;
  retry?: { label: string; busy: boolean; onPress: () => void };
}> = ({ children, retry }) => (
  <div
    className={`confirm-toast${retry ? " failure" : ""}`}
    aria-busy={retry?.busy}
  >
    {retry ? <ErrorCircleIcon /> : <CheckmarkIcon size={15} />}
    <span role="status">{children}</span>
    {retry && (
      <button type="button" disabled={retry.busy} onClick={retry.onPress}>
        {retry.label}
      </button>
    )}
  </div>
);
