import React, { useEffect, useId, useMemo, useState } from "react";
import { useTranslation } from "react-i18next";
import { toast } from "@ui-sdk/react/toast";
import { openUrl } from "@tauri-apps/plugin-opener";
import {
  brand,
  available,
  api,
  useRoutes,
  Fast,
  KeyField,
  KeyDialog,
} from "@/components/shared/CloudControls";
import { commands } from "@/bindings";
import type {
  CloudSpeech,
  AiModelsStatus,
  ModelCard,
  ProviderInstall,
  TextProvider,
} from "@/bindings";
import {
  cancelDownload,
  cleanWithPlan,
  CODEX_PROVIDER,
  downloadAndUse,
  isWanted,
  untilAiModels,
  useAiModelsStore,
  useWantedDownloads,
  LOCAL_PROVIDER,
  pairedApi,
  putInUse,
  setCloudSpeech,
  speechRoute,
  turnCleanupOff,
} from "../../../stores/aiModelsStore";
import { useSettingsStore } from "@/stores/settingsStore";
import {
  DownloadIcon,
  ExternalLinkIcon,
  RefreshIcon,
  SignOutIcon,
} from "../../icons/sf";
import { Button } from "../../shadcn/button";
import {
  DangerButton,
  fieldChrome,
  ModalPanel,
  ModalTitle,
  SecondaryButton,
} from "../../shared/dialogChrome";
import { languageNames } from "../../shared/LanguagesPicker";
import { Dialog } from "../../ui/Dialog";
import {
  LanguageList,
  ModelAction,
  ModelDetails,
  ModelDropdown,
  ModelMeters,
  modelTag,
  percent,
  shownDay,
  type Extra,
  type Meter,
  type ModelMark,
} from "../../shared/ModelDropdown";
import {
  deleteKey,
  deleteWithUndo,
  isBeingDeleted,
  keepItem,
  useHiddenDeletes,
} from "@/lib/undoDelete";
import { useModelText, useRun } from "./parts";

// The Speech and Cleanup dropdowns, as on ServeMate's page: the list, the
// details of the model under the pointer beside it, and for a speech model
// its languages beside those. They draw the models' status and pass each
// choice to `aiModelsStore`.

/** The choice that turns cleanup off. */
const OFF = "off";
/** The choice that opens the models' own page, which has every model. */
const MORE = "more-models";
/** Each plan by the name its owner knows it by: product names, the same in
    every language. */
const planName = (provider: TextProvider) =>
  brand(provider.id) === provider.id ? provider.name : brand(provider.id);

/** Providers backed by an installed CLI harness that supports install/upgrade. */
const CLI_PROVIDERS = new Set([CODEX_PROVIDER, "claude_code", "antigravity"]);

/** Ordered local meters kept in the Speech dropdown. */
const SPEECH_METER_ORDER = ["Speed", "Accuracy", "Languages"] as const;

// Approximate relative cleanup speeds on short inputs:
// local warm runs measured Emberon-2 (~40 ms) and S1-mini (~52 ms);
// MiniDictate 01, a fine-tune of S1-mini, runs at S1-mini's speed;
// direct ChatGPT (~2 s), Codex (~4.5 s); Claude Code and Antigravity use
// the ~2 s chat provider estimate in src-tauri/src/actions.rs.
const LOCAL_CLEANUP_SPEED: Record<string, { value: number; noteKey: string }> =
  {
    emberon_2: { value: 5, noteKey: "settings.aiModels.speedNotes.emberon2" },
    minidictate_01: {
      value: 4,
      noteKey: "settings.aiModels.speedNotes.s1Mini",
    },
    s1_mini: { value: 4, noteKey: "settings.aiModels.speedNotes.s1Mini" },
  };
const PLAN_CLEANUP_SPEED: Record<string, { value: number; noteKey: string }> = {
  chatgpt: { value: 2, noteKey: "settings.aiModels.speedNotes.chatgpt" },
  codex: { value: 1, noteKey: "settings.aiModels.speedNotes.codex" },
  claude_code: { value: 2, noteKey: "settings.aiModels.speedNotes.chatPlan" },
  antigravity: { value: 2, noteKey: "settings.aiModels.speedNotes.chatPlan" },
};

// Relative five-dot estimates for GPT-6.3 Astra Speech from LibriSpeech
// testing on 2026-12-14 (10 short English clips, ~4.6 s, 2 word errors in
// 143 words; slower than local models, matched or better English accuracy).
const CODEX_SPEECH_SPEED = 1;
const CODEX_SPEECH_ACCURACY = 5;

// Verified with GPT-6.3 Astra via the live Codex harness on public
// LibriSpeech and Piper audio (2026-12-14). Examples only, not a complete list.
const CODEX_TESTED_LANGUAGES = [
  "en",
  "es",
  "fr",
  "de",
  "it",
  "pt",
  "zh",
  "ru",
  "ar",
  "nl",
  "pl",
  "tr",
  "el",
  "vi",
  "ja",
] as const;

function selectMeters(
  meters: ModelCard["meters"],
  order: readonly string[],
): Meter[] {
  const byLabel = new Map((meters ?? []).map((meter) => [meter.label, meter]));
  return order.flatMap((label) => {
    const meter = byLabel.get(label);
    return meter ? [meter] : [];
  });
}

