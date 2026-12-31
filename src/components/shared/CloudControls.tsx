import { useContext, useEffect, useId, useState, useRef } from "react";
import { ToggleGroup, ToggleGroupItem } from "@/components/shadcn/toggle-group";
import { Button } from "@/components/shadcn/button";
import { ModalFrame } from "@/components/ui/ModalFrame";
import { fieldChrome, ModalTitle } from "./dialogChrome";
import { Row, Picker, RowHelpId } from "./SettingsRows";
import { CONTROL_WIDTH } from "./ModelDropdown";

import { useTranslation } from "react-i18next";
function useWords() {
  const { t } = useTranslation();
  return (word: string) =>
    word === "off"
      ? t("settings.aiModels.off")
      : t("settings.aiModels.cloud." + word);
}

type Provider = {
  kind: "chat" | "completion";
  id: string;
  name: string;
  ready: boolean;
  dictation_model?: string | null;
  models?: { id: string; name: string; fast?: boolean; efforts?: string[] }[];
  default_model?: string | null;
  effort?: string | null;
  fast?: boolean;
  fast_allowed?: boolean;
  fast_refused?: boolean;
};
type Cloud = {
  openai_batch: boolean;
  openai_realtime?: boolean;
  gemini_batch: boolean;
  smart: boolean;
  delay: string;
};
type Change = (change: {
  cloud?: Partial<Cloud> & {
    provider?: string;
    model?: string;
    effort?: string;
    fast?: boolean;
  };
  cleanup_model?: string;
  claude_fast?: boolean;
  [key: string]: unknown;
}) => void;
const names: Record<string, string> = {
  chatgpt: "ChatGPT",
  codex: "ChatGPT",
  openai_api: "ChatGPT",
  claude_code: "Claude",
  claude_api: "Claude",
  antigravity: "Gemini",
  gemini_api: "Gemini",
};
const methods: Record<string, string> = {
  codex: "Codex",
  claude_code: "Claude Code",
  antigravity: "Antigravity",
};
export const brand = (id: string) => names[id] ?? id;
export const api = (id: string) => id.endsWith("_api");
export const combined = (
  route?: string | null,
  smart = false,
  realtime = false,
) =>
  route === "codex" ||
  route === "antigravity" ||
  (route === "gemini_api" && smart) ||
  (route === "openai_api" && realtime);
export const available = (p: Provider, speech: boolean) =>
  p.ready && (!speech || api(p.id) || !!p.dictation_model);
/** Each brand's ways to connect, the plan before the API key. */
export const groups = [
  ["chatgpt", "codex", "openai_api"],
  ["claude_code", "claude_api"],
  ["antigravity", "gemini_api"],
];
/** What a way to connect is called beside its brand's others. */
export const methodName = (id: string, t: (key: string) => string) =>
  methods[id] ??
  t(api(id) ? "settings.aiModels.cloud.key" : "usage.subscription");
export function useRoutes<P extends Provider>(
  providers: P[],
  speech: boolean,
  active: string | null | undefined,
  choose: (id: string) => void,
) {
  const { t } = useTranslation();
  const [browsing, setBrowsing] = useState<Record<string, string>>({});
  useEffect(() => setBrowsing({}), [active]);
  const extra = speech
    ? []
    : providers
        .filter((p) => !names[p.id] && p.kind === "chat")
        .map((p) => [p.id]);
  return [...groups, ...extra]
    .map((ids) => {
      const routes = ids.flatMap((id) =>
        providers.filter(
          (p) =>
            p.id === id &&
            (!speech ||
              ["codex", "openai_api", "antigravity", "gemini_api"].includes(
                id,
              )),
        ),
      );
      const name = names[ids[0]] ?? routes[0]?.name ?? ids[0];
      const provider =
        routes.find((p) => p.id === browsing[name]) ??
        routes.find((p) => p.id === active) ??
        // A stored key alone never opts a user into API billing.
        routes.find((p) => !api(p.id) && available(p, speech)) ??
        routes[0];
      const switcher = routes.length > 1 && (
        <Segments
          byText
          label={name}
          value={provider.id}
          options={routes.map((p) => [p.id, methodName(p.id, t)])}
          change={(id) => {
            setBrowsing({ ...browsing, [name]: id });
            if (routes.some((p) => p.id === id && available(p, speech)))
              choose(id);
          }}
        />
      );
      return {
        name,
        provider,
        switcher,
        id: routes[0]?.id,
        selected: routes.some((p) => p.id === active),
      };
    })
    .filter((g) => g.provider);
}

