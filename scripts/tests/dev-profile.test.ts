import { Database } from "bun:sqlite";
import { afterEach, expect, test } from "bun:test";
import crypto from "node:crypto";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { seedModels, type Model } from "../dev/models";
import {
  previewEnvironment,
  seedProfile,
  shouldSeedProfile,
} from "../dev/profile";
import { checkoutId, digest } from "../dev/shared";
import { requestDesktop } from "../dev/switch";

const folders: string[] = [];
afterEach(() => {
  for (const dir of folders.splice(0))
    rmSync(dir, { recursive: true, force: true });
});

function fixture() {
  const dir = mkdtempSync(join(tmpdir(), "talkmate's preview-"));
  folders.push(dir);
  const installed = join(dir, "installed");
  const preview = join(dir, "preview");
  const cache = join(dir, "cache");
  function put(name: string, data: unknown) {
    const path = join(installed, name);
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, typeof data === "string" ? data : JSON.stringify(data));
  }
  const read = (name: string) =>
    JSON.parse(readFileSync(join(preview, name), "utf8"));
  const launch = (target = preview, publicKey?: string) =>
    seedProfile(
      installed,
      target,
      cache,
      { version: 1, models },
      { publicKey },
    );
  return { dir, installed, preview, cache, put, read, launch };
}

const models: Model[] = ["nano", "full", "cleanup"].map((id) => ({
  id,
  file: id + ".gguf",
  bytes: id.length,
  sha256: digest(id),
  kind: id === "cleanup" ? "text" : "speech",
  family: id === "cleanup" ? "llama" : "cohere_v2",
  recommended: id !== "full",
}));

test("only a newly copied profile requests the startup model check, including online-only installations", async () => {
  const { installed, preview, put, read, launch } = fixture();
  expect(shouldSeedProfile(installed, preview)).toBe(false);
  put("server/config.json", {
    cloud: { speech: "openai_api", stored: ["openai_api"] },
    cleanup: { provider: "chatgpt" },
  });
  expect(shouldSeedProfile(installed, preview)).toBe(true);
  await launch();
  // A returning user without a speech model goes straight to its download.
  expect(read("settings_store.json").settings.onboarding_completed).toBe(true);
  const server = read("server/config.json");
  expect(server.cloud).toEqual({});
  expect(server.speech_model).toBeUndefined();
  expect(shouldSeedProfile(installed, preview)).toBe(false);
});

test("switching away during the first build leaves model setup pending on return", async () => {
  const { dir, installed, preview, cache, put, read } = fixture();
  put("server/config.json", { cloud: { speech: "openai_api" } });
  const a = checkoutId("slow");
  const b = checkoutId("next");
  const first = (await requestDesktop(cache, a, false))!;
  const next = (await requestDesktop(cache, b, false))!;
  const open = (activate: () => Promise<boolean>) =>
    seedProfile(
      installed,
      preview,
      cache,
      { version: 1, models },
      { activate },
    );
  try {
    const opened = await open(first.activate);
    expect(readdirSync(dir).some((name) => name.startsWith("preview"))).toBe(
      false,
    );
    expect(opened).toBe(false);
    expect(await next.activate()).toBe(true);
  } finally {
    first.release();
    next.release();
  }
  put("personal-vocabulary.json", ["updated while away"]);
  const again = (await requestDesktop(cache, a, false))!;
  try {
    expect(shouldSeedProfile(installed, preview)).toBe(true);
    expect(await open(again.activate)).toBe(true);
    expect(read("personal-vocabulary.json")).toEqual(["updated while away"]);
    expect(read("server/config.json").speech_model).toBeUndefined();
  } finally {
    again.release();
  }
});

test("the window switch still runs when there is no profile to copy or the preview already exists", async () => {
  const { installed, preview, cache, put, launch } = fixture();
  let calls = 0;
  const open = () =>
    seedProfile(
      installed,
      preview,
      cache,
      { version: 1, models },
      {
        activate: async () => {
          calls++;
          return false;
        },
      },
    );
  expect(await open()).toBe(false);
  expect(existsSync(preview)).toBe(false);
  put("personal-vocabulary.json", ["everyday"]);
  await launch();
  writeFileSync(join(preview, "personal-vocabulary.json"), "[]");
  expect(await open()).toBe(false);
  expect(calls).toBe(2);
  expect(readFileSync(join(preview, "personal-vocabulary.json"), "utf8")).toBe(
    "[]",
  );
});

