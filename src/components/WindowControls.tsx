import { useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { getCurrentWindow } from "@tauri-apps/api/window";

// Windows draws no title bar (the window is undecorated), so the app supplies
// one: a drag strip across the top and Windows-style minimize, maximize and
// close buttons in the corner. Content clears the strip via
// `window-chrome-offset`. Render only on Windows. Setup keeps a fixed
// size, so it has no maximize button.
const WindowControls = ({ maximizable = true }: { maximizable?: boolean }) => {
  const { t } = useTranslation();
  const [maximized, setMaximized] = useState(false);

  useEffect(() => {
    const appWindow = getCurrentWindow();
    const sync = () =>
      void appWindow
        .isMaximized()
        .then(setMaximized)
        .catch(() => {});
    sync();
    const unlisten = appWindow.onResized(sync);
    return () => {
      void unlisten.then((fn) => fn());
    };
  }, []);

  const appWindow = getCurrentWindow();
  const button =
    "flex h-8 w-[46px] items-center justify-center text-text-secondary transition-colors";

  return (
    <>
      {/* Drag to move, double-click to maximize. Only direct hits drag, so
          the buttons above still click normally. Both sit above dialog
          backdrops (z-50), like a native title bar, and below popovers. */}
      <div
        data-tauri-drag-region
        className="fixed inset-x-0 top-0 z-[64] h-8"
      />
      <div className="fixed right-0 top-0 z-[65] flex">
        <button
          type="button"
          tabIndex={-1}
          aria-label={t("windowControls.minimize")}
          onClick={() => void appWindow.minimize()}
          className={`${button} hover:bg-overlay-hover`}
        >
          <svg width="10" height="10" viewBox="0 0 10 10" aria-hidden>
            <path d="M0 5h10" stroke="currentColor" />
          </svg>
        </button>
        {maximizable && (
          <button
            type="button"
            tabIndex={-1}
            aria-label={t(
              maximized ? "windowControls.restore" : "windowControls.maximize",
            )}
            onClick={() => void appWindow.toggleMaximize()}
            className={`${button} hover:bg-overlay-hover`}
          >
            <svg
              width="10"
              height="10"
              viewBox="0 0 10 10"
              fill="none"
              stroke="currentColor"
              aria-hidden
            >
              {maximized ? (
                <>
                  <rect x="0.5" y="2.5" width="7" height="7" />
                  <path d="M2.5 2.5V0.5h7v7h-2" />
                </>
              ) : (
                <rect x="0.5" y="0.5" width="9" height="9" />
              )}
            </svg>
          </button>
        )}
        <button
          type="button"
          tabIndex={-1}
          aria-label={t("windowControls.close")}
          onClick={() => void appWindow.close()}
          // eslint-disable-next-line no-restricted-syntax -- Windows' own close red.
          className={`${button} hover:bg-[#c42b1c] hover:text-white`}
        >
          <svg width="10" height="10" viewBox="0 0 10 10" aria-hidden>
            <path d="M0.5 0.5l9 9M9.5 0.5l-9 9" stroke="currentColor" />
          </svg>
        </button>
      </div>
    </>
  );
};

export default WindowControls;