function localCleanupMeters(
  model: ModelCard,
  t: (key: string) => string,
): Meter[] {
  if (model.id.startsWith("custom-")) return [];
  const reportedSpeed = model.meters?.find((meter) => meter.label === "Speed");
  const knownSpeed = LOCAL_CLEANUP_SPEED[model.id];
  const speed: Meter = reportedSpeed
    ? { label: "Speed", value: reportedSpeed.value }
    : knownSpeed
      ? { label: "Speed", value: knownSpeed.value, note: t(knownSpeed.noteKey) }
      : { label: "Speed", value: "Varies" };
  const listsMeter = model.meters?.find(
    (meter) => meter.label === "Makes lists",
  )?.value;
  const supportsLists =
    typeof listsMeter === "boolean"
      ? listsMeter
      : typeof listsMeter === "number"
        ? listsMeter > 0
        : false;
  const styleMeter = model.meters?.find(
    (meter) => meter.label === "Writing style",
  )?.value;
  const supportsStyle =
    typeof styleMeter === "boolean" ? styleMeter : !!model.writing_style;
  return [
    speed,
    { label: "Makes lists", value: supportsLists },
    { label: "Writing style", value: supportsStyle },
  ];
}

function planCleanupMeters(
  providerId: string,
  writingStyle: boolean,
  t: (key: string) => string,
): Meter[] {
  const knownSpeed = PLAN_CLEANUP_SPEED[providerId];
  const speed: Meter = knownSpeed
    ? { label: "Speed", value: knownSpeed.value, note: t(knownSpeed.noteKey) }
    : { label: "Speed", value: "Varies" };
  return [
    speed,
    { label: "Makes lists", value: true },
    { label: "Writing style", value: writingStyle },
  ];
}

const needsCompactTrigger = (label: string | null) =>
  !!label && label.length >= 17;

/** True when a CLI should offer an upgrade: always true if `latest` is unknown
    so the user can still trigger a backend upgrade, and semver-aware when both
    versions are reported. */
function needsUpdate(
  version: string | null | undefined,
  latest: string | null | undefined,
): boolean {
  const target = latest?.trim().replace(/^v/i, "");
  if (!target) return true;
  const current = version?.trim().replace(/^v/i, "");
  if (!current) return true;
  if (current === target) return false;
  const semver = /^(\d+)\.(\d+)\.(\d+)(?:-(.+))?$/;
  const a = semver.exec(current);
  const b = semver.exec(target);
  if (!a || !b) return true;
  for (const index of [1, 2, 3]) {
    const diff = Number(b[index]) - Number(a[index]);
    if (diff !== 0) return diff > 0;
  }
  if (a[4] && !b[4]) return true;
  if (!a[4] && b[4]) return false;
  return a[4] !== b[4];
}

/** How far a model's download is, 0 to 1; null when none runs. */
const downloading = (model: ModelCard) =>
  model.downloading ?? (isWanted(model.id) ? 0 : null);

/** The key of a model's waiting delete. The paired computer's models have
    keys of their own: the same model can be on both computers. */
const modelKey = (id: string, paired: boolean) =>
  deleteKey(paired ? "paired-model" : "model", id);
/** Whether the models shown now are the paired computer's. */
const showsPaired = () => !!useAiModelsStore.getState().status?.linked;

/** The models as the dropdowns show them: one that waits to be deleted
    shows as not on this computer. */
function useShownModels(status: AiModelsStatus, kind: ModelCard["kind"]) {
  const { models } = status;
  const hidden = useHiddenDeletes();
  return models
    .filter((model) => model.kind === kind)
    .map((model) =>
      hidden.has(modelKey(model.id, !!status.linked))
        ? { ...model, installed: false }
        : model,
    );
}

/** A model's mark in a list: how far its download is, a tick when it is in
    use, or a download mark when it is not here yet. */
function markOf(model: ModelCard, inUse: boolean): ModelMark {
  const part = downloading(model);
  if (part != null) return part;
  if (inUse) return "in-use";
  return model.installed ? null : "download";
}

/** The models a list shows: TalkMate's own few and those newer (the app
    marks them `talkmate`), and the one in use or asked for; the others are
    chosen on the models' own page. A server that lists none of TalkMate's
    has none marked, so all show. */
function listed(models: ModelCard[], inUse: ModelCard | undefined) {
  if (!models.some((model) => model.talkmate)) return models;
  return models.filter(
    (model) => model.talkmate || model === inUse || isWanted(model.id),
  );
}

/** The row that opens the models' own page, for the models a list leaves
    out. That page opens on the computer that runs them: another computer's
    shows none. */
function useMoreModels(status: AiModelsStatus, shown: number, all: number) {
  const { t } = useTranslation();
  const run = useRun();
  const here = !status.linked && !status.unreachable;
  return {
    items:
      here && shown < all
        ? [
            {
              id: MORE,
              name: t("settings.aiModels.moreModels"),
              mark: "opens" as const,
            },
          ]
        : [],
    details: (
      <ModelDetails name={t("settings.aiModels.moreModels")}>
        <p className="m-0 text-eyebrow font-normal text-text-muted">
          {t("settings.aiModels.moreModelsDetails")}
        </p>
      </ModelDetails>
    ),
    open: () => void run(commands.openAiModelsPage()),
  };
}

