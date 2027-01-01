import { useEffect } from "react";
import { useTranslation } from "react-i18next";
import {
  Toast,
  ToastAction,
  ToastRegion,
  ToastTitle,
} from "@ui-sdk/react/toast";
import { copyToaster } from "@/lib/copyToast";
import { CheckmarkIcon, ErrorCircleIcon } from "./icons/sf";

/**
 * Where the app says that a copy is done or has failed: the floating cards'
 * toast, at the bottom centre of the window and above every dialog. Mounted
 * once, in the main window; show one with `copyWithToast`.
 */
export function CopyToaster() {
  const { t } = useTranslation();
  // A failed copy waits for the user. Escape closes it, unless a dialog or a
  // menu takes the key first.
  useEffect(() => {
    const close = (event: KeyboardEvent) => {
      if (event.key === "Escape" && !event.defaultPrevented)
        copyToaster.dismiss();
    };
    window.addEventListener("keydown", close);
    return () => window.removeEventListener("keydown", close);
  }, []);
  return (
    <ToastRegion
      toaster={copyToaster}
      side="bottom"
      align="center"
      maxVisible={1}
      shortcut={null}
      aria-label={t("talkmateUi.common.copy")}
      className="copy-toasts"
    >
      {({ type }) => (
        <Toast
          className={`toast confirm-toast${type === "error" ? " failure" : ""}`}
        >
          {type === "error" ? <ErrorCircleIcon /> : <CheckmarkIcon size={15} />}
          <ToastTitle className="min-w-0 truncate" />
          <ToastAction />
        </Toast>
      )}
    </ToastRegion>
  );
}
