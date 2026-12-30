import React, { useEffect } from "react";
import { useTranslation } from "react-i18next";
import { toast } from "@ui-sdk/react/toast";
import { platform } from "@tauri-apps/plugin-os";
import {
  checkScreenRecordingPermission,
  requestScreenRecordingPermission,
} from "tauri-plugin-macos-permissions-api";
import {
  SpeechRows,
  CleanupRows,
  combined,
  api,
  brand,
} from "@/components/shared/CloudControls";
import { commands } from "@/bindings";
import { useSettingsStore } from "@/stores/settingsStore";
import {
  clearFailedDownload,
  clearSwitchError,
  dictationLanguageOptions,
  speechRoute,
  spokenLanguages,
  useAiModelsStore,
} from "../../../stores/aiModelsStore";
import { ExternalLinkIcon } from "../../icons/sf";
import { Button } from "../../shadcn/button";
import { selectTriggerClass } from "../../shadcn/select";
import { Row, Setting, Picker } from "../../shared/SettingsRows";
import { CleanupDropdown, SpeechDropdown } from "./ModelDropdowns";
import { LanguagesDropdown, languageNames } from "../../shared/LanguagesPicker";
import { SettingsGroup } from "../../ui/SettingsGroup";
import { StyleDropdown, useRun } from "./parts";

/** A dropdown's place while the models have not answered yet. */
const Waiting: React.FC = () => (
  <div
    aria-hidden
    className={`${selectTriggerClass} cursor-default opacity-40`}
  />
);

/**
 * Settings → AI Models: Speech and Cleanup, each a dropdown of the models
 * with their details beside the list, the writing style under Cleanup when
 * it follows one, then Advanced settings, which opens the
 * models' own page for the rest. It draws what the app's models report (see
 * `aiModelsStore`), which is in memory before Settings opens.
 *
 * On a computer connected to another one's models, the same screen shows
 * that computer's models, with a line that names it and a Disconnect. Other
 * devices are added, and the rest is set, on the computer that runs the
 * models, so those rows hide here.
 */