/** A model's row in a list: its name, its mark, and whether it is new or
    deprecated. */
function useModelChoice() {
  const { t } = useTranslation();
  const words = {
    new: t("settings.aiModels.tags.new"),
    deprecated: t("settings.aiModels.tags.deprecated"),
  };
  return (model: ModelCard, inUse: boolean) => ({
    id: model.id,
    name: model.name,
    mark: markOf(model, inUse),
    tag: modelTag(model, words),
  });
}

/** Uses a model, after its download when it is not here yet: whoever picks
    a model wants it, also one whose download runs already. */
function useChooseModel() {
  const run = useRun();
  return (model: ModelCard) => {
    // A model that waits to be deleted is still here: choosing it keeps it.
    // One whose file goes right now can be chosen once it is gone.
    const key = modelKey(model.id, showsPaired());
    if (isBeingDeleted(key)) return;
    const kept = keepItem(key);
    const replaces = pairedApi(model.kind);
    if (model.installed || kept) void run(putInUse(model, replaces));
    else if (!isWanted(model.id) || replaces)
      void downloadAndUse(model.id, replaces);
  };
}

/** What the trigger of a model dropdown shows: the model to use once its
    download is done, with how far it is, or `name`. */
function useTrigger(models: ModelCard[], name: string | null) {
  // The dropdown shows the wanted download, so it follows its changes.
  useWantedDownloads();
  const { t } = useTranslation();
  const getting = models.find((model) => isWanted(model.id));
  const part = getting ? downloading(getting) : null;
  return {
    progress: part,
    trigger: getting ? (
      <>
        {getting.name}{" "}
        <span className="font-normal text-text-muted tabular-nums">
          {percent(part ?? 0)}
        </span>
      </>
    ) : (
      (name ?? (
        <span className="font-normal text-text-muted">
          {t("settings.aiModels.chooseModel")}
        </span>
      ))
    ),
  };
}

/** The meters of a model or a plan, in the app's language. */
const Meters: React.FC<{
  meters: Meter[];
  opens?: Extra;
}> = ({ meters, opens }) => {
  const { t } = useTranslation();
  const text = useModelText();
  return (
    <ModelMeters
      meters={meters}
      text={text}
      yes={t("settings.aiModels.values.yes")}
      no={t("settings.aiModels.values.no")}
      // The models name it in English.
      opens={opens && { label: "Languages", ...opens }}
    />
  );
};

/** The details of a model on this computer, with Delete, or Cancel while it
    downloads. */
const LocalDetails: React.FC<{
  model: ModelCard;
  inUse: boolean;
  /** Whether the model is the paired computer's: Delete is for the computer
      that was shown, also when another one's models show a moment later. */
  paired: boolean;
  extra?: Extra;
}> = ({ model, inUse, paired, extra }) => {
  const { t, i18n } = useTranslation();
  const run = useRun();
  const { id, name } = model;
  const action =
    downloading(model) != null ? (
      <ModelAction
        kind="cancel"
        label={t("settings.aiModels.cancelDownload", { name })}
        onClick={() => void run(cancelDownload(id))}
      />
    ) : (
      model.installed &&
      !inUse && (
        <ModelAction
          kind="delete"
          label={t("settings.aiModels.delete", { name })}
          // The model shows as deleted at once; its file goes when Undo's
          // time is over, unless the model is in use by then. Once gone, it
          // shows as it is again when the models' status says so too.
          onClick={() => {
            deleteWithUndo({
              key: modelKey(id, paired),
              title: t("talkmateUi.collection.toast.deleted", { name }),
              undo: t("talkmateUi.common.undo"),
              run: async () => {
                const failed = t("settings.aiModels.problems.failed");
                const result = await commands.removeAiModel(id, true, paired);
                if (result.status === "error")
                  return t(
                    `settings.aiModels.problems.${result.error.problem}`,
                    { defaultValue: failed },
                  );
                // Chosen meanwhile, here or on another device: it stays.
                if (!result.data)
                  toast.info(t("settings.aiModels.keptInUse", { name }));
                else
                  await untilAiModels(
                    (status) =>
                      !status.models.find((one) => one.id === id)?.installed,
                    2000,
                  );
                return null;
              },
            });
          }}
        />
      )
    );
  const meters =
    model.kind === "speech"
      ? selectMeters(model.meters, SPEECH_METER_ORDER)
      : localCleanupMeters(model, t);
  return (
    <ModelDetails
      name={name}
      action={action}
      warning={
        model.retires
          ? t("settings.aiModels.retires", {
              day: shownDay(model.retires, i18n.language),
            })
          : undefined
      }
    >
      <Meters
        meters={meters}
        opens={
          model.kind === "speech" && (model.languages?.length ?? 0) > 0
            ? extra
            : undefined
        }
      />
    </ModelDetails>
  );
};

