import { useCallback, useEffect, useState } from "react";
import { unwrapCommand } from "@/lib/commandResult";
import { commands } from "@/bindings";
import { useRecordingErrors } from "@/hooks/useRecordingErrors";
import { useSettingsStore } from "@/stores/settingsStore";
import { syncThemeFromSettings } from "@/lib/utils/theme";
import { syncLanguageFromSettings } from "@/i18n";
import { useSettings } from "@/hooks/useSettings";
import { useWindowPresentation } from "@/hooks/useWindowPresentation";
import { AppToaster } from "../AppToaster";
import OnboardingWizard from "./OnboardingWizard";
import "../../App.css";

export default function SetupWindow() {
  useSettings();
  const { presentation, isCurrent } = useWindowPresentation();
  const id = presentation?.id;
  const [preparedId, setPreparedId] = useState<number>();
  useRecordingErrors(presentation?.setup_step != null);
  useEffect(() => {
    if (presentation?.setup_step == null) return;
    let cancelled = false;
    void Promise.all([
      useSettingsStore.getState().refreshSettings(),
      syncThemeFromSettings(),
      syncLanguageFromSettings(),
    ]).finally(() => {
      if (!cancelled && isCurrent(presentation.id))
        setPreparedId(presentation.id);
    });
    return () => {
      cancelled = true;
    };
  }, [presentation?.id, isCurrent]);
  const ownsWindow = useCallback(
    () => id !== undefined && isCurrent(id),
    [id, isCurrent],
  );
  const ready = useCallback(() => {
    if (id !== undefined) return commands.windowContentReady(id);
  }, [id]);

  return (
    <>
      <AppToaster />
      {presentation?.setup_step != null && preparedId === presentation.id && (
        <OnboardingWizard
          key={presentation.id}
          initialStep={presentation.setup_step}
          isCurrent={ownsWindow}
          onReady={ready}
          onComplete={async (practiced) => {
            unwrapCommand(
              await commands.finishSetupWindow(presentation.id, practiced),
            );
          }}
        />
      )}
    </>
  );
}
