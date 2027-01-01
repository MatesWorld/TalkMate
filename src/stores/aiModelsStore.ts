import { create } from "zustand";
import { commands, events } from "@/bindings";
import type {
  AiModelsError,
  AiModelsStatus,
  CloudSpeech,
  ModelCard,
  ModelKind,
  Result,
} from "@/bindings";
import { useSettingsStore } from "./settingsStore";

interface AiModelsStore {
  /** Everything the AI Models screen shows, as the app last heard it. Null
      until the models first answer after the app starts. */
  status: AiModelsStatus | null;
  /** The ids of the models whose download stopped before it finished. */
  failedDownloads: string[];
  /** Error from automatically putting a finished download into use. */
  switchError: AiModelsError | null;
  /** Counts the changes to the wanted downloads, so a screen that shows
      them draws again. */
  wantedChanges: number;
}

export const useAiModelsStore = create<AiModelsStore>(() => ({
  status: null,
  failedDownloads: [],
  switchError: null,
  wantedChanges: 0,
}));

export const useCanWrite = () =>
  useAiModelsStore(({ status }) => status?.can_write === true);

/** Settles once the models' status is as `wanted` says, or after
    `withinMs`. */
export function untilAiModels(
  wanted: (status: AiModelsStatus) => boolean,
  withinMs: number,
): Promise<void> {
  return waitForModels(withinMs, wanted).then(() => {});
}

/** The text provider that runs a cleanup model on the computer. */
export const LOCAL_PROVIDER = "local";
/** The Codex provider, usable for text cleanup or one-pass speech dictation. */
export const CODEX_PROVIDER = "codex";

let following = false;

/**
 * Keeps the store in step with the app's models from now on. Called once
 * when a window starts, so Settings opens with the status already there.
 */
export function followAiModels() {
  if (following) return;
  following = true;
  const show = (status: AiModelsStatus) => {
    useAiModelsStore.setState({ status });
    settleDownloads();
  };
  void events.aiModelsStatus.listen((event) => show(event.payload));
  // The status so far. One that came since is newer.
  void commands.getAiModels().then((status) => {
    if (status && !useAiModelsStore.getState().status) show(status);
  });
}

/** The first status, or null when the models do not answer in `withinMs`. */
export function firstAiModels(
  withinMs: number,
): Promise<AiModelsStatus | null> {
  return waitForModels(withinMs, () => true);
}

function waitForModels(
  withinMs: number,
  wanted: (status: AiModelsStatus) => boolean,
): Promise<AiModelsStatus | null> {
  const now = useAiModelsStore.getState().status;
  if (now && wanted(now)) return Promise.resolve(now);
  return new Promise((resolve) => {
    const done = (status: AiModelsStatus | null) => {
      clearTimeout(timer);
      stop();
      resolve(status);
    };
    const stop = useAiModelsStore.subscribe(({ status }) => {
      if (status && wanted(status)) done(status);
    });
    const timer = setTimeout(() => done(null), withinMs);
  });
}

export const modelsOfKind = (status: AiModelsStatus, kind: ModelKind) =>
  status.models.filter((model) => model.kind === kind);

/** The id of the model of `kind` in use, if one on the computer is. */
export const modelInUse = (status: AiModelsStatus, kind: ModelKind) =>
  kind === "speech"
    ? status.speech
    : status.cleanup?.provider === LOCAL_PROVIDER
      ? status.cleanup.model
      : null;

/** Whether an AI plan cleans up, which needs no model on the computer. */
export const planCleansUp = (status: AiModelsStatus) =>
  status.cleanup != null && status.cleanup.provider !== LOCAL_PROVIDER;

/** What transcribes in place of a local model, unless null or "local". A
    paired computer lends its API, never its plans, and this computer's own
    plan comes before it. Matches `AiModelsStatus::cloud`. */
export function speechRoute(
  status: AiModelsStatus | null,
  previous?: CloudSpeech | null,
) {
  const route = status?.cloud?.speech;
  if (!status?.linked) return route ?? previous;
  return previous ?? (route?.endsWith("_api") ? route : null);
}

/** The API a paired computer lends for speech, while it is what transcribes
    here. Its owner chose it, so no speech model is missing. */
