import { Database } from "bun:sqlite";
import { randomBytes } from "node:crypto";
import {
  constants,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { copyFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import {
  previewCatalogue,
  seedImports,
  seedModels,
  type Catalogue,
  type Model,
} from "./models";
import { exclusive, id, root } from "./shared";

function file(path: string) {
  return lstatSync(path, { throwIfNoEntry: false })?.isFile();
}

export function profilePaths() {
  const data =
    process.platform === "win32"
      ? process.env.APPDATA!
      : process.platform === "darwin"
        ? join(homedir(), "Library/Application Support")
        : process.env.XDG_DATA_HOME || join(homedir(), ".local/share");
  return {
    installed: join(data, "com.talkmate.app"),
    preview: join(data, "com.talkmate.dev.w" + id),
  };
}

export function shouldSeedProfile(installed: string, preview: string) {
  return existsSync(installed) && !existsSync(preview);
}

// ServeMate runs the system Claude Code CLI. Its login and logout must
// act on this checkout's own configuration, even inside a Claude session.
export function previewEnvironment(preview: string, inherited = process.env) {
  const env = { ...inherited };
  for (const key of Object.keys(env)) {
    if (/^(CLAUDE_|CLAUDECODE$|ANTHROPIC_)/i.test(key)) delete env[key];
  }
  env.CLAUDE_CONFIG_DIR = join(preview, "server", "claude-config");
  return env;
}

function readSettings(path: string) {
  if (!file(path)) return {};
  try {
    return JSON.parse(readFileSync(path, "utf8")) ?? {};
  } catch {
    // Never print settings or a parse error containing part of a secret.
    throw new Error(
      "Could not read TalkMate settings. Try Preview desktop again.",
    );
  }
}

function pick(source: Record<string, unknown>, keys: string[]) {
  return Object.fromEntries(keys.map((key) => [key, source[key]]));
}

function preferences(installed: string, preview: string, models: Model[]) {
  const app =
    readSettings(join(installed, "settings_store.json")).settings ?? {};
  const server = readSettings(join(installed, "server", "config.json"));
  const local = (kind: Model["kind"], selected: unknown) => {
    const choices = models.filter((model) => model.kind === kind);
    return (
      choices.find((model) => model.id === selected) ??
      choices.find((model) => model.recommended) ??
      choices[0]
    )?.id;
  };
  const cleanup = local("text", server.cleanup?.model ?? app.cleanup_model);
  // Only copy preferences. ServeMate creates its own ID on first launch.
  // An online choice needs a separate sign-in, so start with installed models.
  const config = {
    key: "tms_" + randomBytes(32).toString("base64url"),
    speech_model: local("speech", server.speech_model),
    cleanup:
      cleanup && server.cleanup !== null
        ? { provider: "local", model: cleanup }
        : null,
    ...pick(server, [
      "writing_style",
      "automatic_styling",
      "category_styles",
      "chosen_places",
      "instructions",
      "dictation_languages",
      "auto_detect_language",
      "chatgpt_model",
      "claude_model",
      "antigravity_model",
      "chatgpt_effort",
      "claude_effort",
      "antigravity_effort",
    ]),
    cloud: pick(server.cloud ?? {}, [
      "openai_batch",
      "openai_realtime",
      "gemini_batch",
      "smart",
      "delay",
      "codex_model",
      "api_models",
      "efforts",
      "normal_speed",
    ]),
  };
  mkdirSync(join(preview, "server"), { recursive: true });
  writeFileSync(
    join(preview, "server", "config.json"),
    JSON.stringify(config),
    { mode: 0o600 },
  );

  // Leave bindings absent so TalkMate fills in the development hotkeys.
  // Never run an external script or register a second system-wide expander.
  const settings = {
    ...pick(app, [
      "audio_feedback",
      "audio_feedback_volume",
      "sound_theme",
      "dictation_sound",
      "selected_microphone",
      "selected_channel",
      "clamshell_microphone",
      "selected_output_device",
      "overlay_position",
      "overlay_style",
      "dictation_indicator",
      "live_transcription",
      "clipboard_handling",
      "auto_submit_key",
      "paste_delay_ms",
      "paste_delay_after_ms",
      "reliable_paste",
      "typing_tool",
      "extra_recording_buffer_ms",
      "vad_enabled",
      "recording_retention",
      "app_language",
      "theme",
      "keyboard_implementation",
      "end_with_full_stop",
      "spoken_formatting",
      "learn_vocabulary",
      "screen_vocabulary",
      "screenshot_recognition",
      "stop_phrase_enabled",
      "stop_phrase",
      "write_screen_text",
      "show_whats_new_on_update",
      "whats_new_last_seen_version",
      "update_setup_seen_version",
    ]),
    paste_method:
      app.paste_method === "external_script" ? undefined : app.paste_method,
    server_has_choices: true,
    onboarding_completed: true,
    autostart_enabled: false,
    update_checks_enabled: false,
    keep_running_on_close: false,
    show_talkmate_bar: false,
    typed_shortcuts: "off",
  };
  writeFileSync(
    join(preview, "settings_store.json"),
    JSON.stringify({ settings }),
    { mode: 0o600 },
  );
}

async function copyPersonalData(installed: string, preview: string) {
  const source = join(installed, "history.db");
  if (file(source)) {
    // The installed app can be recording. Let SQLite include committed WAL
    // entries and leave the original database and its journals alone.
    const db = new Database(source, { readonly: true });
    try {
      db.exec("PRAGMA busy_timeout = 3000");
      db.run("VACUUM INTO ?", [join(preview, "history.db")]);
    } finally {
      db.close();
    }
  }
  const copy = async (name: string) => {
    try {
      await copyFile(
        join(installed, name),
        join(preview, name),
        constants.COPYFILE_FICLONE,
      );
    } catch (error) {
      // A note or recording may have expired since the directory was read.
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
    }
  };
  for (const name of [
    "personal-vocabulary.json",
    "vocabulary-suggestions.json",
    "voice-shortcuts.json",
    "server/apps.json",
  ]) {
    if (file(join(installed, name))) await copy(name);
  }
  for (const [dir, suffix] of [
    ["notes", ".json"],
    ["recordings", ".wav"],
    ["screenshots", ".png"],
  ]) {
    const folder = join(installed, dir);
    if (!lstatSync(folder, { throwIfNoEntry: false })?.isDirectory()) continue;
    mkdirSync(join(preview, dir));
    for (const item of readdirSync(folder, { withFileTypes: true })) {
      if (item.isFile() && item.name.endsWith(suffix))
        await copy(join(dir, item.name));
    }
  }
}

// Keep the current window open during the copy. Only publish the snapshot
// if this checkout still gets to open, otherwise its next launch is fresh.
export async function seedProfile(
  installed: string,
  preview: string,
  cache: string,
  catalogue: Catalogue,
  {
    activate = async () => true,
    publicKey,
  }: { activate?: () => Promise<boolean>; publicKey?: string } = {},
) {
  if (!shouldSeedProfile(installed, preview)) return activate();
  const stage = mkdtempSync(preview + ".starting-");
  try {
    const ready = await exclusive(join(cache, "models.sqlite"), async () => {
      const from = join(installed, "server");
      const to = join(stage, "server");
      const shared = join(cache, "models");
      return [
        ...(await seedModels(
          previewCatalogue(catalogue, from, to, publicKey),
          join(from, "models"),
          shared,
          join(to, "models"),
        )),
        ...(await seedImports(
          join(from, "custom-models"),
          shared,
          join(to, "custom-models"),
        )),
      ];
    });
    preferences(installed, stage, ready);
    await copyPersonalData(installed, stage);
    if (!(await activate())) return false;
    renameSync(stage, preview);
    return true;
  } finally {
    rmSync(stage, { recursive: true, force: true });
  }
}

export function activateProfile(
  cache: string,
  activate: () => Promise<boolean>,
) {
  const { installed, preview } = profilePaths();
  const catalogue = JSON.parse(
    readFileSync(join(root, "server/src/catalogue.json"), "utf8"),
  );
  return seedProfile(installed, preview, cache, catalogue, { activate });
}
