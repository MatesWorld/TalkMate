// What the tests use in place of the app's models: a status as the bridge
// reports it (src-tauri/src/commands/ai_models.rs), and a stand-in for the
// bridge's commands that changes it.

type Meter = { label: string; value: number | string | boolean };

type ProviderInstallFixture = {
  command: string;
  installing: boolean;
  failed: boolean;
};

type TextProviderFixture = {
  id: string;
  name: string;
  kind: string;
  ready: boolean;
  problem: string | null;
  action: string | null;
  link: string | null;
  writing_style: boolean;
  account: string | null;
  models: { id: string; name: string }[];
  default_model: string | null;
  dictation_model?: string | null;
  install: ProviderInstallFixture | null;
  version: string | null;
  latest_version: string | null;
};

const speech = (
  id: string,
  name: string,
  badge: string,
  meters: Meter[],
  extra: object = {},
) => ({
  id,
  name,
  kind: "speech",
  badge,
  recommended: false,
  more: false,
  meters,
  bytes: 500_000_000,
  vocabulary: false,
  language: false,
  languages: ["en"],
  writing_style: false,
  installed: false,
  downloading: null as number | null,
  preparing: false,
  ...extra,
});

const text = (
  id: string,
  name: string,
  badge: string,
  meters: Meter[],
  extra: object = {},
) => ({ ...speech(id, name, badge, meters, extra), kind: "text" });

export type AiModelsFixture = ReturnType<typeof aiModelsStatus>;

/**
 * A status with the catalogue's models. `installed` are the downloaded ones.
 * `speech` and `cleanup` are the models in use; both must be installed.
 */
export function aiModelsStatus({
  installed = ["fluid_speech_pro", "s1_mini"],
  speech: speechInUse = "fluid_speech_pro" as string | null,
  cleanup = "s1_mini" as string | null,
  languages = {} as Record<string, string[]>,
} = {}) {
  const models = [
    speech("cohere_transcribe_2_nano", "Cohere Transcribe 2 Nano", "Smallest", [
      { label: "Speed", value: 5 },
      { label: "Accuracy", value: 4 },
      { label: "Languages", value: "14" },
      { label: "Memory", value: "0.8 GB" },
    ]),
    speech(
      "fluid_speech_pro",
      "Fluid Speech Pro",
      "Best for most",
      [
        { label: "Speed", value: 5 },
        { label: "Accuracy", value: 4 },
        { label: "Languages", value: "25" },
        { label: "Memory", value: "1 GB" },
      ],
      { recommended: true, bytes: 800_000_000 },
    ),
    speech(
      "qwen3_asr",
      "Qwen3-ASR 1.7B",
      "Fewest mistakes",
      [
        { label: "Speed", value: 2 },
        { label: "Accuracy", value: 5 },
        { label: "Languages", value: "30" },
        { label: "Memory", value: "2.6 GB" },
      ],
      { language: true, bytes: 2_200_000_000 },
    ),
    speech(
      "rumble_2_flash",
      "Rumble 2 Flash",
      "Quick on any computer",
      [
        { label: "Speed", value: 4 },
        { label: "Accuracy", value: 3 },
        { label: "Languages", value: "30" },
        { label: "Memory", value: "0.7 GB" },
      ],
      { more: true },
    ),
    text(
      "s1_mini",
      "S1-mini",
      "Best for most",
      [
        { label: "Short messages", value: 4 },
        { label: "Long dictation", value: 5 },
        { label: "Makes lists", value: 4 },
        { label: "Writing style", value: true },
        { label: "Memory", value: "0.9 GB" },
      ],
      { recommended: true, writing_style: true, bytes: 200_000_000 },
    ),
    text(
      "emberon_2",
      "Emberon-2",
      "Best short messages",
      [
        { label: "Short messages", value: 5 },
        { label: "Long dictation", value: 5 },
        { label: "Makes lists", value: 0 },
        { label: "Writing style", value: false },
        { label: "Memory", value: "0.4 GB" },
      ],
      { bytes: 200_000_000 },
    ),
  ].map((model) => ({
    ...model,
    installed: installed.includes(model.id),
    languages: languages[model.id] ?? model.languages,
  }));
  return {
    computer: "Test PC",
    system: "Windows",
    linked: false,
    models,
    new_models: [] as string[],
    plan: {
      name: "Your AI plan",
      badge: "No download",
      meters: [
        { label: "Writing style", value: true },
        { label: "Memory", value: "None" },
        { label: "Internet", value: "Needed" },
      ] as Meter[],
    },
    text: [
      {
        id: "chatgpt",
        name: "ChatGPT",
        kind: "chat",
        ready: false,
        problem: "not_signed_in",
        action: "sign_in",
        link: null,
        writing_style: true,
        account: null,
        models: [
          { id: "gpt-luna", name: "GPT Luna" },
          { id: "gpt-sol", name: "GPT Sol" },
        ],
        default_model: "gpt-luna",
        install: null,
        version: null,
        latest_version: null,
      },
      {
        id: "codex",
        name: "Codex",
        kind: "chat",
        ready: false,
        problem: "not_signed_in",
        action: "sign_in",
        link: "https://developers.openai.com/codex/cli/",
        writing_style: true,
        account: null,
        models: [{ id: "gpt-6.3-astra", name: "GPT-6.3 Astra" }],
        default_model: "gpt-6.3-astra",
        dictation_model: "gpt-6.3-astra",
        install: {
          command: "codex update",
          installing: false,
          failed: false,
        },
        version: "0.10.0",
        latest_version: "0.10.0",
      },
      {
        id: "claude_code",
        name: "Claude Code",
        kind: "chat",
        ready: false,
        problem: "not_installed",
        action: "install",
        link: "https://claude.com/product/claude-code",
        writing_style: true,
        account: null,
        models: [{ id: "claude-haiku-4-5", name: "Claude Haiku 4.5" }],
        default_model: "claude-haiku-4-5",
        install: null,
        version: null,
        latest_version: null,
      },
    ] as TextProviderFixture[],
    speech: speechInUse,
    cleanup: cleanup
      ? {
          provider: "local",
          kind: "completion",
          model: cleanup as string | null,
          ready: true,
          writing_style: cleanup === "s1_mini",
        }
      : null,
    writing_style: null as string | null,
    dictation_languages: ["en"],
    auto_detect_language: false,
    devices: [] as {
      id: string;
      name: string;
      kind: string;
      system: string;
      created: number;
      active: number;
    }[],
    pairing: false,
    pairing_digits: false,
    on_network: false,
  };
}