export function pairedSpeechApi(
  status: AiModelsStatus,
  previous?: CloudSpeech | null,
) {
  const route = speechRoute(status, previous);
  return status.linked && route?.endsWith("_api") ? route : null;
}

/** The paired computer's API that does this `kind` of work here, with that
    computer's name; null when none does. Only its owner can choose it again,
    so only a model picked while it is in use may replace it. */
export function pairedApi(kind: ModelKind): string | null {
  const { status } = useAiModelsStore.getState();
  if (!status?.linked) return null;
  const cleanup = status.cleanup?.provider;
  const id =
    kind === "speech"
      ? pairedSpeechApi(
          status,
          useSettingsStore.getState().settings?.cloud_speech,
        )
      : cleanup?.endsWith("_api")
        ? cleanup
        : null;
  return id ? `${status.computer}/${id}` : null;
}

/**
 * Languages TalkMate can pass as OpenAI speech hints (matching
 * `talkmate_core::recognition::speech_languages`).
 */
const OPENAI_LANGUAGES = [
  "en",
  "zh",
  "yue",
  "ar",
  "de",
  "fr",
  "es",
  "pt",
  "id",
  "it",
  "ko",
  "ru",
  "th",
  "vi",
  "ja",
  "tr",
  "hi",
  "ms",
  "nl",
  "sv",
  "da",
  "fi",
  "pl",
  "cs",
  "fa",
  "el",
  "ro",
  "hu",
  "mk",
  "bg",
  "hr",
  "et",
  "lv",
  "lt",
  "mt",
  "sk",
  "sl",
  "uk",
] as const;

/** Local multilingual speech models and OpenAI API speech offer a language picker. */
export function dictationLanguageOptions(
  status: AiModelsStatus | null,
  previous: CloudSpeech | null | undefined,
) {
  const route = speechRoute(status, previous);
  if (!status) return null;
  if (route === "openai_api") {
    return [...OPENAI_LANGUAGES];
  }
  if (route && route !== "local") return null;
  const languages = status.models.find(
    (model) => model.id === status.speech,
  )?.languages;
  return languages && languages.length > 1 ? languages : null;
}

/**
 * The languages the user dictates in with the speech model in use, as the
 * models keep them: the model's one language, or the picks it knows; empty
 * means any, as with Auto-detect on. Null while no speech model is in use.
 * Matches `Selection::spoken_languages`, which dictation follows.
 */
export function spokenLanguages(status: AiModelsStatus): string[] | null {
  const speech = status.models.find((model) => model.id === status.speech);
  if (!speech) return null;
  const known = speech.languages ?? [];
  if (known.length === 1) return known;
  if (status.auto_detect_language) return [];
  // A status from before the list is English.
  const picked = status.dictation_languages ?? ["en"];
  return picked.filter((code) => known.includes(code));
}

/**
 * The model of `kind` that setup gets ready: the one in use, else one that is
 * already downloaded, else the recommended one.
 */
export function setupModel(
  status: AiModelsStatus,
  kind: ModelKind,
): ModelCard | undefined {
  const models = modelsOfKind(status, kind);
  const inUse = modelInUse(status, kind);
  return (
    models.find((model) => model.id === inUse) ??
    models.find((model) => model.recommended && model.installed) ??
    models.find((model) => model.installed) ??
    models.find((model) => model.recommended)
  );
}

/** A ready cloud route needs no local speech model during setup. */
export function readyCloudSpeech(status: AiModelsStatus) {
  const route = speechRoute(status);
  return pairedSpeechApi(status) ||
    (route &&
      route !== "local" &&
      status.text.some(
        (p) =>
          p.id === route &&
          p.ready &&
          (p.dictation_model || p.id.endsWith("_api")),
      ))
    ? route
    : null;
}

/** What a returning user has to download before dictating: the speech model
    (and maybe the cleanup model too), only the cleanup model, or nothing.
    With nothing chosen to clean up, cleanup is off: nothing is missing. */
export function missingModels(
  status: AiModelsStatus,
): "speech" | "cleanup" | null {
  const installed = (kind: ModelKind) => {
    const inUse = modelInUse(status, kind);
    return status.models.some((model) => model.id === inUse && model.installed);
  };
  const route = readyCloudSpeech(status);
  if (!route && !installed("speech")) return "speech";
  if (
    route === "codex" ||
    route === "antigravity" ||
    (route === "gemini_api" && status.cloud?.smart) ||
    (route === "openai_api" && status.cloud?.openai_realtime)
  )
    return null;
  return status.cleanup === null || planCleansUp(status) || installed("text")
    ? null
    : "cleanup";
}