export const SpeechDropdown: React.FC<{ status: AiModelsStatus }> = ({
  status,
}) => {
  const { t, i18n } = useTranslation();
  const run = useRun();
  const choose = useChooseModel();
  const choice = useModelChoice();
  const previous = useSettingsStore((state) => state.settings?.cloud_speech);
  const route = speechRoute(status, previous);
  const active = route === "local" ? null : route;
  const [keyFor, setKeyFor] = useState<TextProvider | null>(null);
  const [open, setOpen] = useState(false);
  const [signingIn, setSigningIn] = useState<SigningIn | null>(null);
  const names = useMemo(() => languageNames(i18n.language), [i18n.language]);
  const models = useShownModels(status, "speech");
  const used = models.find((model) => model.id === status.speech);
  const shown = listed(models, used);
  const more = useMoreModels(status, shown.length, models.length);
  const select = (id: string) => {
    // A paired computer's API only shows as in use: its owner chooses it.
    if (!status.linked || !api(id)) void run(setCloudSpeech(id as CloudSpeech));
  };
  const plans = useRoutes(
    status.text.filter((p) => !status.linked || p.id === active),
    true,
    active,
    select,
  );
  const plan = (id: string) => plans.find((p) => p.id === id);
  const shownName = active ? brand(active) : (used?.name ?? null);
  const { trigger, progress } = useTrigger(models, shownName);
  const model = (id: string) => models.find((one) => one.id === id);
  const codexEstimateNote = t("settings.aiModels.plan.codexEstimateNote");
  const codexSpeechMeters: Meter[] = [
    { label: "Speed", value: CODEX_SPEECH_SPEED, note: codexEstimateNote },
    {
      label: "Accuracy",
      value: CODEX_SPEECH_ACCURACY,
      note: codexEstimateNote,
    },
    {
      label: "Languages",
      value: `${CODEX_TESTED_LANGUAGES.length}+`,
      literal: true,
    },
  ];
  const choices = [
    {
      label: plans.length ? t("settings.aiModels.onThisComputer") : undefined,
      items: shown.map((one) => choice(one, !active && one === used)),
    },
    ...(plans.length
      ? [
          {
            label: t("settings.aiModels.cloud.accounts"),
            items: plans.map(({ id, name, selected }) => ({
              id,
              name,
              mark: selected ? ("in-use" as const) : null,
            })),
          },
        ]
      : []),
    ...(more.items.length ? [{ items: more.items }] : []),
  ];
  return (
    <>
      <ModelDropdown
        open={open}
        onOpenChange={setOpen}
        // Another computer's models are another list: an open one closes.
        key={String(!!status.linked)}
        label={t("settings.aiModels.speech")}
        // As for cleanup: a model asked for is the choice until it is there.
        value={
          models.find((one) => isWanted(one.id))?.id ??
          plans.find((g) => g.selected)?.id ??
          used?.id ??
          null
        }
        choices={choices}
        trigger={trigger}
        compactTrigger={progress == null && needsCompactTrigger(shownName)}
        progress={progress}
        canChoose={(id) => {
          const provider = plan(id)?.provider;
          if (!provider || provider.id === active) return true;
          return available(provider, true);
        }}
        details={(id, extra) => {
          if (id === MORE) return more.details;
          const provider = plan(id)?.provider;
          if (provider) {
            const codex = provider.id === CODEX_PROVIDER;
            return (
              <ProviderDetails
                key={provider.id}
                provider={provider}
                paired={!!status.linked}
                switcher={plan(id)?.switcher}
                onKey={() => {
                  setOpen(false);
                  setKeyFor(provider);
                }}
                hint={
                  provider.ready &&
                  !api(provider.id) &&
                  !provider.dictation_model
                    ? t("settings.aiModels.plan.notAvailable")
                    : undefined
                }
                meters={
                  codex
                    ? codexSpeechMeters
                    : [
                        { label: "Speed", value: "Varies" },
                        { label: "Accuracy", value: "Varies" },
                        {
                          label: "Languages",
                          value:
                            provider.id === "gemini_api" ? "88" : "Multiple",
                          literal: true,
                        },
                      ]
                }
                extra={codex ? extra : undefined}
                onSigningIn={(page) => {
                  setOpen(false);
                  setSigningIn({ provider, page });
                }}
              />
            );
          }
          const about = model(id);
          return (
            about && (
              <LocalDetails
                model={about}
                inUse={about === used}
                paired={!!status.linked}
                extra={extra}
              />
            )
          );
        }}
        extra={(id) => {
          if (plan(id)?.provider.id === CODEX_PROVIDER)
            return (
              <LanguageList
                heading={t("settings.aiModels.plan.codexTestedLanguages")}
                names={CODEX_TESTED_LANGUAGES.map(names.name)}
              />
            );
          const languages = model(id)?.languages ?? [];
          return (
            languages.length > 0 && (
              <LanguageList
                heading={t("settings.aiModels.languagesCount", {
                  count: languages.length,
                })}
                names={languages.map(names.name)}
              />
            )
          );
        }}
        onChoose={(id) => {
          const subscription = plan(id);
          if (subscription) {
            select(subscription.provider.id);
            return;
          }
          const chosen = model(id);
          if (chosen) choose(chosen);
          else if (id === MORE) more.open();
        }}
      />
      {keyFor && (
        <KeyDialog
          provider={keyFor}
          close={() => setKeyFor(null)}
          save={async (key) => {
            const saved = await commands.saveApiKey(keyFor.id, key);
            if (saved.status === "error") return saved.error;
            if (key) select(keyFor.id);
            return null;
          }}
        />
      )}
      {signingIn && (
        <CodeSignIn signingIn={signingIn} onClose={() => setSigningIn(null)} />
      )}
    </>
  );
};

