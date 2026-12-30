import React, { useCallback } from "react";
import { useTranslation } from "react-i18next";
import { toast } from "@ui-sdk/react/toast";
import type { AiModelsError, CleanupStyle, Result } from "@/bindings";
import { commands } from "@/bindings";
import { useAiModelsStore } from "../../../stores/aiModelsStore";
import { Picker } from "../../shared/SettingsRows";

// The parts the AI Models screen is built from. Its rows are shared with
// ServeMate's page (`SettingsRows`).

/**
 * The words on a model come from the models' own data, in English. This
 * gives each in the app's language where TalkMate has it, and as it came
 * otherwise.
 */
export function useModelText() {
  const { t } = useTranslation();
  return useCallback(
    (text: string) =>
      t(`settings.aiModels.labels.${text}`, { defaultValue: text }),
    [t],
  );
}

type Outcome = Result<unknown, AiModelsError> | AiModelsError | null;

/** Runs a change and says so when it fails. Resolves to whether it worked. */
export function useRun(section: "aiModels" | "devices" = "aiModels") {
  const { t } = useTranslation();
  return useCallback(
    async (change: Promise<Outcome>) => {
      const outcome = await change;
      const error =
        outcome && "status" in outcome
          ? outcome.status === "error"
            ? outcome.error
            : null
          : outcome;
      if (!error) return true;
      toast.error(
        t(`settings.${section}.problems.${error.problem}`, {
          defaultValue: t(`settings.${section}.problems.failed`),
        }),
      );
      return false;
    },
    [t, section],
  );
}

/** The styles offered, least formal first. */
const CLEANUP_STYLES: CleanupStyle[] = ["semi_casual", "semi_formal", "formal"];

/**
 * The writing style of the cleanup in use. The styles are the app's own;
 * the models only keep the chosen one, and dictation writes in it. With
 * Automatic styling (on ServeMate's page), it is the style of Everything
 * else.
 */
export const StyleDropdown: React.FC = () => {
  const { t } = useTranslation();
  const run = useRun();
  const kept = useAiModelsStore((state) => state.status?.writing_style);
  // The old lowest style is no longer offered: it reads as the lowest one.
  const style =
    kept === "casual"
      ? "semi_casual"
      : (CLEANUP_STYLES.find((one) => one === kept) ?? "semi_formal");
  return (
    <Picker
      label={t("settings.general.cleanupStyle.label")}
      options={CLEANUP_STYLES.map((value) => ({
        value,
        label: t(`settings.general.cleanupStyle.options.${value}`),
      }))}
      value={style}
      onChange={(writing_style) =>
        void run(commands.changeAiModelsSettings({ writing_style }))
      }
    />
  );
};