function Segments({
  label,
  options,
  value,
  change,
  disabled,
  labelledBy,
  describedBy,
  byText,
}: {
  label: string;
  options: [string, string][];
  value: string;
  change: (id: string) => void;
  disabled?: string;
  /** A visible label and explanation, when not in a settings row. */
  labelledBy?: string;
  describedBy?: string;
  /** Shares the width by the length of each name, not equally, so a long
      one such as "Subscription" fits. */
  byText?: boolean;
}) {
  const helpId = useContext(RowHelpId);
  return (
    <ToggleGroup
      width="fill"
      className="w-full"
      aria-label={labelledBy ? undefined : label}
      aria-labelledby={labelledBy}
      aria-describedby={describedBy ?? helpId}
      value={[value]}
      deselectable={false}
      onValueChange={(next) => {
        if (next[0] && next[0] !== value) change(next[0]);
      }}
    >
      {options.map(([id, label]) => (
        <ToggleGroupItem
          className={`min-w-0 px-1 text-small ${byText ? "flex-auto" : ""}`}
          key={id}
          value={id}
          disabled={disabled === id}
        >
          {label}
        </ToggleGroupItem>
      ))}
    </ToggleGroup>
  );
}

function fixed(label: string, value: string) {
  return (
    <Row sub title={label}>
      <Picker
        disabled
        label={label}
        value={value}
        options={[{ value, label: value }]}
        onChange={() => {}}
      />
    </Row>
  );
}
const delayValues = ["minimal", "low", "medium", "high", "xhigh"];
const astra = "GPT-6.3 Astra";
const realtimeModel = "GPT-Realtime-2.1";
/** What the user chose for Speech when it also cleans up (`combined`). */
export const combinedModel = (route: string) =>
  route === "codex"
    ? astra
    : route === "openai_api"
      ? realtimeModel
      : route === "gemini_api"
        ? "Gemini Smart"
        : methods[route];
export function SpeechRows({
  route,
  cloud,
  change,
  provider,
}: {
  route?: string | null;
  cloud?: Cloud | null;
  change: Change;
  provider?: Provider;
}) {
  const t = useWords();
  if (!route || route === "local") return null;
  if (route === "codex") return fixed(t("model"), astra);
  if (route === "antigravity")
    return fixed(
      t("model"),
      provider?.models?.find((m) => m.id === provider.dictation_model)?.name ??
        "Gemini 4 Neon",
    );
  if (!cloud) return null;
  const g = route === "gemini_api";
  const options = g
    ? [
        { value: "0", label: "Gemini Transcribe Live 1" },
        { value: "1", label: "Gemini Transcribe 1" },
      ]
    : [
        { value: "live", label: "GPT-Live-Transcribe" },
        { value: "batch", label: "GPT-Transcribe" },
        { value: "realtime", label: realtimeModel },
      ];
  const value = g
    ? cloud.gemini_batch
      ? "1"
      : "0"
    : cloud.openai_realtime
      ? "realtime"
      : cloud.openai_batch
        ? "batch"
        : "live";
  return (
    <>
      <Row sub title={t("model")} help={g ? t("geminiTiming") : undefined}>
        <Picker
          label={t("speechModel")}
          value={value}
          options={options}
          onChange={(v) =>
            change({
              cloud: g
                ? { gemini_batch: v === "1" }
                : {
                    openai_batch: v === "batch",
                    openai_realtime: v === "realtime",
                  },
            })
          }
        />
      </Row>
      {g ? (
        <Row sub title={t("transcription")}>
          <div style={{ width: CONTROL_WIDTH }}>
            <Segments
              label={t("transcription")}
              value={cloud.smart ? "smart" : "verbatim"}
              options={[
                ["verbatim", t("verbatim")],
                ["smart", t("smart")],
              ]}
              change={(v) => change({ cloud: { smart: v === "smart" } })}
            />
          </div>
        </Row>
      ) : (
        !cloud.openai_batch &&
        !cloud.openai_realtime && (
          <Row sub title={t("delay")} help={t("delayTip")}>
            <Picker
              label={t("delay")}
              options={delayValues.map((value) => ({ value, label: t(value) }))}
              value={cloud.delay || "low"}
              onChange={(delay) => change({ cloud: { delay } })}
            />
          </Row>
        )
      )}
    </>
  );
}

