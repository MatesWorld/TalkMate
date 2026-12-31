import { useEffect, useRef, useState, type FormEvent } from "react";
import { useTranslation } from "react-i18next";
import { openUrl } from "@tauri-apps/plugin-opener";
import { commands } from "@/bindings";
import type { AiModelsError, Result, TextProvider } from "@/bindings";
import { logInternalError } from "@/lib/internalLog";
import {
  CODEX_PROVIDER,
  connectProvider,
  untilAiModels,
  useAiModelsStore,
} from "@/stores/aiModelsStore";
import { api, brand, groups, methodName } from "../shared/CloudControls";
import { ClaudeIcon, GeminiIcon, OpenAIIcon, SpinnerIcon } from "../icons/sf";
import { BackButton, Copy, Heading, MeadowIcon } from "./Meadow";

const ICONS = [OpenAIIcon, ClaudeIcon, GeminiIcon];

/** How long the user may take in the browser, and an installer to finish. */
const PATIENCE_MS = 30 * 60 * 1000;
/** How long ServeMate waits for a sign-in page's code. */
const CODE_WITHIN_MS = 10 * 60 * 1000;
/** How long the status may take to show what a command changed. */
const SETTLES_WITHIN_MS = 10_000;

const providerNow = (id: string) =>
  useAiModelsStore.getState().status?.text.find((one) => one.id === id);
const isMissing = (provider?: TextProvider) =>
  provider?.problem === "not_installed" || provider?.action === "install";
const isInstalling = (provider?: TextProvider) =>
  !!provider?.install?.installing;

/** What the open way to connect is doing. */
type Doing =
  | { step: "idle" }
  | { step: "installing" | "waiting" | "checking" }
  /** Waits for the code that `page` shows. */
  | { step: "code"; page: string; sending: boolean };
const IDLE: Doing = { step: "idle" };

/**
 * Lets the user bring the AI they already have: a subscription or an API key.
 * One button does all of it, the program's install included, and what is
 * connected is used for everything it can do (`connectProvider`).
 */