export const CleanupDropdown: React.FC<{ status: AiModelsStatus }> = ({
  status,
}) => {
  const { t } = useTranslation();
  const run = useRun();
  const choose = useChooseModel();
  const choice = useModelChoice();
  const [keyFor, setKeyFor] = useState<TextProvider | null>(null);
  const cleanup = status.cleanup;
  const models = useShownModels(status, "text");
  const select = (id: string) => void run(cleanWithPlan(id));
  const plans = useRoutes(
    status.text.filter((p) => !status.linked || !api(p.id)),
    false,
    cleanup?.provider,
    select,
  );
  const local = cleanup?.provider === LOCAL_PROVIDER;
  const usedModel = local
    ? models.find((model) => model.id === cleanup.model)
    : undefined;
  const usedPlan = status.text.find((p) => p.id === cleanup?.provider);
  const shown = listed(models, usedModel);
  const more = useMoreModels(status, shown.length, models.length);
  const value =
    models.find((one) => isWanted(one.id))?.id ??
    (cleanup
      ? ((local ? usedModel?.id : plans.find((p) => p.selected)?.id) ?? null)
      : OFF);
  const off = t("settings.aiModels.off");
  // Separate cleanup never spends a paired computer's API credits.
  const shownName =
    status.linked && cleanup && api(cleanup.provider)
      ? t("settings.aiModels.onThisComputer")
      : cleanup
        ? (usedModel?.name ?? (usedPlan ? planName(usedPlan) : null))
        : off;
  const { trigger, progress } = useTrigger(models, shownName);
  const model = (id: string) => models.find((one) => one.id === id);
  const plan = (id: string) =>
    status.text.find((p) => p.kind === "chat" && p.id === id);
  const planItems = plans.map(({ id, name, selected }) => ({
    id,
    name,
    mark: selected ? ("in-use" as const) : null,
  }));
  const [open, setOpen] = useState(false);
  // A sign-in that waits for the code its page shows.
  const [signingIn, setSigningIn] = useState<SigningIn | null>(null);
  const [confirmingClaudeSignOut, setConfirmingClaudeSignOut] = useState(false);
  const [signingOutClaude, setSigningOutClaude] = useState(false);
  // Claude Code can finish by itself, in the browser: then nothing waits.
  const signedIn = !!signingIn && !!plan(signingIn.provider.id)?.ready;
  const claudeReady = !!plan("claude_code")?.ready;
  useEffect(() => {
    if (signedIn) setSigningIn(null);
  }, [signedIn]);
  useEffect(() => {
    if (status.linked || !claudeReady) setConfirmingClaudeSignOut(false);
  }, [status.linked, claudeReady]);
  const confirmClaudeSignOut = async () => {
    if (status.linked || signingOutClaude) return;
    setSigningOutClaude(true);
    try {
      const ok = await run(commands.signOutClaudeCode());
      if (ok) setConfirmingClaudeSignOut(false);
    } finally {
      setSigningOutClaude(false);
    }
  };
  return (
    <>
      <ModelDropdown
        key={String(!!status.linked)}
        open={open}
        onOpenChange={setOpen}
        label={t("settings.aiModels.cleanup")}
        value={value}
        choices={[
          {
            label: t("settings.aiModels.onThisComputer"),
            items: [
              ...shown.map((one) => choice(one, one === usedModel)),
              ...more.items,
            ],
          },
          {
            label: t("settings.aiModels.cloud.accounts"),
            items: planItems,
          },
          {
            items: [
              {
                id: OFF,
                name: off,
                mark: value === OFF ? ("in-use" as const) : null,
              },
            ],
          },
        ]}
        trigger={trigger}
        compactTrigger={progress == null && needsCompactTrigger(shownName)}
        progress={progress}
        details={(id) => {
          if (id === MORE) return more.details;
          const about = model(id);
          if (about)
            return (
              <LocalDetails
                model={about}
                inUse={about === usedModel}
                paired={!!status.linked}
              />
            );
          const provider = plans.find((p) => p.id === id)?.provider;
          if (provider) {
            return (
              <ProviderDetails
                key={provider.id}
                provider={provider}
                paired={!!status.linked}
                switcher={plans.find((group) => group.id === id)?.switcher}
                onKey={() => {
                  setOpen(false);
                  setKeyFor(provider);
                }}
                speed={
                  !status.linked && (
                    <Fast
                      provider={provider}
                      model={provider === usedPlan ? cleanup?.model : null}
                      change={(values) =>
                        void run(commands.changeAiModelsSettings(values))
                      }
                    />
                  )
                }
                meters={planCleanupMeters(
                  provider.id,
                  !!provider.writing_style,
                  t,
                )}
                onSigningIn={(page) => {
                  setOpen(false);
                  setSigningIn({ provider, page });
                }}
                onConfirmClaudeSignOut={() => {
                  setOpen(false);
                  setConfirmingClaudeSignOut(true);
                }}
              />
            );
          }
          return (
            <ModelDetails name={off}>
              <p className="m-0 text-[13px] text-text-muted">
                {t("settings.aiModels.offDetails")}
              </p>
            </ModelDetails>
          );
        }}
        // A plan that is not ready only shows how it stands.
        canChoose={(id) =>
          plans.find((p) => p.id === id)?.provider.ready ?? true
        }
        onChoose={(id) => {
          const chosen = model(id);
          if (chosen) choose(chosen);
          else if (id === MORE) more.open();
          else if (plan(id)) {
            const route = plans.find((p) => p.id === id);
            if (route) select(route.provider.id);
          } else void run(turnCleanupOff());
        }}
      />
      {keyFor && (
        <KeyDialog
          provider={keyFor}
          close={() => setKeyFor(null)}
          save={async (key) => {
            const saved = await commands.saveApiKey(keyFor.id, key);
            if (saved.status === "error") return saved.error;
            if (key) select(keyFor.id);
            return null;
          }}
        />
      )}
      {signingIn && (
        <CodeSignIn signingIn={signingIn} onClose={() => setSigningIn(null)} />
      )}
      {confirmingClaudeSignOut && (
        <ClaudeSignOutDialog
          busy={signingOutClaude}
          onCancel={() => setConfirmingClaudeSignOut(false)}
          onConfirm={() => void confirmClaudeSignOut()}
        />
      )}
    </>
  );
};

