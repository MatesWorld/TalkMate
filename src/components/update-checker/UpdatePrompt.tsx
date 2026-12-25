import { useId } from "react";
import { useTranslation } from "react-i18next";
import hillside from "@/assets/onboarding/meadow-welcome.webp";
import { ModalPanel, PrimaryButton } from "../shared/dialogChrome";

/**
 * The prompt for an update that is downloaded and verified: the Hillside
 * picture edge to edge, two centred lines and the two answers. It names no
 * version and lists no changes. Closing it any way is "Not now". It can
 * appear on its own, so no button starts focused: a stray Enter must not
 * restart the app.
 */
export function UpdatePrompt({
  onNotNow,
  onInstall,
}: {
  onNotNow: () => void;
  onInstall: () => void;
}) {
  const { t } = useTranslation();
  const titleId = useId();
  const descriptionId = useId();
  return (
    <ModalPanel
      labelledBy={titleId}
      describedBy={descriptionId}
      onDismiss={onNotNow}
      width={440}
      padded={false}
    >
      {/* The square picture at the panel's full width, showing the band
          from the hilltops down to the daisies. */}
      <div
        aria-hidden
        className="h-[236px] shrink-0 bg-[length:440px_auto] bg-[position:center_-128px] bg-no-repeat"
        style={{ backgroundImage: `url(${hillside})` }}
      />
      <div className="px-5 pt-5 text-center">
        <h2 id={titleId} className="text-heading-2 text-balance">
          {t("footer.updateAvailableShort")}
        </h2>
        <p
          id={descriptionId}
          className="mt-2 text-body-md text-balance text-text-secondary"
        >
          {t("footer.updateReadyWhenYouAre")}
        </p>
      </div>
      <div className="flex flex-wrap justify-center gap-2 px-5 pt-6 pb-5">
        <button
          type="button"
          onClick={onNotNow}
          className="min-h-9 cursor-pointer rounded-md px-4 py-1.5 text-button text-text-primary transition-[background-color,scale] duration-100 hover:bg-overlay-hover active:scale-[0.97]"
        >
          {t("talkmateUi.common.notNow")}
        </button>
        <PrimaryButton onClick={onInstall}>
          {t("footer.updateAndRestart")}
        </PrimaryButton>
      </div>
    </ModalPanel>
  );
}