export function CleanupRows({
  provider: p,
  model,
  change,
}: {
  provider?: Provider;
  model?: string | null;
  change: Change;
}) {
  const t = useWords();
  if (!p || (!p.ready && !api(p.id)) || !p.models?.length || p.id === "local")
    return null;
  const selected = model ?? p.default_model ?? null;
  const info = p.models.find((m) => m.id === selected);
  const cloud = api(p.id) || p.id === "codex";
  const prefix = p.id === "claude_code" ? "claude" : p.id;
  const efforts = info?.efforts?.length
    ? info.efforts
    : ["low", "medium", "high", "xhigh", "max"];
  return (
    <>
      <Row sub title={t("model")}>
        <Picker
          label={t("cleanupModel")}
          value={selected}
          options={p.models.map(({ id, name }) => ({ value: id, label: name }))}
          onChange={(id) =>
            change(
              cloud
                ? { cloud: { provider: p.id, model: id }, cleanup_model: "" }
                : { [prefix + "_model"]: id, cleanup_model: "" },
            )
          }
        />
      </Row>
      {p.effort && (
        <Row sub title={t("effort")}>
          <Picker
            label={t("effort")}
            value={p.effort}
            options={efforts.map((value) => ({ value, label: t(value) }))}
            onChange={(effort) =>
              change(
                cloud
                  ? { cloud: { provider: p.id, effort } }
                  : { [prefix + "_effort"]: effort },
              )
            }
          />
        </Row>
      )}
    </>
  );
}

export function Fast({
  provider: p,
  model,
  change,
}: {
  provider: Provider;
  model?: string | null;
  change: Change;
}) {
  const t = useWords();
  const id = useId();
  if (
    !p.ready ||
    !p.models?.find((m) => m.id === (model ?? p.default_model))?.fast
  )
    return null;
  // What Fast is billed to when that is apart from the plan, or why it cannot
  // be chosen. Codex's Fast is part of the ChatGPT plan, so it has none.
  const explanation = api(p.id)
    ? "cost"
    : p.id === "codex"
      ? null
      : p.fast_allowed
        ? "credits"
        : p.fast_refused
          ? "refused"
          : "unavailable";
  // The menu is narrow, so the label and explanation sit above the choices.
  return (
    <div className="mt-2 flex flex-col gap-2 border-t border-border pt-2">
      <div>
        <p id={`${id}-label`} className="text-caption text-text-primary">
          {t("speed")}
        </p>
        {explanation && (
          <p id={`${id}-help`} className="text-supporting text-text-secondary">
            {t(explanation)}
          </p>
        )}
      </div>
      <Segments
        label={t("speed")}
        labelledBy={`${id}-label`}
        describedBy={explanation ? `${id}-help` : undefined}
        value={p.fast && p.fast_allowed ? "fast" : "normal"}
        disabled={p.fast_allowed ? undefined : "fast"}
        options={[
          ["normal", t("normal")],
          ["fast", t("fast")],
        ]}
        change={(choice) =>
          change(
            p.id === "claude_code"
              ? { claude_fast: choice === "fast" }
              : {
                  cloud: {
                    provider: p.id,
                    model: model ?? p.default_model ?? undefined,
                    fast: choice === "fast",
                  },
                },
          )
        }
      />
    </div>
  );
}