test("Claude Code sign-in and sign-out use each preview's own configuration", () => {
  const { dir, preview } = fixture();
  const env = {
    PATH: "tools",
    CLAUDE_CONFIG_DIR: "everyday",
    CLAUDE_CODE_OAUTH_TOKEN: "private",
    ANTHROPIC_AUTH_TOKEN: "private",
    Anthropic_Api_Key: "private",
    CLAUDECODE: "1",
  };
  const first = previewEnvironment(preview, env);
  const second = previewEnvironment(join(dir, "second"), env);
  expect(first).toEqual({
    PATH: "tools",
    CLAUDE_CONFIG_DIR: join(preview, "server", "claude-config"),
  });
  expect(second.CLAUDE_CONFIG_DIR).not.toBe(first.CLAUDE_CONFIG_DIR);
  expect(env.CLAUDE_CONFIG_DIR).toBe("everyday");
  expect(existsSync(preview)).toBe(false);
});

// A one-use test key in the same format as the app's signed model list.
function signedList(json: string) {
  const { publicKey, privateKey } = crypto.generateKeyPairSync("ed25519");
  const raw = publicKey.export({ type: "spki", format: "der" }).subarray(-32);
  const id = crypto.randomBytes(8);
  const packet = (type: string, bytes: Buffer) =>
    Buffer.concat([Buffer.from(type), id, bytes]).toString("base64");
  const encode = (...lines: string[]) =>
    Buffer.from(lines.join("\n")).toString("base64");
  const proof = crypto.sign(
    null,
    crypto.createHash("blake2b512").update(json).digest(),
    privateKey,
  );
  const comment = "file:catalogue.json";
  const signed = crypto.sign(
    null,
    Buffer.concat([proof, Buffer.from(comment)]),
    privateKey,
  );
  return {
    key: encode("untrusted comment: test key", packet("Ed", raw)),
    signature: encode(
      "untrusted comment: test signature",
      packet("ED", proof),
      "trusted comment: " + comment,
      signed.toString("base64"),
    ),
  };
}

test("a verified newer catalogue adds downloaded speech without replacing bundled models", async () => {
  const { dir, preview, put, read, launch } = fixture();
  const extra = { ...models[0], id: "new", file: "new.gguf" };
  const json = JSON.stringify({
    version: 2,
    models: [
      extra,
      { ...extra, id: "nano", file: "replacement.gguf" },
      { ...extra, id: "other", family: "unknown", file: "other.gguf" },
      { ...extra, id: "text", kind: "text", file: "text.gguf" },
    ],
  });
  const { key, signature } = signedList(json);
  for (const name of ["new", "replacement", "other", "text"])
    put("server/models/" + name + ".gguf", "nano");
  put("server/config.json", { speech_model: "new" });
  put("server/signed-catalogue.json", { json, signature });
  await launch(preview, key);
  expect(read("server/config.json").speech_model).toBe("new");
  expect(read("server/signed-catalogue.json")).toEqual({ json, signature });
  expect(readdirSync(join(preview, "server/models"))).toEqual(["new.gguf"]);

  const untrusted = join(dir, "untrusted");
  put("server/signed-catalogue.json", { json: json + " ", signature });
  await launch(untrusted, key);
  expect(existsSync(join(untrusted, "server/signed-catalogue.json"))).toBe(
    false,
  );
  expect(existsSync(join(untrusted, "server/models/new.gguf"))).toBe(false);
});

test("each checkout takes one independent snapshot, including committed dictations still in the WAL", async () => {
  const { dir, installed, preview, put, read, launch } = fixture();
  put("personal-vocabulary.json", ["Málaga"]);
  put("vocabulary-suggestions.json", ["東京"]);
  put("voice-shortcuts.json", ["phrase"]);
  put("notes/one.json", { id: "one", html: "你好" });
  put("notes/one.tmp", "unfinished");
  put("recordings/talkmate-1.wav", "recording");
  put("screenshots/abc.png", "picture");
  const db = new Database(join(installed, "history.db"));
  try {
    db.exec(
      "PRAGMA journal_mode=WAL; PRAGMA user_version=11; CREATE TABLE transcription_history (id INTEGER PRIMARY KEY, text TEXT)",
    );
    db.run("INSERT INTO transcription_history VALUES (42, 'नमस्ते')");
    db.exec(
      "BEGIN; INSERT INTO transcription_history VALUES (43, 'unfinished')",
    );
    await launch();
    const copy = new Database(join(preview, "history.db"));
    try {
      expect(copy.query("PRAGMA user_version").get()).toEqual({
        user_version: 11,
      });
      expect(copy.query("SELECT * FROM transcription_history").all()).toEqual([
        { id: 42, text: "नमस्ते" },
      ]);
      copy.exec("DELETE FROM transcription_history");
    } finally {
      copy.close();
    }
    db.exec("ROLLBACK");
    expect(db.query("SELECT id FROM transcription_history").all()).toEqual([
      { id: 42 },
    ]);
  } finally {
    db.close();
  }
  expect(read("personal-vocabulary.json")).toEqual(["Málaga"]);
  expect(read("vocabulary-suggestions.json")).toEqual(["東京"]);
  expect(read("voice-shortcuts.json")).toEqual(["phrase"]);
  expect(read("notes/one.json").html).toBe("你好");
  expect(existsSync(join(preview, "notes/one.tmp"))).toBe(false);
  for (const name of ["recordings/talkmate-1.wav", "screenshots/abc.png"]) {
    expect(readFileSync(join(preview, name))).toEqual(
      readFileSync(join(installed, name)),
    );
    expect(statSync(join(installed, name)).nlink).toBe(1);
  }
  writeFileSync(join(preview, "voice-shortcuts.json"), "[]");
  rmSync(join(preview, "notes/one.json"));
  put("personal-vocabulary.json", ["updated"]);
  await launch();
  expect(read("voice-shortcuts.json")).toEqual([]);
  expect(read("personal-vocabulary.json")).toEqual(["Málaga"]);
  expect(existsSync(join(preview, "notes/one.json"))).toBe(false);
  const other = join(dir, "other");
  await launch(other);
  expect(readFileSync(join(other, "notes/one.json"), "utf8")).toContain("你好");
  expect(readFileSync(join(other, "voice-shortcuts.json"), "utf8")).toContain(
    "phrase",
  );
  expect(
    readFileSync(join(other, "personal-vocabulary.json"), "utf8"),
  ).toContain("updated");
});