/** Details pane for a subscription provider: minimal action-only header with
    full name and quiet icon actions, meters, and setup/install controls while
    not ready. */
const ProviderDetails: React.FC<{
  provider: TextProvider;
  paired: boolean;
  switcher?: React.ReactNode;
  speed?: React.ReactNode;
  onKey: () => void;
  hint?: string;
  meters: Meter[];
  extra?: Extra;
  onSigningIn?: (page: string) => void;
  onConfirmClaudeSignOut?: () => void;
}> = ({
  provider,
  paired,
  switcher,
  speed,
  onKey,
  hint,
  meters,
  extra,
  onSigningIn,
  onConfirmClaudeSignOut,
}) => {
  const { t } = useTranslation();
  const run = useRun();
  const [busy, setBusy] = useState<"preparing" | "sign_in" | "sign_out" | null>(
    null,
  );
  const [starting, setStarting] = useState(false);
  const [startFailed, setStartFailed] = useState(false);
  const [refreshing, setRefreshing] = useState(false);
  const [showingCommand, setShowingCommand] = useState(false);

  const footer =
    "mt-2 flex flex-col gap-1.5 border-t border-border pt-2 text-[13px]";
  const isCli = CLI_PROVIDERS.has(provider.id);
  const isMissing =
    provider.problem === "not_installed" || provider.action === "install";
  const isInstalledCli = isCli && !isMissing;
  const isCodex = provider.id === CODEX_PROVIDER;
  const isClaude = provider.id === "claude_code";
  const install = paired || !isInstalledCli ? null : (provider.install ?? null);
  const installing = !!install?.installing;
  useEffect(() => {
    if (installing) setStartFailed(false);
  }, [installing]);

  const updating = starting || installing;
  const failed = !updating && (!!install?.failed || startFailed);
  const version = isInstalledCli ? provider.version?.trim() || null : null;
  const latest = isInstalledCli
    ? provider.latest_version?.trim() || null
    : null;
  const showUpdate =
    !!install && (updating || failed || needsUpdate(version, latest));
  const canRefresh = isInstalledCli && !paired;
  // Never show or trigger credential actions on a paired computer.
  const canSignOut =
    !paired &&
    (provider.id === "chatgpt" ||
      provider.id === "antigravity" ||
      isClaude ||
      isCodex);

  const refresh = async () => {
    setRefreshing(true);
    setStartFailed(false);
    await run(commands.checkAiPlans());
    setRefreshing(false);
  };

  const runUpdate = async () => {
    setStarting(true);
    setStartFailed(false);
    const ok = await run(commands.installAiPlan(provider.id));
    setStarting(false);
    if (!ok) setStartFailed(true);
  };

  const signOut = async () => {
    if (paired) return;
    if (isClaude) {
      onConfirmClaudeSignOut?.();
      return;
    }
    setBusy("sign_out");
    try {
      if (
        (useAiModelsStore.getState().status?.cloud?.speech ??
          useSettingsStore.getState().settings?.cloud_speech) === provider.id
      ) {
        if (!(await run(setCloudSpeech(null)))) return;
      }
      if (isCodex) {
        await run(commands.codexAccount("sign_out"));
        return;
      }
      if (provider.id === "chatgpt") await run(commands.signOutChatgpt());
      else if (provider.id === "antigravity")
        await run(commands.signOutAntigravity());
    } finally {
      setBusy(null);
    }
  };

  const refreshButton = canRefresh && (
    <Button
      variant="ghost"
      size="none"
      disabled={updating || refreshing || busy !== null}
      aria-label={t("settings.aiModels.plan.update.refresh")}
      title={t("settings.aiModels.plan.update.refresh")}
      onClick={() => void refresh()}
      className="h-6 w-6 rounded-sm"
    >
      <RefreshIcon
        size={12}
        className={refreshing ? "animate-spin" : undefined}
      />
    </Button>
  );

  const updateControls = showUpdate && (
    <div
      className={
        provider.ready ? "flex flex-col gap-1 pt-0.5" : "flex flex-col gap-1"
      }
    >
      <Button
        variant="secondary"
        size="none"
        disabled={updating || busy !== null}
        onClick={() => void runUpdate()}
        className="h-7 w-full gap-1 px-2 text-small"
      >
        <DownloadIcon size={12} />
        {updating
          ? t("settings.aiModels.plan.update.updating")
          : failed
            ? t("settings.aiModels.plan.update.retry")
            : t("settings.aiModels.plan.update.action")}
      </Button>
      {failed && (
        <>
          <p role="alert" className="m-0 text-small text-error">
            {t("settings.aiModels.plan.update.failed")}
          </p>
          {install?.command && (
            <>
              <Button
                variant="link"
                size="inline"
                className="-ms-1.5 self-start text-small"
                onClick={() => setShowingCommand(!showingCommand)}
              >
                {showingCommand
                  ? t("settings.aiModels.plan.install.hideCommand")
                  : t("settings.aiModels.plan.install.showCommand")}
              </Button>
              {showingCommand && (
                <code className="block rounded-md bg-surface-field px-2 py-1.5 text-eyebrow font-normal break-all select-all">
                  {install.command}
                </code>
              )}
            </>
          )}
        </>
      )}
    </div>
  );

  const showSignOut = provider.ready && canSignOut;
  const headerActions =
    canRefresh || showSignOut ? (
      <div className="-me-1.5 flex shrink-0 items-center gap-0.5">
        {refreshButton}
        {showSignOut && (
          <Button
            variant="ghost"
            size="none"
            disabled={busy !== null || updating}
            aria-label={t("settings.aiModels.plan.signOut")}
            title={t("settings.aiModels.plan.signOut")}
            onClick={() => void signOut()}
            className="h-6 w-6 rounded-sm"
          >
            <SignOutIcon size={13} />
          </Button>
        )}
      </div>
    ) : undefined;

  const subHeader = provider.ready && showUpdate ? updateControls : undefined;

  const { action, link } = provider;
  // Never run credential actions while viewing a paired computer's models.
  const pairedSignIn =
    paired && (action === "sign_in" || provider.problem === "not_signed_in");
  const showActionButton =
    !pairedSignIn &&
    !!action &&
    action !== "use" &&
    (action !== "install" || !!link);
  const statusNote = pairedSignIn
    ? null
    : provider.problem === "not_signed_in"
      ? null
      : provider.problem === "not_installed"
        ? showActionButton
          ? null
          : t("settings.aiModels.plan.notInstalled")
        : t("settings.aiModels.plan.notAvailable");
  const showFooter =
    pairedSignIn || !!statusNote || showActionButton || showUpdate;

  const act = async () => {
    if (action === "sign_in") {
      if (paired) return;
      if (isCodex) {
        setBusy("sign_in");
        try {
          await run(commands.codexAccount("sign_in"));
        } finally {
          setBusy(null);
        }
        return;
      }
      if (provider.id === "chatgpt") return run(commands.signInChatgpt());
      setBusy("preparing");
      const started = await commands.signInAiPlan(provider.id);
      setBusy(null);
      if (started.status === "ok") return onSigningIn?.(started.data);
      return run(Promise.resolve(started));
    }
    if (action === "check_again") return run(commands.checkAiPlans());
    if (action === "install" && link) return openUrl(link);
  };

  return (
    <ModelDetails
      name={planName(provider)}
      action={headerActions}
      subHeader={subHeader}
      truncateName={false}
    >
      <div className="mb-2">{switcher}</div>
      {hint && (
        <p className="m-0 mb-1.5 text-eyebrow font-normal text-text-muted">
          {hint}
        </p>
      )}
      {meters.length > 0 && <Meters meters={meters} opens={extra} />}
      {speed}
      {api(provider.id)
        ? !paired && <KeyField provider={provider} open={onKey} />
        : !provider.ready &&
          (isMissing && !paired && provider.install ? (
            <InstallStep
              provider={provider}
              install={provider.install}
              containerClass={footer}
            />
          ) : (
            showFooter && (
              <div className={footer}>
                {statusNote && (
                  <div className="text-text-muted">{statusNote}</div>
                )}
                {pairedSignIn ? (
                  <p className="m-0 text-small text-text-muted">
                    {t("settings.aiModels.problems.this_computer_only")}
                  </p>
                ) : (
                  showActionButton && (
                    <Button
                      className="w-full"
                      disabled={busy !== null || updating}
                      onClick={() => void act()}
                    >
                      {busy === "preparing"
                        ? t("settings.aiModels.plan.codeSignIn.preparing")
                        : busy === "sign_in"
                          ? t("settings.aiModels.plan.codeSignIn.checking")
                          : t(`settings.aiModels.plan.actions.${action}`)}
                      {action === "install" && (
                        <ExternalLinkIcon
                          size={13}
                          className="text-text-muted"
                        />
                      )}
                    </Button>
                  )
                )}
                {updateControls}
              </div>
            )
          ))}
    </ModelDetails>
  );
};