const failure = (result: Result<unknown, AiModelsError>) =>
  result.status === "error" ? result.error : null;

/** A waiting download must not replace the user's newer speech choice. */
export async function setCloudSpeech(
  provider: CloudSpeech | null,
): Promise<AiModelsError | null> {
  const error = failure(await commands.changeCloudSpeech(provider));
  if (error) return error;
  if (provider) forgetWanted("speech");
  useSettingsStore.setState(({ settings }) => ({
    settings: settings && {
      ...settings,
      cloud_speech:
        provider === "codex" || provider === "antigravity" ? provider : null,
    },
  }));
  return null;
}

/** Uses a downloaded model from now on. A speech model is also got ready, so
    the first dictation does not wait for it. Switching to a real local speech
    model turns off subscription speech only after the speech model switch
    succeeds, restoring the previous cleanup choice. `replaces` is the
    `pairedApi` the user picked the model over. Any other stays, and the model
    is not used: its owner chose it since, or nobody picked the model. */
export async function putInUse(
  model: ModelCard,
  replaces: string | null = null,
): Promise<AiModelsError | null> {
  if (pairedApi(model.kind) !== replaces) return null;
  forgetWanted(model.kind);
  if (model.kind === "text")
    return failure(
      await commands.changeAiModelsSettings({
        cleanup_provider: LOCAL_PROVIDER,
        cleanup_model: model.id,
      }),
    );
  const switched = failure(
    await commands.changeAiModelsSettings({
      speech_model: model.id,
      ...(replaces && { cloud: { speech: "local" } }),
    }),
  );
  if (switched) return switched;
  const { status } = useAiModelsStore.getState();
  if (
    useSettingsStore.getState().settings?.cloud_speech ||
    (!status?.linked && status?.cloud?.speech)
  ) {
    const disabled = await setCloudSpeech(null);
    if (disabled) return disabled;
  }
  return failure(await commands.prepareSpeechModel(model.id));
}

/** How long a download may take to show in the status before it counts as
    stopped. The status follows a change within a third of a second. */
const DOWNLOAD_GRACE_MS = 2000;

/** The downloads this window asked for, each used once it is there. `seen`
    is whether the status has shown it running, `replaces` as for `putInUse`. */
type Wanted = {
  setup: boolean;
  askedAt: number;
  seen: boolean;
  replaces: string | null;
};
const wanted = new Map<string, Wanted>();

/** Wants a model's download, or no longer does, and says so to the screens. */
function want(id: string, download?: Wanted) {
  if (download) wanted.set(id, download);
  else if (!wanted.delete(id)) return;
  useAiModelsStore.setState(({ wantedChanges }) => ({
    wantedChanges: wantedChanges + 1,
  }));
}

const setFailed = (id: string, failed: boolean) =>
  useAiModelsStore.setState(({ failedDownloads }) => ({
    failedDownloads: failed
      ? [...failedDownloads.filter((one) => one !== id), id]
      : failedDownloads.filter((one) => one !== id),
  }));

/** Looks at the wanted downloads again: a finished one is put in use, and one
    that neither runs nor finished has stopped. */
function settleDownloads() {
  const { status } = useAiModelsStore.getState();
  if (!status) return;
  for (const [id, download] of wanted) {
    const model = status.models.find((one) => one.id === id);
    if (model?.downloading != null) {
      download.seen = true;
    } else if (model?.installed) {
      want(id);
      // Setup checks the current route again and handles activation failures.
      if (download.setup) continue;
      void putInUse(model, download.replaces).then((error) => {
        if (error) useAiModelsStore.setState({ switchError: error });
      });
    } else if (
      !model ||
      download.seen ||
      Date.now() - download.askedAt > DOWNLOAD_GRACE_MS
    ) {
      want(id);
      setFailed(id, true);
    }
  }
}

/** Whether this window asked for the model's download and still waits. */
export const isWanted = (id: string) => wanted.has(id);

