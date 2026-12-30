import { useCallback, useEffect, useRef, useState } from "react";
import { commands } from "@/bindings";
import type { AiModelsStatus, ModelCard, ModelKind } from "@/bindings";
import { logInternalError } from "@/lib/internalLog";
import {
  clearFailedDownload,
  downloadAndUse,
  isWanted,
  modelInUse,
  readyCloudSpeech,
  planCleansUp,
  putInUse,
  setupModel,
  useAiModelsStore,
} from "@/stores/aiModelsStore";

/** Where getting the models ready stands. */
export interface SetupModels {
  /** The models are ready to dictate with. */
  ready: boolean;
  failed: boolean;
  /** 0–1: downloads own the first 90%, getting ready the rest. */
  progress: number;
  retry: () => void;
}

/** After asking for a speech model to be got ready, how long the status may
    take to say so. A model that was ready already never says it. */
const PREPARING_SHOWS_WITHIN_MS = 600;

/** The models setup gets ready: a speech model, and a cleanup model unless
    an AI plan cleans up or a returning user turned cleanup off. Ready cloud
    speech needs no speech model. Some providers also clean up. */
function setupModels(status: AiModelsStatus, returning: boolean): ModelCard[] {
  const api = readyCloudSpeech(status);
  const cleansUp =
    planCleansUp(status) ||
    api === "codex" ||
    api === "antigravity" ||
    (returning && status.cleanup === null) ||
    (api === "gemini_api" && status.cloud?.smart) ||
    (api === "openai_api" && status.cloud?.openai_realtime);
  const kinds: ModelKind[] = [];
  if (!api) kinds.push("speech");
  if (!cleansUp) kinds.push("text");
  return kinds
    .map((kind) => setupModel(status, kind))
    .filter((model) => model !== undefined);
}

/**
 * Gets the models ready while `active`: the Setup Assistant from its first
 * step after Welcome, so the user grants permissions meanwhile. A `returning`
 * user, sent to its Downloading screen for a missing model, gets only the
 * models still in use. It asks the app's
 * models to download the recommended speech and cleanup models, uses each
 * once it is there, and has the speech model got ready. On Windows and Linux that tests once which
 * device runs the model faster, which takes 5 to 30 s.
 *
 * Everything is read from the models' status, so a download keeps going, and
 * shows again, when this screen closes and reopens.
 */
export function useSetupModels(
  active: boolean,
  returning = false,
): SetupModels {
  const status = useAiModelsStore((state) => state.status);
  const failedDownloads = useAiModelsStore((state) => state.failedDownloads);
  // The speech model that was asked to get ready, and whether the status
  // has had time to say so.
  const asked = useRef<string | null>(null);
  const [prepared, setPrepared] = useState<string | null>(null);
  const [prepareFailed, setPrepareFailed] = useState(false);
  // Counts the retries, each of which gets the speech model ready again.
  const [attempt, setAttempt] = useState(0);
  // The models being put in use, so each is asked for once.
  const putting = useRef(new Set<string>());

  const models = status ? setupModels(status, returning) : [];
  const usesApi = status !== null && readyCloudSpeech(status) !== null;
  const inUse = (model: ModelCard) =>
    status !== null && modelInUse(status, model.kind) === model.id;
  const downloaded =
    (models.length > 0 || usesApi) &&
    models.every((model) => model.installed && inUse(model));
  const speech = models.find((model) => model.kind === "speech");
  const downloadFailed = models.some((model) =>
    failedDownloads.includes(model.id),
  );
  const failed = downloadFailed || prepareFailed;
  const ready =
    !failed &&
    downloaded &&
    (usesApi ||
      (speech !== undefined && prepared === speech.id && !speech.preparing));

  useEffect(() => {
    if (!active || !status || failed) return;
    for (const model of setupModels(status, returning)) {
      if (isWanted(model.id) || model.downloading != null) continue;
      if (!model.installed) void downloadAndUse(model.id, null, true);
      else if (
        modelInUse(status, model.kind) !== model.id &&
        !putting.current.has(model.id)
      ) {
        putting.current.add(model.id);
        void putInUse(model)
          .then((error) => {
            if (error) setPrepareFailed(true);
          })
          .catch((error) => {
            logInternalError("Could not activate the model", error);
            setPrepareFailed(true);
          })
          .finally(() => putting.current.delete(model.id));
      }
    }
  }, [active, status, failed, returning]);

  const speechId = downloaded ? speech?.id : undefined;
  useEffect(() => {
    const asking = `${speechId}:${attempt}`;
    if (!active || !speechId || failed || asked.current === asking) return;
    asked.current = asking;
    void (async () => {
      const result = await commands.prepareSpeechModel(speechId);
      if (result.status === "error") {
        logInternalError("Could not get the speech model ready", result.error);
        asked.current = null;
        setPrepareFailed(true);
        return;
      }
      await new Promise((resolve) =>
        setTimeout(resolve, PREPARING_SHOWS_WITHIN_MS),
      );
      setPrepared(speechId);
    })();
  }, [active, speechId, failed, attempt]);

  // The bar covers the models that were missing when setup first looked, so
  // one that was there already moves nothing. Each counts by its size, so the
  // bar moves at the download's pace.
  const missing = useRef<string[] | null>(null);
  if (active && status && missing.current === null)
    missing.current = models
      .filter((model) => !model.installed)
      .map((model) => model.id);
  const downloads = models.filter((model) =>
    missing.current?.includes(model.id),
  );
  const bytes = downloads.reduce((sum, model) => sum + model.bytes, 0);
  const received = downloads.reduce(
    (sum, model) =>
      sum + model.bytes * (model.installed ? 1 : (model.downloading ?? 0)),
    0,
  );
  const progress = ready
    ? 1
    : downloaded
      ? 0.95
      : bytes > 0
        ? (0.9 * received) / bytes
        : 0;

  const retry = useCallback(() => {
    for (const id of useAiModelsStore.getState().failedDownloads)
      clearFailedDownload(id);
    setPrepared(null);
    setPrepareFailed(false);
    setAttempt((count) => count + 1);
  }, []);
  return { ready, failed, progress, retry };
}