test("the preview keeps personal settings and local choices without taking over accounts or system hotkeys", async () => {
  const { installed, preview, put, read, launch } = fixture();
  for (const model of models) put("server/models/" + model.file, model.id);
  put("server/models/full.gguf.device", "gpu");
  put("server/apps.json", [{ id: "talkmate", values: { punctuation: true } }]);
  const places = [
    { id: "app:mail", name: "Mail", guess: "email", category: "work_chat" },
  ];
  put("server/config.json", {
    id: "private",
    key: "private",
    port: 1234,
    speech_model: "full",
    cleanup: { provider: "local", model: "cleanup" },
    cloud: {
      speech: "openai_api",
      openai_realtime: true,
      stored: ["openai_api"],
      token: "private",
    },
    writing_style: "formal",
    chosen_places: places,
    dictation_languages: ["hi", "en"],
    instructions: { formal: "Use my style" },
    automatic_styling: false,
  });
  put("settings_store.json", {
    unrelated: "private",
    settings: {
      selected_microphone: "Mic",
      spoken_formatting: true,
      theme: "dark",
      onboarding_completed: false,
      keep_running_on_close: true,
      typed_shortcuts: "expand_on_space",
      bindings: { push_to_talk: { current_binding: "alt" } },
      cloud_speech: "openai_api",
      show_talkmate_bar: true,
      update_checks_enabled: true,
      autostart_enabled: true,
      preview_code: "private",
      talkmate_server: { key: "private" },
      paste_method: "external_script",
      external_script_path: "private",
      unknown_key: "private",
    },
  });
  const omitted = [
    "server/chatgpt.json",
    "server/tls-key.pem",
    "server/devices.json",
    "server/running.json",
    "server/models/unfinished.partial",
    "network-sync.json",
    "installation.json",
    "licensing.json",
    "clipboard.json",
  ];
  for (const name of omitted) put(name, "private");
  await launch();
  for (const name of omitted)
    expect(existsSync(join(preview, name))).toBe(false);
  expect(read("server/config.json")).toEqual({
    key: expect.stringMatching(/^tms_[a-zA-Z0-9_-]{43}$/),
    speech_model: "full",
    cleanup: { provider: "local", model: "cleanup" },
    cloud: { openai_realtime: true },
    writing_style: "formal",
    chosen_places: places,
    dictation_languages: ["hi", "en"],
    instructions: { formal: "Use my style" },
    automatic_styling: false,
  });
  expect(read("server/apps.json")).toEqual([
    { id: "talkmate", values: { punctuation: true } },
  ]);
  expect(read("settings_store.json")).toEqual({
    settings: {
      selected_microphone: "Mic",
      spoken_formatting: true,
      theme: "dark",
      onboarding_completed: true,
      server_has_choices: true,
      typed_shortcuts: "off",
      show_talkmate_bar: false,
      keep_running_on_close: false,
      update_checks_enabled: false,
      autostart_enabled: false,
    },
  });
  expect(
    readFileSync(join(preview, "server/models/full.gguf.device"), "utf8"),
  ).toBe("gpu");
  expect(readFileSync(join(installed, "server/config.json"), "utf8")).toContain(
    "private",
  );
});

