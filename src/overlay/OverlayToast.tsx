import React, { useEffect, useRef } from "react";

/** How long a toast stays, shown by the line that runs out beneath it. */
const TOAST_MS = 8000;

interface OverlayToastProps {
  children: React.ReactNode;
  /** The quiet buttons at its end. */
  actions: { label: string; onPress: () => void }[];
  busy: boolean;
  /** Time ran out. Without it, the toast waits for the user. */
  onTimeout?: () => void;
  failure?: boolean;
}

/** One line of text, its buttons, and the time left. */
export const OverlayToast: React.FC<OverlayToastProps> = ({
  children,
  actions,
  busy,
  onTimeout,
  failure,
}) => {
  const timeout = useRef(onTimeout);
  timeout.current = onTimeout;
  // The countdown waits while a button's work runs, then starts over.
  const counting = !!onTimeout && !busy;
  useEffect(() => {
    if (!counting) return;
    const timer = setTimeout(() => timeout.current?.(), TOAST_MS);
    return () => clearTimeout(timer);
  }, [counting]);

  return (
    <div
      className={`overlay-toast${failure ? " failure" : ""}`}
      aria-busy={busy}
    >
      <p role="status">{children}</p>
      {actions.map(({ label, onPress }) => (
        <button key={label} type="button" disabled={busy} onClick={onPress}>
          {label}
        </button>
      ))}
      {counting && (
        <span className="overlay-toast-time" aria-hidden="true">
          <span style={{ animationDuration: `${TOAST_MS}ms` }} />
        </span>
      )}
    </div>
  );
};