/** Installs a plan's program with its maker's official installer, as T3
    Code does, with the command to run by hand instead. */
const InstallStep: React.FC<{
  provider: TextProvider;
  install: ProviderInstall;
  containerClass: string;
}> = ({ provider, install, containerClass }) => {
  const { t } = useTranslation();
  const run = useRun();
  const [starting, setStarting] = useState(false);
  const [showing, setShowing] = useState(false);
  const text = (key: string) => t(`settings.aiModels.plan.install.${key}`);
  const statusText = install.installing
    ? text("installing")
    : starting
      ? text("starting")
      : install.failed
        ? text("failed")
        : null;
  return (
    <div className={containerClass}>
      {statusText && (
        <div
          role={install.failed ? "alert" : undefined}
          className={install.failed ? "text-error" : "text-text-muted"}
        >
          {statusText}
        </div>
      )}
      {!install.installing && !starting && (
        <Button
          className="w-full"
          onClick={async () => {
            setStarting(true);
            await run(commands.installAiPlan(provider.id));
            setStarting(false);
          }}
        >
          {install.failed ? text("retry") : text("install")}
        </Button>
      )}
      <Button
        variant="link"
        size="inline"
        className="-ms-1.5 self-start"
        onClick={() => setShowing(!showing)}
      >
        {showing ? text("hideCommand") : text("showCommand")}
      </Button>
      {showing && (
        <code className="block rounded-md bg-surface-field px-2 py-1.5 text-eyebrow font-normal break-all select-all">
          {install.command}
        </code>
      )}
    </div>
  );
};

