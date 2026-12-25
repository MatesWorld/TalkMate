import { useState } from "react";
import { useTranslation } from "react-i18next";
import { openUrl } from "@tauri-apps/plugin-opener";
import terms from "../../../LICENSE?raw";
import { useLicensing } from "../../hooks/useLicensing";
import { SecondaryButton } from "../shared/dialogChrome";
import { Dialog } from "../ui/Dialog";
import { SettingContainer } from "../ui/SettingContainer";

export function LicenceRow() {
  const { t } = useTranslation();
  const [open, setOpen] = useState(false);
  const status = useLicensing();
  return (
    <>
      <SettingContainer
        title={t("licence.title")}
        description={t("licence.summary")}
        grouped
      >
        <SecondaryButton
          size="compact"
          onClick={() => setOpen(true)}
          className="w-[172px]"
        >
          {t("settings.about.acknowledgments.view")}
        </SecondaryButton>
      </SettingContainer>
      <Dialog
        open={open}
        onOpenChange={setOpen}
        title={t("licence.title")}
        closeLabel={t("common.close")}
        footer={
          <SecondaryButton
            size="compact"
            onClick={() => openUrl("mailto:support@gettalkmate.com")}
          >
            {t("sidebar.supportEmail")}
          </SecondaryButton>
        }
      >
        {status?.state === "licensed" && (
          <p className="mb-3 text-caption text-text-primary">
            {t("licence.licensed")} · {status.key_masked}
          </p>
        )}
        <p className="select-text whitespace-pre-line text-supporting text-text-secondary">
          {terms}
        </p>
      </Dialog>
    </>
  );
}