export const AiModelsSettings: React.FC = () => {
  const { t, i18n } = useTranslation();
  const run = useRun();
  const status = useAiModelsStore((state) => state.status);
  const previous = useSettingsStore((state) => state.settings?.cloud_speech);
  const cloud = status?.linked ? null : status?.cloud;
  const route = speechRoute(status, previous);
  const cloudSpeech = !!route && route !== "local";
  const locked = combined(
    route,
    status?.cloud?.smart,
    status?.cloud?.openai_realtime,
  );
  const pairedCleanup =
    !locked && status?.linked && status.cleanup && api(status.cleanup.provider);
  const contextAwareness =
    useSettingsStore((state) => state.settings?.screen_vocabulary) ?? true;
  const realtimeScreenImage =
    useSettingsStore((state) => state.settings?.realtime_screen_image) ?? false;
  const change = (
    values: Parameters<typeof commands.changeAiModelsSettings>[0],
  ) => {
    void run(commands.changeAiModelsSettings(values)).then(async (saved) => {
      if (
        saved &&
        values.cloud?.openai_realtime &&
        contextAwareness &&
        realtimeScreenImage
      ) {
        try {
          if (
            platform() === "macos" &&
            !(await checkScreenRecordingPermission())
          ) {
            await requestScreenRecordingPermission();
          }
        } catch {
          // Capture remains unavailable until macOS grants permission.
        }
      }
    });
  };
  const tip =
    locked && route !== "gemini_api"
      ? t(
          "settings.aiModels.cloud." +
            (route === "codex"
              ? "locked"
              : route === "openai_api"
                ? "realtimeLocked"
                : "gem"),
        )
      : undefined;
  const failed = useAiModelsStore((state) => state.failedDownloads);
  const switchError = useAiModelsStore((state) => state.switchError);
  const elsewhere = status?.linked || status?.unreachable;

  // A download that stopped is said once, then forgotten.
  useEffect(() => {
    for (const id of failed) {
      const model = status?.models.find((one) => one.id === id);
      if (!model || !clearFailedDownload(id)) continue;
      toast.error(t("settings.aiModels.downloadFailed", { name: model.name }));
    }
  }, [failed, status, t]);

  useEffect(() => {
    if (!switchError) return;
    toast.error(
      t(`settings.aiModels.problems.${switchError.problem}`, {
        defaultValue: t("settings.aiModels.problems.failed"),
      }),
    );
    clearSwitchError();
  }, [switchError, t]);

  // The local cleanup models only know English: say so when the user may
  // dictate in another language with the local speech model in use.
  const spoken = status ? spokenLanguages(status) : null;
  const offered = dictationLanguageOptions(status, previous) ?? [];
  const saved = status?.dictation_languages ?? ["en"];
  const known = saved.filter((code) => offered.includes(code));
  // Keep picks that belong to other models when changing this one.
  const picks = known.length
    ? known
    : [offered.includes("en") ? "en" : offered[0]];
  const base = known.length ? saved : [...saved, ...picks];
  const englishOnly =
    cloudSpeech ||
    spoken === null ||
    (spoken.length === 1 && spoken[0] === "en");

  return (
    <div className="flex flex-col gap-5">
      {status?.disconnected_by && !elsewhere && (
        <p className="-mb-1 px-1 text-[13px] text-text-muted">
          {t("settings.aiModels.disconnectedBy", {
            computer: status.disconnected_by,
          })}
        </p>
      )}
      {elsewhere && (
        <div className="-mb-1 flex items-center justify-between gap-3 px-1 text-[13px] text-text-muted">
          <span className="truncate">
            {status.unreachable
              ? t("settings.aiModels.notReachable", {
                  computer: status.unreachable,
                })
              : t("settings.aiModels.modelsOn", { computer: status.computer })}
          </span>
          <Button
            variant="link"
            size="inline"
            onClick={() => void run(commands.disconnectFromComputer())}
            className="-me-1.5 font-medium text-accent underline underline-offset-[3px]"
          >
            {t("settings.aiModels.devices.disconnect")}
          </Button>
        </div>
      )}
      <SettingsGroup title={t("settings.aiModels.cloud.transcription")}>
        <Setting
          row={
            <Row title={t("settings.aiModels.speech")}>
              {status ? <SpeechDropdown status={status} /> : <Waiting />}
            </Row>
          }
        >
          {cloudSpeech && (
            <SpeechRows
              route={route}
              provider={status?.text.find((p) => p.id === route)}
              cloud={cloud}
              change={change}
            />
          )}
        </Setting>
        {offered.length > 0 && (
          <Row title={t("settings.aiModels.dictationLanguages")}>
            <LanguagesDropdown
              key={`${route ?? "local"}:${status?.speech ?? ""}`}
              offered={offered}
              picks={picks}
              auto={!!status?.auto_detect_language || !known.length}
              names={languageNames(i18n.language)}
              text={{
                label: t("settings.aiModels.dictationLanguages"),
                autoDetect: t("settings.aiModels.autoDetect"),
                search: t("settings.search.placeholder"),
                noneFound: t("settings.aiModels.noLanguage"),
              }}
              onToggle={(code) =>
                change({
                  dictation_languages: picks.includes(code)
                    ? base.filter((one) => one !== code)
                    : [...base, code],
                })
              }
              onAuto={(on) =>
                change({
                  auto_detect_language: on,
                  ...(on ? {} : { dictation_languages: base }),
                })
              }
            />
          </Row>
        )}
      </SettingsGroup>
      <SettingsGroup title={t("settings.general.groups.cleanup")}>
        <Setting
          row={
            <Row
              title={t("settings.aiModels.cleanup")}
              help={tip}
              caption={
                pairedCleanup
                  ? t("settings.aiModels.pairedCleanup")
                  : englishOnly
                    ? undefined
                    : t("settings.general.aiTextCleanupEnglishOnly")
              }
            >
              {locked && route ? (
                <Picker
                  disabled
                  label={t("settings.aiModels.cleanup")}
                  value={route}
                  options={[{ value: route, label: brand(route) }]}
                  onChange={() => {}}
                />
              ) : status ? (
                <CleanupDropdown status={status} />
              ) : (
                <Waiting />
              )}
            </Row>
          }
        >
          {/* A local model that follows a style, a plan, or subscription speech. */}
          <CleanupRows
            locked={locked}
            route={route}
            provider={status?.text.find(
              (p) =>
                p.id === status.cleanup?.provider &&
                (!status.linked ||
                  !(p.id.endsWith("_api") || p.id === "codex")),
            )}
            model={status?.cleanup?.model}
            change={change}
          />
        </Setting>
        {(locked
          ? route === "codex" || route === "openai_api"
          : !pairedCleanup && status?.cleanup?.writing_style) && (
          <Row title={t("settings.general.cleanupStyle.label")}>
            <StyleDropdown />
          </Row>
        )}
      </SettingsGroup>
      {!elsewhere && (
        <SettingsGroup title={t("settings.general.groups.serveMate")}>
          <Row title={t("settings.aiModels.advanced")}>
            <Button
              size="row"
              disabled={!status}
              onClick={() => void run(commands.openAiModelsPage())}
            >
              {t("settings.aiModels.change")}
              <ExternalLinkIcon size={13} className="text-text-muted" />
            </Button>
          </Row>
        </SettingsGroup>
      )}
    </div>
  );
};
