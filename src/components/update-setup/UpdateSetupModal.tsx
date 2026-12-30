import { useLayoutEffect } from "react";
import { useTranslation } from "react-i18next";
import { useDictationReadiness } from "@/hooks/useDictationReadiness";
import { Dialog } from "../ui/Dialog";
import { PrimaryButton } from "../shared/dialogChrome";
import { SewingHoop } from "./SewingHoop";

/** Shows the app setting itself up after an update: it follows model
 * readiness without saying what's happening behind the scenes. Closing the
 * modal early leaves setup running. */
export function UpdateSetupModal({ onClose }: { onClose: () => void }) {
  const { t } = useTranslation();
  const { status, retry } = useDictationReadiness();
  // The footer button hides while preparing.
  const busy = status === "preparing";

  // If the footer button had focus, keep focus in the dialog while it's busy
  // so Escape and Tab still work.
  useLayoutEffect(() => {
    if (!busy) return;
    const focused = document.activeElement;
    if (focused instanceof HTMLElement && focused.dataset.setupAction)
      focused.closest<HTMLElement>("[role=dialog]")?.focus();
  }, [busy]);

  const title = {
    preparing: t("updateSetup.title"),
    ready: t("updateSetup.finished"),
    failed: t("modelReadiness.failed"),
  }[status];

  return (
    <Dialog
      open
      title={title}
      closeLabel={t("common.close")}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      width={360}
      footer={
        status === "failed" ? (
          <PrimaryButton data-setup-action="retry" onClick={() => void retry()}>
            {t("modelReadiness.retry")}
          </PrimaryButton>
        ) : (
          // Hidden, not absent, while preparing, so the dialog doesn't grow.
          <PrimaryButton
            data-setup-action="done"
            onClick={onClose}
            className={status === "ready" ? "" : "invisible"}
          >
            {t("talkmateUi.common.done")}
          </PrimaryButton>
        )
      }
    >
      <SewingHoop status={status} />
    </Dialog>
  );
}
