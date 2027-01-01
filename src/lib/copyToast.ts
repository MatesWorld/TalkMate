import { createToaster } from "@ui-sdk/react/toast";
import { CONFIRM_TOAST_MS } from "@/components/ConfirmToast";
import i18n from "@/i18n";

/** The queue of the toast at the bottom centre of the window (CopyToaster). */
export const copyToaster = createToaster();

const COPIED = "copied";
const FAILED = "copy-failed";

/**
 * Runs `copy`, then says how it went at the bottom centre of the window, as
 * the floating cards do: "Copied" for a moment, or that it failed, with Try
 * again until it works or the user closes it.
 */
export async function copyWithToast(copy: () => Promise<unknown>) {
  try {
    await copy();
  } catch (error) {
    console.error("Could not copy:", error);
    copyToaster.dismiss(COPIED);
    copyToaster.error(i18n.t("overlay.failed"), {
      id: FAILED,
      duration: Infinity,
      action: {
        label: i18n.t("modelReadiness.retry"),
        dismiss: false,
        onAction: () => copyWithToast(copy),
      },
    });
    return;
  }
  copyToaster.dismiss(FAILED);
  copyToaster.success(i18n.t("talkmateUi.fallback.copied"), {
    id: COPIED,
    duration: CONFIRM_TOAST_MS,
  });
}