export function AiStep({
  onNext,
  onBack,
}: {
  onNext: () => void;
  onBack: () => void;
}) {
  const { t } = useTranslation();
  const status = useAiModelsStore((state) => state.status);
  const [open, setOpen] = useState<string | null>(null);
  const [doing, setDoing] = useState<Doing>(IDLE);
  /** The translated reason the last try failed. */
  const [problem, setProblem] = useState<string | null>(null);
  // Counts what the user started. A step that finishes late, after another
  // choice or once this screen is gone, changes nothing.
  const attempt = useRef(0);
  /** The attempt whose choice is still being saved, or was not saved whole. */
  const unsaved = useRef(0);
  useEffect(
    () => () => {
      attempt.current++;
    },
    [],
  );

  const used = status?.cleanup?.provider;
  const connected =
    used && groups.flat().includes(used) && providerNow(used)?.ready
      ? used
      : null;

  const failed = (error: AiModelsError | null, id: string) => {
    setDoing(IDLE);
    setProblem(
      error
        ? t(`settings.aiModels.problems.${error.problem}`, {
            provider: id === "openai_api" ? "OpenAI" : brand(id),
            defaultValue: t("settings.aiModels.problems.failed"),
          })
        : t("settings.aiModels.plan.codeSignIn.failed"),
    );
  };

  /** Runs `work` as the newest attempt. `current` says whether it still is. */
  const begin = async (
    id: string,
    work: (current: () => boolean) => Promise<void>,
  ) => {
    const mine = ++attempt.current;
    const current = () => mine === attempt.current;
    setProblem(null);
    try {
      await work(current);
    } catch (error) {
      logInternalError("Could not connect the AI", error);
      if (current()) failed({ problem: "failed", message: "" }, id);
    }
  };

  const finish = (id: string) =>
    begin(id, async (current) => {
      setDoing({ step: "checking" });
      const mine = (unsaved.current = attempt.current);
      const error = await connectProvider(id, current);
      if (!error && unsaved.current === mine) unsaved.current = 0;
      // The headline and the row's tick follow the status.
      if (!error)
        await untilAiModels(
          (now) => now.cleanup?.provider === id,
          SETTLES_WITHIN_MS,
        );
      if (!current()) return;
      if (error) return failed(error, id);
      setDoing(IDLE);
      setOpen(null);
    });

  /** Finishes once the status shows `id` ready, if this is still wanted. */
  const finishOnceReady = async (
    id: string,
    current: () => boolean,
    withinMs: number,
  ) => {
    await untilAiModels(
      (now) => !!now.text.find((one) => one.id === id)?.ready,
      withinMs,
    );
    if (!current()) return;
    if (providerNow(id)?.ready) await finish(id);
    else failed(null, id);
  };

  const signIn = async (id: string, current: () => boolean) => {
    const refused = (result: Result<unknown, AiModelsError>) => {
      if (result.status === "ok") return false;
      if (current())
        failed(result.error.problem === "failed" ? null : result.error, id);
      return true;
    };
    setDoing({ step: "waiting" });
    if (id === CODEX_PROVIDER) {
      // It answers once the browser is done.
      if (refused(await commands.codexAccount("sign_in"))) return;
      return finishOnceReady(id, current, SETTLES_WITHIN_MS);
    }
    if (id === "chatgpt") {
      if (refused(await commands.signInChatgpt())) return;
    } else {
      const page = await commands.signInAiPlan(id);
      if (refused(page) || page.status === "error" || !current()) return;
      setDoing({ step: "code", page: page.data, sending: false });
    }
    // Claude Code can finish by itself in the browser, without its code.
    return finishOnceReady(
      id,
      current,
      id === "chatgpt" ? PATIENCE_MS : CODE_WITHIN_MS,
    );
  };

  /** Installs the program first where it is missing, then signs in. */
  const connect = (id: string) =>
    begin(id, async (current) => {
      if (isMissing(providerNow(id))) {
        setDoing({ step: "installing" });
        if (!isInstalling(providerNow(id))) {
          const started = await commands.installAiPlan(id);
          if (!current()) return;
          if (started.status === "error") return failed(started.error, id);
          // The status takes a moment to show that it runs.
          await untilAiModels(
            () => isInstalling(providerNow(id)) || !isMissing(providerNow(id)),
            SETTLES_WITHIN_MS,
          );
        }
        await untilAiModels(() => !isInstalling(providerNow(id)), PATIENCE_MS);
        if (!current()) return;
        if (isMissing(providerNow(id))) {
          setDoing(IDLE);
          return setProblem(t("settings.aiModels.plan.install.failed"));
        }
      }
      if (providerNow(id)?.ready) return finish(id);
      await signIn(id, current);
    });

  const checkAgain = (id: string) =>
    begin(id, async (current) => {
      setDoing({ step: "checking" });
      const checked = await commands.checkAiPlans();
      if (!current()) return;
      if (checked.status === "error") return failed(checked.error, id);
      if (providerNow(id)?.ready) await finish(id);
      else setDoing(IDLE);
    });

  const saveKey = (id: string, key: string) =>
    begin(id, async (current) => {
      setDoing({ step: "checking" });
      const saved = await commands.saveApiKey(id, key);
      if (!current()) return;
      if (saved.status === "error") return failed(saved.error, id);
      await finishOnceReady(id, current, SETTLES_WITHIN_MS);
    });

  const sendCode = async (id: string, page: string, code: string) => {
    const mine = attempt.current;
    setProblem(null);
    setDoing({ step: "code", page, sending: true });
    const sent = await commands
      .finishAiPlanSignIn(id, code)
      .catch(() => ({ status: "error" }) as const);
    // When it worked, `signIn` still waits for the status and finishes. A code
    // is good for one try, so after a wrong one the sign-in starts over.
    if (sent.status === "error" && mine === attempt.current) {
      attempt.current++;
      failed(null, id);
    }
  };

  /** Shows one way to connect. One that is ready already is used at once. */
  const pick = (id: string) => {
    attempt.current++;
    setOpen(id);
    setDoing(IDLE);
    setProblem(null);
    if (id === connected && !unsaved.current) return;
    if (providerNow(id)?.ready) void finish(id);
    else if (isMissing(providerNow(id)) && isInstalling(providerNow(id)))
      void connect(id);
  };
  const close = () => {
    attempt.current++;
    setOpen(null);
    setDoing(IDLE);
    setProblem(null);
  };

  const rows = groups.map((ids, index) => {
    const ways = ids.filter((id) => status?.text.some((one) => one.id === id));
    const Icon = ICONS[index];
    const name = brand(ids[0]);
    const inUse = connected && ids.includes(connected) ? connected : null;
    const shown = open && ids.includes(open) ? open : null;
    // A stored key alone never opts a user into API billing.
    const first =
      inUse ?? ways.find((id) => !api(id) && providerNow(id)?.ready) ?? ways[0];
    return (
      <li key={name}>
        <div className="setup-ai-row">
          <button
            type="button"
            className="setup-ai-brand"
            aria-expanded={!!shown}
            disabled={!first}
            onClick={() => (shown ? close() : pick(first))}
          >
            <Icon />
            <span>{name}</span>
            {!shown &&
              (inUse ? (
                <span className="setup-ai-used">
                  {methodName(inUse, t)}
                  <span
                    role="img"
                    aria-label={t("onboarding.setup.ai.connected")}
                  >
                    <MeadowIcon shape="done" />
                  </span>
                </span>
              ) : (
                <MeadowIcon shape="down" />
              ))}
          </button>
          {shown && (
            <div className="setup-ai-ways" role="group" aria-label={name}>
              {ways.map((id) => (
                <button
                  key={id}
                  type="button"
                  aria-pressed={id === shown}
                  onClick={() => id !== shown && pick(id)}
                >
                  {methodName(id, t)}
                </button>
              ))}
            </div>
          )}
        </div>
        {shown && (shown !== connected || doing.step !== "idle" || problem) && (
          <Controls
            // Each sign-in page starts with an empty field.
            key={doing.step === "code" ? doing.page : shown}
            provider={providerNow(shown)}
            name={`${name} ${methodName(shown, t)}`}
            doing={doing}
            problem={problem}
            onConnect={() => void connect(shown)}
            onCheckAgain={() => void checkAgain(shown)}
            onReopen={() =>
              doing.step === "code"
                ? void openUrl(doing.page)
                : void connect(shown)
            }
            onKey={(key) => void saveKey(shown, key)}
            onCode={(code) =>
              doing.step === "code" && void sendCode(shown, doing.page, code)
            }
          />
        )}
      </li>
    );
  });

  return (
    <>
      <Copy layout="ai">
        {connected ? (
          <Heading
            i18nKey="onboarding.setup.ai.ready"
            values={{ name: brand(connected) }}
          />
        ) : (
          <Heading i18nKey="onboarding.setup.ai.ask" />
        )}
        <ul className="setup-ai">{rows}</ul>
        <div className="setup-actions">
          {connected ? (
            <button type="button" className="setup-button" onClick={onNext}>
              {t("onboarding.setup.actions.next")}
              <MeadowIcon shape="next" />
            </button>
          ) : (
            <button type="button" className="setup-quiet" onClick={onNext}>
              {t("talkmateUi.common.notNow")}
            </button>
          )}
        </div>
      </Copy>
      <BackButton onClick={onBack} />
    </>
  );
}