export function KeyField({
  provider: p,
  open,
}: {
  provider: Provider;
  open: () => void;
}) {
  const t = useWords();
  return (
    <button
      type="button"
      onClick={open}
      className="mt-2 flex h-8 w-full items-center gap-1.5 rounded-md border border-border bg-surface-field px-2 text-small text-text-muted hover:border-accent"
    >
      <svg
        width="14"
        height="14"
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        strokeWidth="2"
        aria-hidden="true"
      >
        <path d="M14 13a6 6 0 1 0-3-3l-8 8v4h4v-3h3v-2z" />
        <circle cx="17" cy="7" r="1" />
      </svg>
      {p.ready ? t("stored") : t("enter")}
      {p.ready && <span className="ms-auto text-accent">{t("replace")}</span>}
    </button>
  );
}

export function KeyDialog({
  provider: p,
  close,
  save,
}: {
  provider: Provider;
  close: () => void;
  /** Saves `key`, or removes the stored key when it is null. Resolves to
      the problem when that fails, and to null when it worked. */
  save: (key: string | null) => Promise<{ problem: string } | null>;
}) {
  const t = useWords();
  const { t: translate } = useTranslation();
  const title = useId();
  const ref = useRef<HTMLInputElement>(null);
  // A ref, not only state: a second submit in the same moment must not
  // start a second check.
  const pending = useRef(false);
  const [busy, setBusy] = useState<"checking" | "removing" | null>(null);
  const [removing, setRemoving] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);
  const name = p.id === "openai_api" ? "OpenAI" : brand(p.id);
  const submit = async (key: string | null) => {
    if (pending.current) return;
    pending.current = true;
    setBusy(key === null ? "removing" : "checking");
    setProblem(null);
    try {
      const failure = await save(key).catch(() => ({ problem: "failed" }));
      if (!failure) {
        close();
        return;
      }
      setProblem(failure.problem);
      if (key !== null) ref.current?.focus();
    } finally {
      pending.current = false;
      setBusy(null);
    }
  };
  return (
    <ModalFrame
      labelledBy={title}
      width={376}
      initialFocusRef={ref}
      onDismiss={close}
      dismissible={!busy}
    >
      <ModalTitle id={title}>
        {name} {t("key")}
      </ModalTitle>
      <form
        className="flex flex-col gap-3"
        noValidate
        aria-busy={!!busy}
        onSubmit={(e) => {
          e.preventDefault();
          void submit(removing ? null : ref.current!.value.trim());
        }}
      >
        {removing ? (
          <p className="text-caption text-text-muted">{t("confirmRemove")}</p>
        ) : (
          <input
            ref={ref}
            type="password"
            autoComplete="off"
            required
            minLength={8}
            maxLength={2048}
            readOnly={!!busy}
            aria-label={t("key")}
            aria-invalid={!!problem}
            placeholder={t("enter")}
            className={`h-10 w-full px-3 text-body-sm text-text-primary outline-none placeholder:text-text-muted ${fieldChrome}`}
            onChange={() => setProblem(null)}
          />
        )}
        <p role="status" className="text-caption text-text-muted empty:hidden">
          {busy === "checking"
            ? translate("settings.aiModels.cloud.checking", { provider: name })
            : ""}
        </p>
        {problem && (
          <p role="alert" className="text-caption text-error">
            {translate(`settings.aiModels.problems.${problem}`, {
              provider: name,
              defaultValue: translate("settings.aiModels.problems.failed"),
            })}
            {p.ready &&
              !removing &&
              problem.startsWith("key_") &&
              ` ${t("keptKey")}`}
          </p>
        )}
        <div className="flex items-center justify-end gap-2">
          {p.ready && !removing && (
            <Button
              type="button"
              variant="ghost"
              className="me-auto text-error"
              disabled={!!busy}
              onClick={() => {
                setProblem(null);
                setRemoving(true);
              }}
            >
              {t("remove")}
            </Button>
          )}
          <Button
            type="button"
            variant="secondary"
            disabled={!!busy}
            onClick={close}
          >
            {t("cancel")}
          </Button>
          <Button type="submit" disabled={!!busy}>
            {busy === "checking"
              ? t("checkingShort")
              : t(removing ? "remove" : "save")}
          </Button>
        </div>
      </form>
    </ModalFrame>
  );
}
