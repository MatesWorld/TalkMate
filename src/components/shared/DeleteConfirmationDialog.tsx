import React, { useId } from "react";
import { useTranslation } from "react-i18next";
import {
  DangerButton,
  ModalPanel,
  ModalTitle,
  SecondaryButton,
} from "./dialogChrome";

/**
 * The native delete confirmation: what goes, and what stops happening. Callers
 * supply both sentences so the wording stays specific to what is being
 * deleted.
 */
export const DeleteConfirmationDialog: React.FC<{
  title: string;
  message: string;
  onCancel: () => void;
  onConfirm: () => void;
}> = ({ title, message, onCancel, onConfirm }) => {
  const { t } = useTranslation();
  const titleId = useId();

  return (
    <ModalPanel labelledBy={titleId} onDismiss={onCancel}>
      <ModalTitle id={titleId}>{title}</ModalTitle>
      <p className="text-[15px] text-text-secondary">{message}</p>
      <div className="flex justify-end gap-3 pt-1">
        <SecondaryButton onClick={onCancel}>
          {t("talkmateUi.common.cancel")}
        </SecondaryButton>
        <DangerButton autoFocus onClick={onConfirm}>
          {t("talkmateUi.collection.confirmDelete")}
        </DangerButton>
      </div>
    </ModalPanel>
  );
};