/** The one thing to do next for the open way to connect. */
function Controls({
  provider,
  name,
  doing,
  problem,
  onConnect,
  onCheckAgain,
  onReopen,
  onKey,
  onCode,
}: {
  provider?: TextProvider;
  name: string;
  doing: Doing;
  problem: string | null;
  onConnect: () => void;
  onCheckAgain: () => void;
  onReopen: () => void;
  onKey: (key: string) => void;
  onCode: (code: string) => void;
}) {
  const { t } = useTranslation();
  const [text, setText] = useState("");
  const plan = (key: string) => t(`settings.aiModels.plan.${key}`);
  const isKey = !!provider && api(provider.id);
  const code = doing.step === "code";
  const busy = doing.step === "checking" || (code && doing.sending);
  const submit = (event: FormEvent) => {
    event.preventDefault();
    const value = text.trim();
    if (!value || busy) return;
    if (code) onCode(value);
    else onKey(value);
  };
  const reopen = (
    <button
      type="button"
      className="setup-ai-reopen"
      aria-label={t("onboarding.setup.ai.openAgain")}
      title={t("onboarding.setup.ai.openAgain")}
      onClick={onReopen}
    >
      <MeadowIcon shape="open" />
    </button>
  );
  const wait = (label: string) => (
    <span className="setup-ai-wait" role="status">
      <SpinnerIcon size={18} className="animate-spin" />
      {label}
    </span>
  );

  let controls;
  if (isKey || code) {
    const label = code
      ? t("onboarding.setup.ai.pasteCode")
      : t("settings.aiModels.cloud.enter");
    controls = (
      <form noValidate aria-busy={busy} onSubmit={submit}>
        <input
          autoFocus
          type={code ? "text" : "password"}
          autoComplete="off"
          spellCheck={false}
          maxLength={2048}
          readOnly={busy}
          aria-label={`${name}: ${label}`}
          aria-invalid={!!problem}
          placeholder={label}
          value={text}
          onChange={(event) => setText(event.target.value)}
        />
        {code && reopen}
        <button
          type="submit"
          className="setup-ai-act"
          disabled={!text.trim() || busy}
        >
          {busy
            ? t("settings.aiModels.cloud.checkingShort")
            : code
              ? plan("codeSignIn.finish")
              : t("settings.aiModels.cloud.save")}
        </button>
      </form>
    );
  } else if (doing.step === "installing") {
    controls = wait(plan("install.installing"));
  } else if (doing.step === "waiting") {
    controls = (
      <>
        {wait(t("onboarding.setup.ai.waiting"))}
        {reopen}
      </>
    );
  } else if (doing.step === "checking") {
    controls = wait(t("settings.aiModels.cloud.checkingShort"));
  } else {
    const missing = isMissing(provider);
    // Neither missing nor signed out: its own problem, which may have passed.
    const unwell = !missing && provider?.problem !== "not_signed_in";
    controls = (
      <button
        type="button"
        className="setup-ai-act"
        data-wide
        onClick={
          missing && !provider?.install && provider?.link
            ? () => void openUrl(provider.link!)
            : unwell
              ? onCheckAgain
              : onConnect
        }
      >
        {missing
          ? provider?.install
            ? t("onboarding.setup.ai.installAndSignIn")
            : plan("install.install")
          : plan(unwell ? "actions.check_again" : "actions.sign_in")}
      </button>
    );
  }
  return (
    <div className="setup-ai-controls">
      <div>{controls}</div>
      {problem && <p role="alert">{problem}</p>}
    </div>
  );
}
