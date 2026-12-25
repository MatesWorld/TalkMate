import { useEffect, useId, useRef } from "react";
import { SpinnerIcon } from "../icons/sf";
import { useTranslation } from "react-i18next";
import {
  ModalPanel,
  ModalTitle,
  PrimaryButton,
  SecondaryButton,
} from "../shared/dialogChrome";

type UpdateDialogProps = {
  /** The running version, shown while checking and when already current. */
  currentVersion: string;
  onDismiss: () => void;
} & (
  | {
      kind: "checking" | "upToDate" | "failed" | "installFailed";
      onRetry: () => void;
    }
  /** A manual check found an update that is still downloading. */
  | { kind: "downloading" }
  /** "Update & restart" did not install the downloaded update, which is
   * offered again. */
  | { kind: "notInstalled"; version: string; onInstall: () => void }
);

/**
 * Update results other than a ready update (see `UpdatePrompt`), laid out
 * like the app's other confirmation dialogs: title, one line of detail,
 * actions on the right.
 */
export function UpdateDialog(props: UpdateDialogProps) {
  const { t } = useTranslation();
  const titleId = useId();
  const descriptionId = useId();
  const kind = props.kind;
  const body = useRef<HTMLDivElement>(null);

  // The same panel moves between states, and the focused button of the old
  // state unmounts with it. Hand focus back to the panel so Escape and Tab
  // trapping keep working, as on first open.
  useEffect(() => {
    const panel = body.current?.closest<HTMLElement>("[role=dialog]");
    if (panel && !panel.contains(document.activeElement)) panel.focus();
  }, [kind]);

  const title = t(
    kind === "checking"
      ? "footer.checkingUpdates"
      : kind === "upToDate"
        ? "footer.upToDate"
        : kind === "failed"
          ? "footer.checkFailed"
          : kind === "installFailed" || kind === "notInstalled"
            ? "footer.updateFailed"
            : "footer.updateAvailableShort",
  );

  const description =
    props.kind === "notInstalled"
      ? t("footer.updateReadyMessage", { version: props.version })
      : props.kind === "downloading"
        ? t("footer.preparing")
        : props.kind === "failed" || props.kind === "installFailed"
          ? t("footer.checkFailedMessage")
          : props.kind === "upToDate"
            ? t("footer.upToDateMessage", { version: props.currentVersion })
            : props.currentVersion &&
              t("footer.installedVersion", {
                version: props.currentVersion,
              });

  return (
    <ModalPanel
      labelledBy={titleId}
      describedBy={descriptionId}
      onDismiss={props.onDismiss}
    >
      <div
        ref={body}
        aria-live="polite"
        aria-atomic="true"
        className="flex flex-col"
      >
        <div className="flex items-center gap-3">
          <ModalTitle id={titleId}>{title}</ModalTitle>
          {(kind === "checking" || kind === "downloading") && (
            <SpinnerIcon
              size={18}
              className="text-text-muted motion-safe:animate-spin"
            />
          )}
        </div>
        <p
          id={descriptionId}
          className="mt-2 min-h-[1.5em] text-body-sm text-text-secondary"
        >
          {description}
        </p>
      </div>
      <div className="flex justify-end gap-3">
        {kind === "checking" && (
          <SecondaryButton onClick={props.onDismiss}>
            {t("talkmateUi.common.cancel")}
          </SecondaryButton>
        )}
        {kind === "upToDate" && (
          <PrimaryButton className="min-w-24" onClick={props.onDismiss}>
            {t("common.ok")}
          </PrimaryButton>
        )}
        {kind === "downloading" && (
          <SecondaryButton onClick={props.onDismiss}>
            {t("footer.later")}
          </SecondaryButton>
        )}
        {(props.kind === "failed" || props.kind === "installFailed") && (
          <>
            <SecondaryButton onClick={props.onDismiss}>
              {t("common.close")}
            </SecondaryButton>
            <PrimaryButton onClick={props.onRetry}>
              {t("footer.tryAgain")}
            </PrimaryButton>
          </>
        )}
        {props.kind === "notInstalled" && (
          <>
            <SecondaryButton onClick={props.onDismiss}>
              {t("footer.later")}
            </SecondaryButton>
            <PrimaryButton onClick={props.onInstall}>
              {t("footer.updateAndRestart")}
            </PrimaryButton>
          </>
        )}
      </div>
    </ModalPanel>
  );
}