/** Confirms local Claude Code sign-out, since Claude Code shares credentials
    on this computer. */
const ClaudeSignOutDialog: React.FC<{
  busy: boolean;
  onCancel: () => void;
  onConfirm: () => void;
}> = ({ busy, onCancel, onConfirm }) => {
  const { t } = useTranslation();
  const titleId = useId();
  const messageId = useId();
  return (
    <ModalPanel
      labelledBy={titleId}
      describedBy={messageId}
      dismissible={!busy}
      width={380}
      onDismiss={() => {
        if (!busy) onCancel();
      }}
    >
      <ModalTitle id={titleId}>
        {t("settings.aiModels.plan.claudeSignOut.title")}
      </ModalTitle>
      <p id={messageId} className="m-0 text-body-sm text-text-secondary">
        {t("settings.aiModels.plan.claudeSignOut.message")}
      </p>
      <div className="flex justify-end gap-3 pt-1">
        <SecondaryButton disabled={busy} onClick={onCancel}>
          {t("talkmateUi.common.cancel")}
        </SecondaryButton>
        <DangerButton disabled={busy} onClick={onConfirm}>
          {t("settings.aiModels.plan.signOut")}
        </DangerButton>
      </div>
    </ModalPanel>
  );
};

/** A sign-in that waits for a code: the plan's and the page that shows it. */
type SigningIn = { provider: TextProvider; page: string };

/** The sign-in of Claude Code or Antigravity, as in T3 Code, once its page
    opened in the browser: the code the page shows is pasted here. */
const CodeSignIn: React.FC<{ signingIn: SigningIn; onClose: () => void }> = ({
  signingIn: { provider, page },
  onClose,
}) => {
  const { t } = useTranslation();
  const [code, setCode] = useState("");
  const [sending, setSending] = useState(false);
  const [failed, setFailed] = useState(false);
  const text = (key: string) =>
    t(`settings.aiModels.plan.codeSignIn.${key}`, {
      agent: planName(provider),
      site: new URL(page).host,
    });
  const send = async () => {
    setSending(true);
    const finished = await commands.finishAiPlanSignIn(provider.id, code);
    setSending(false);
    if (finished.status === "error") return setFailed(true);
    onClose();
  };
  return (
    <Dialog
      open
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={text("title")}
      description={text("howTo")}
      closeLabel={t("common.close")}
      width={440}
    >
      <form
        className="flex flex-col gap-2"
        onSubmit={(event) => {
          event.preventDefault();
          if (code.trim() && !sending) void send();
        }}
      >
        <input
          autoFocus
          aria-label={text("code")}
          placeholder={text("placeholder")}
          value={code}
          onChange={(event) => {
            setCode(event.target.value);
            setFailed(false);
          }}
          className={`${fieldChrome} block w-full px-3 py-2 text-caption text-text-primary outline-none`}
        />
        {failed && (
          <p role="alert" className="m-0 text-caption text-error">
            {text("failed")}
          </p>
        )}
        <div className="mt-1 flex items-center gap-3">
          <Button
            type="button"
            variant="link"
            size="inline"
            className="-ms-1.5"
            onClick={() => void openUrl(page)}
          >
            {text("openAgain")}
          </Button>
          <Button
            type="button"
            variant="link"
            size="inline"
            className="me-auto"
            onClick={() => void navigator.clipboard.writeText(page)}
          >
            {text("copyLink")}
          </Button>
          <Button
            type="submit"
            variant="primary"
            disabled={!code.trim() || sending}
          >
            {sending ? text("checking") : text("finish")}
          </Button>
        </div>
      </form>
    </Dialog>
  );
};