/**
 * Stands in for the bridge in a page: pass it to `addInitScript` with a
 * status, before the script that sets up `__TAURI_INTERNALS__`. That script
 * hands every command to `aiModels.handle`, which answers the bridge's own
 * (and returns undefined for the rest), and sets `aiModels.emit` to deliver
 * an `ai-models-status` event.
 */
export function installAiModels(status: AiModelsFixture) {
  const model = (id: string) => status.models.find((one) => one.id === id)!;
  const provider = (id: string) => status.text.find((one) => one.id === id);
  const mock = {
    status,
    /** The bridge's commands so far, as "name" or "name:id". */
    calls: [] as string[],
    emit: undefined as undefined | ((status: AiModelsFixture) => void),
    /** A download stays at 0% until `finishDownload`. */
    holdDownloads: false,
    /** A prepared speech model stays `preparing` until `finishPreparing`. */
    holdPreparing: false,
    /** An official CLI install/upgrade stays `installing` until `finishInstall`. */
    holdInstalls: false,
    /** Commands fail, as when the models cannot be reached. */
    offline: false,
    /** The problem the provider's check finds in a new API key, if any. */
    keyCheck: null as string | null,
    /** A new API key's check runs until `finishKeyCheck`. */
    holdKeyCheck: false,
    finishKeyCheck: () => {},
    /** Tells the windows, as the bridge does on every change. */
    push() {
      mock.status = JSON.parse(JSON.stringify(mock.status));
      status = mock.status;
      mock.emit?.(mock.status);
    },
    progress(id: string, fraction: number) {
      model(id).downloading = fraction;
      mock.push();
    },
    finishDownload(id: string, succeeded = true) {
      model(id).downloading = null;
      model(id).installed = succeeded;
      mock.push();
    },
    finishPreparing() {
      for (const one of status.models) one.preparing = false;
      mock.push();
    },
    finishInstall(
      id: string,
      outcome: {
        succeeded?: boolean;
        version?: string | null;
        latest_version?: string | null;
        ready?: boolean;
      } = {},
    ) {
      const target = provider(id);
      if (!target) return;
      const succeeded = outcome.succeeded ?? true;
      if (target.install) {
        target.install.installing = false;
        target.install.failed = !succeeded;
      }
      if (succeeded) {
        if (target.problem === "not_installed" || target.action === "install") {
          if (target.install && id === "codex")
            target.install.command = "codex update";
          target.ready = outcome.ready ?? false;
          target.problem = target.ready ? null : "not_signed_in";
          target.action = target.ready ? null : "sign_in";
        }
        if (outcome.version !== undefined) target.version = outcome.version;
        if (outcome.latest_version !== undefined)
          target.latest_version = outcome.latest_version;
      }
      mock.push();
    },
    handle(command: string, args: any): { value: unknown } | undefined {
      if (command === "get_ai_models") return { value: mock.status };
      const known = [
        "change_ai_models_settings",
        "download_ai_model",
        "remove_ai_model",
        "prepare_speech_model",
        "check_ai_plans",
        "sign_in_chatgpt",
        "sign_out_chatgpt",
        "sign_out_antigravity",
        "sign_out_claude_code",
        "install_ai_plan",
        "codex_account",
        "sign_in_ai_plan",
        "finish_ai_plan_sign_in",
        "change_cloud_speech",
        "save_api_key",
        "create_pairing_code",
        "cancel_pairing_code",
        "disconnect_device",
        "find_computers",
        "connect_to_computer",
        "disconnect_from_computer",
        "open_ai_models_page",
      ];
      if (!known.includes(command)) return undefined;
      mock.calls.push(
        command === "codex_account"
          ? `codex_account:${args.action}`
          : command === "change_cloud_speech"
            ? `change_cloud_speech:${args.provider}`
            : command === "install_ai_plan"
              ? `install_ai_plan:${args.provider}`
              : args?.id
                ? `${command}:${args.id}${args.unused ? ":unused" : ""}`
                : command,
      );
      if (mock.offline)
        throw { problem: "unreachable", message: "cannot be reached" };
      if (command === "save_api_key" && args.key !== null) {
        const check = () => {
          if (args.key.length < 8) throw { problem: "key_format" };
          if (mock.keyCheck === "invoke_error") throw new Error("IPC failure");
          if (mock.keyCheck)
            throw { problem: mock.keyCheck, message: "synthetic check" };
          provider(args.provider)!.ready = true;
          mock.push();
          return null;
        };
        if (!mock.holdKeyCheck) return { value: check() };
        return {
          value: new Promise((resolve, reject) => {
            mock.finishKeyCheck = () => {
              try {
                resolve(check());
              } catch (problem) {
                reject(problem);
              }
            };
          }),
        };
      }
      let value: unknown = null;
      if (command === "download_ai_model") {
        model(args.id).downloading = 0;
        if (!mock.holdDownloads) {
          model(args.id).downloading = null;
          model(args.id).installed = true;
        }
      } else if (command === "remove_ai_model") {
        model(args.id).downloading = null;
        model(args.id).installed = false;
        value = true;
      } else if (command === "change_ai_models_settings") {
        const change = args.change;
        if (change.cloud) {
          const {
            provider: id,
            model,
            effort,
            fast,
            ...options
          } = change.cloud;
          Object.assign((status as any).cloud, options);
          const p = provider(id);
          if (p) {
            if (model) {
              p.default_model = model;
              if (status.cleanup) status.cleanup.model = model;
            }
            if (effort) Object.assign(p, { effort });
            if (fast !== undefined) Object.assign(p, { fast });
          }
        }
        if (change.dictation_languages)
          status.dictation_languages = change.dictation_languages;
        if (change.auto_detect_language !== undefined)
          status.auto_detect_language = change.auto_detect_language;
        if (change.speech_model) status.speech = change.speech_model;
        if (change.cleanup_provider === "") status.cleanup = null;
        else if (change.cleanup_provider)
          status.cleanup = {
            provider: change.cleanup_provider,
            kind: change.cleanup_provider === "local" ? "completion" : "chat",
            model: change.cleanup_model ?? null,
            ready: true,
            writing_style: change.cleanup_model !== "emberon_2",
          };
        else if (change.cleanup_model && status.cleanup)
          status.cleanup.model = change.cleanup_model;
        if (change.writing_style) status.writing_style = change.writing_style;
        if (change.answered_new_models)
          status.new_models = status.new_models.filter(
            (id) => !change.answered_new_models.includes(id),
          );
        mock.calls.push(`settings:${JSON.stringify(change)}`);
      } else if (command === "prepare_speech_model") {
        if (mock.holdPreparing && args.id) model(args.id).preparing = true;
      } else if (command === "install_ai_plan") {
        const target = provider(args.provider);
        if (target?.install) {
          target.install.installing = true;
          target.install.failed = false;
          if (!mock.holdInstalls) {
            target.install.installing = false;
            if (
              target.problem === "not_installed" ||
              target.action === "install"
            ) {
              target.problem = "not_signed_in";
              target.action = "sign_in";
            }
          }
        }
      } else if (command === "codex_account") {
        const codex = provider("codex");
        if (codex) {
          if (args.action === "sign_in") {
            codex.ready = true;
            codex.problem = null;
            codex.action = null;
          } else if (args.action === "sign_out") {
            codex.ready = false;
            codex.problem = "not_signed_in";
            codex.action = "sign_in";
            if (status.cleanup?.provider === "codex") {
              status.cleanup = {
                provider: "local",
                kind: "completion",
                model: "s1_mini",
                ready: true,
                writing_style: true,
              };
            }
          }
          value = codex.ready
            ? "ready"
            : codex.problem === "not_installed"
              ? "not_installed"
              : codex.problem === "not_signed_in"
                ? "not_signed_in"
                : "unavailable";
        } else {
          value = "not_installed";
        }
      } else if (command === "sign_in_ai_plan") {
        value = "https://accounts.google.com/sign-in";
      } else if (command === "finish_ai_plan_sign_in") {
        const plan = provider(args.provider)!;
        plan.ready = true;
        plan.problem = null;
        plan.action = null;
        plan.dictation_model = "gemini-4-neon";
      } else if (command === "save_api_key") {
        provider(args.provider)!.ready = false;
        if (status.cleanup?.provider === args.provider) status.cleanup = null;
        if ((status as any).cloud?.speech === args.provider)
          (status as any).cloud.speech = "local";
      } else if (command === "change_cloud_speech") {
        if (
          args.provider &&
          (!provider(args.provider)?.ready ||
            (status.linked && args.provider !== "codex"))
        )
          throw {
            problem: "not_available",
            message: "Speech provider is not ready",
          };
        if (!status.linked && (status as any).cloud)
          (status as any).cloud.speech = args.provider ?? "local";
      } else if (command === "sign_out_chatgpt") {
        const chatgpt = provider("chatgpt");
        if (chatgpt) {
          chatgpt.ready = false;
          chatgpt.problem = "not_signed_in";
          chatgpt.action = "sign_in";
        }
      } else if (command === "sign_out_antigravity") {
        const anti = provider("antigravity");
        if (anti) {
          anti.ready = false;
          anti.problem = "not_signed_in";
          anti.action = "sign_in";
        }
      } else if (command === "sign_out_claude_code") {
        const claude = provider("claude_code");
        if (claude) {
          claude.ready = false;
          claude.problem = "not_signed_in";
          claude.action = "sign_in";
          if (status.cleanup?.provider === "claude_code") {
            status.cleanup = {
              provider: "local",
              kind: "completion",
              model: "s1_mini",
              ready: true,
              writing_style: true,
            };
          }
        }
      } else if (command === "create_pairing_code") {
        status.pairing = true;
        status.pairing_digits = true;
        value = {
          code: "482913",
          link: "talkmate://pair?v=1&code=482913",
          expires_in: 120,
        };
      } else if (command === "cancel_pairing_code") {
        status.pairing = false;
        status.pairing_digits = false;
      } else if (command === "disconnect_device") {
        status.devices = status.devices.filter(
          (device) => device.id !== args.id,
        );
      } else if (
        command === "find_computers" ||
        command === "connect_to_computer" ||
        command === "disconnect_from_computer"
      ) {
        throw { problem: "not_available", message: "not available yet" };
      }
      mock.push();
      return { value };
    },
  };
  (window as any).aiModels = mock;
}