/** Draws the component again when the wanted downloads change. */
export const useWantedDownloads = () =>
  useAiModelsStore((state) => state.wantedChanges);

/** Forgets the wanted downloads of `kind`: a newer choice is the one that
    counts. They go on, and are there to use. */
function forgetWanted(kind: ModelKind) {
  const { status } = useAiModelsStore.getState();
  for (const id of wanted.keys())
    if (status?.models.find((one) => one.id === id)?.kind === kind) want(id);
}

/** Downloads a model and uses it once it is there: whoever asks for a model
    wants it, over any other of its kind asked for before. A download that
    runs already is only wanted again. Its progress comes with the status.
    `replaces` as for `putInUse`, when the user picked the model. */
export async function downloadAndUse(
  id: string,
  replaces: string | null = null,
  setup = false,
) {
  const model = useAiModelsStore
    .getState()
    .status?.models.find((one) => one.id === id);
  if (model) forgetWanted(model.kind);
  setFailed(id, false);
  const running = model?.downloading != null;
  want(id, { setup, askedAt: Date.now(), seen: running, replaces });
  if (running) return;
  if (failure(await commands.downloadAiModel(id))) {
    want(id);
    setFailed(id, true);
    return;
  }
  setTimeout(settleDownloads, DOWNLOAD_GRACE_MS + 100);
}

/** Stops a model's download. */
export function cancelDownload(id: string) {
  want(id);
  return commands.removeAiModel(id, false, false);
}

/** Forgets that a download stopped, and says whether the user is still to be
    told. Settings and What's New can both be open: the first one tells. */
export function clearFailedDownload(id: string) {
  const untold = useAiModelsStore.getState().failedDownloads.includes(id);
  setFailed(id, false);
  return untold;
}

/** Forgets an automatic post-download switch error once shown. */
export const clearSwitchError = () =>
  useAiModelsStore.setState({ switchError: null });

/** Turns AI Text Cleanup off: nothing cleans up until another choice, not
    even a cleanup model still downloading. */
export function turnCleanupOff() {
  forgetWanted("text");
  return commands.changeAiModelsSettings({
    cleanup_provider: "",
    cleanup_model: "",
  });
}

/** Cleans up with one of the user's AI plans, over a cleanup model still
    downloading. */
export function cleanWithPlan(provider: string) {
  forgetWanted("text");
  return commands.changeAiModelsSettings({ cleanup_provider: provider });
}

let connecting: Promise<unknown> = Promise.resolve();

/** Uses `id`, a provider the user just connected in setup, for all it can do.
    One that transcribes does so, and where it cleans up in the same pass it
    does that too. Speech stays on the computer with the rest: ChatGPT's and
    Claude's plans take no audio, and Codex is slower at it than the local
    models. Cleanup is also set apart from speech, so it stays when speech
    goes back to the computer.

    One runs at a time, so two choices never mix. One the user has left before
    its turn (`wanted`) changes nothing. */
export function connectProvider(
  id: string,
  wanted: () => boolean,
): Promise<AiModelsError | null> {
  const turn = connecting.then(() => (wanted() ? useFor(id) : null));
  connecting = turn.catch(() => {});
  return turn;
}

async function useFor(id: string): Promise<AiModelsError | null> {
  forgetWanted("text");
  const { status } = useAiModelsStore.getState();
  const before = speechRoute(
    status,
    useSettingsStore.getState().settings?.cloud_speech,
  );
  const transcribes =
    id === "openai_api" ||
    id === "gemini_api" ||
    (id === "antigravity" &&
      !!status?.text.find((provider) => provider.id === id)?.dictation_model);
  const speech = await setCloudSpeech(transcribes ? (id as CloudSpeech) : null);
  if (speech) return speech;
  // Last, because setup shows the provider as connected once it cleans up.
  const cleanup = failure(
    await commands.changeAiModelsSettings({
      cleanup_provider: id,
      ...(id === "openai_api" && {
        cloud: { openai_realtime: true, openai_batch: false },
      }),
      ...(id === "gemini_api" && {
        cloud: { smart: true, gemini_batch: false },
      }),
    }),
  );
  if (cleanup)
    await setCloudSpeech(
      before && before !== "local" ? (before as CloudSpeech) : null,
    );
  return cleanup;
}