test("imported models keep their choices, incomplete downloads and wrong receipts stay out", async () => {
  const { installed, preview, put, read, launch } = fixture();
  const id = "custom-" + digest("custom");
  const folder = "server/custom-models/" + id;
  const receipt = {
    name: "Local cleanup",
    family: "llama",
    digest: digest("custom"),
    bytes: 6,
    languages: [],
    vocabulary: false,
    token_times: false,
    template: ["<", ">"],
  };
  put(folder + "/model.json", receipt);
  put(folder + "/model.gguf", "custom");
  put(folder + "/extra", "unrelated");
  const bad = "server/custom-models/custom-" + digest("bad");
  put(bad + "/model.json", receipt);
  put(bad + "/model.gguf", "custom");
  put("server/models/nano.gguf", "oops");
  put("server/models/full.gguf", "full");
  put("server/config.json", {
    speech_model: "nano",
    cleanup: { provider: "local", model: id },
  });
  await launch();
  expect(read("server/config.json").cleanup).toEqual({
    provider: "local",
    model: id,
  });
  expect(read("server/config.json").speech_model).toBe("full");
  expect(read(folder + "/model.json")).toEqual(receipt);
  expect(statSync(join(installed, folder, "model.gguf")).nlink).toBe(1);
  expect(existsSync(join(preview, folder, "extra"))).toBe(false);
  expect(existsSync(join(preview, bad))).toBe(false);
  expect(existsSync(join(preview, "server/models/nano.gguf"))).toBe(false);
});

test("a broken import cannot displace a working speech model", async () => {
  const { preview, put, read, launch } = fixture();
  const hash = digest("audio");
  const id = "custom-" + hash;
  const folder = "server/custom-models/" + id;
  put(folder + "/model.json", { digest: hash, bytes: 5 });
  put(folder + "/model.gguf", "audio");
  put("server/config.json", { speech_model: id });
  put("server/models/nano.gguf", "nano");
  await launch();
  expect(read("server/config.json").speech_model).toBe("nano");
  expect(existsSync(join(preview, folder))).toBe(false);
});

test("a missing online provider uses the installed recommendations and an explicit cleanup opt-out survives", async () => {
  const { dir, put, read, launch } = fixture();
  for (const model of models) put("server/models/" + model.file, model.id);
  put("server/config.json", {
    cloud: { speech: "gemini_api", stored: ["gemini_api"] },
    cleanup: { provider: "chatgpt", model: "online" },
  });
  await launch();
  const first = read("server/config.json");
  expect(first.speech_model).toBe("nano");
  expect(first.cleanup).toEqual({ provider: "local", model: "cleanup" });
  expect(first.cloud).toEqual({});
  put("server/config.json", { cleanup: null });
  const other = join(dir, "other");
  await launch(other);
  const second = JSON.parse(
    readFileSync(join(other, "server/config.json"), "utf8"),
  );
  expect(second.cleanup).toBeNull();
  expect(second.key).not.toBe(first.key);
});

test("a Mac gets the verified Core ML package, ignoring other files in its folder", async () => {
  const { dir, installed, put, preview } = fixture();
  const folder = "speech-coreml";
  const files = ["parakeet_vocab.json", "config.json", "LICENSE", "NOTICE"];
  for (const part of [
    "Preprocessor",
    "Encoder",
    "Decoder",
    "JointDecisionv3",
  ]) {
    for (const file of [
      "analytics/coremldata.bin",
      "coremldata.bin",
      "metadata.json",
      "model.mil",
      "weights/weight.bin",
    ]) {
      files.push(part + ".mlmodelc/" + file);
    }
  }
  for (const path of files) put(folder + "/" + path, path);
  put(folder + "/extra", "ignored");
  const content = files.join("");
  const model = {
    ...models[0],
    coreml: { folder, bytes: content.length, sha256: digest(content) },
  };
  const cache = join(dir, "cache");
  const last = files[files.length - 1];
  put(folder + "/" + last, "x".repeat(last.length));
  expect(
    await seedModels([model], installed, cache, preview, "darwin"),
  ).toEqual([]);
  put(folder + "/" + last, last);
  expect(
    await seedModels([model], installed, cache, preview, "darwin"),
  ).toEqual([model]);
  expect(readFileSync(join(preview, folder, last), "utf8")).toBe(last);
  expect(existsSync(join(preview, folder, "extra"))).toBe(false);
});

test("a missing installation is fine and an interrupted snapshot can retry", async () => {
  const { dir, preview, put, launch } = fixture();
  await launch();
  expect(existsSync(preview)).toBe(false);
  put("history.db", "broken database");
  await expect(launch()).rejects.toThrow();
  expect(readdirSync(dir).some((name) => name.startsWith("preview"))).toBe(
    false,
  );
  put("history.db", "");
  await launch();
  expect(existsSync(join(preview, "history.db"))).toBe(true);
});
