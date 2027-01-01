import { createHash, randomUUID } from "node:crypto";
import {
  constants,
  createReadStream,
  existsSync,
  linkSync,
  lstatSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { copyFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { verifySignedFile } from "../release/updater";

type Download = {
  bytes: number;
  sha256: string;
};

export type Model = Download & {
  id: string;
  kind: "speech" | "text";
  family?: string;
  file: string;
  recommended?: boolean;
  coreml?: Download & { folder: string };
};

export type Catalogue = { version: number; models: Model[] };

// ServeMate hashes a Core ML package in download order (models.rs, coreml_files).
const coreMLFiles = [
  "parakeet_vocab.json",
  "config.json",
  "LICENSE",
  "NOTICE",
  ...["Preprocessor", "Encoder", "Decoder", "JointDecisionv3"].flatMap((name) =>
    [
      "analytics/coremldata.bin",
      "coremldata.bin",
      "metadata.json",
      "model.mil",
      "weights/weight.bin",
    ].map((file) => join(name + ".mlmodelc", file)),
  ),
];

function size(path: string) {
  const info = lstatSync(path, { throwIfNoEntry: false });
  return info?.isFile() ? info.size : 0;
}

// Mirror ServeMate's app-managed catalogue. A newer signed list can add
// speech models but cannot replace a bundled choice or change the defaults.
export function previewCatalogue(
  bundled: Catalogue,
  installed: string,
  preview: string,
  publicKey?: string,
) {
  const saved = "signed-catalogue.json";
  const path = join(installed, saved);
  const legacy = join(installed, "catalogue.json");
  let json: string, signature: string, published: Catalogue;
  try {
    if (size(path)) {
      ({ json, signature } = JSON.parse(readFileSync(path, "utf8")));
    } else if (size(legacy) && size(legacy + ".sig")) {
      json = readFileSync(legacy, "utf8");
      signature = readFileSync(legacy + ".sig", "utf8");
    } else return bundled.models;
    if (typeof json !== "string" || typeof signature !== "string")
      return bundled.models;
    verifySignedFile(Buffer.from(json), signature, publicKey);
    published = JSON.parse(json);
    if (
      !Number.isSafeInteger(published.version) ||
      published.version <= bundled.version ||
      !Array.isArray(published.models)
    )
      return bundled.models;
  } catch {
    // A broken or untrusted saved list does not prevent offline startup.
    return bundled.models;
  }
  const speech = bundled.models.filter((model) => model.kind === "speech");
  const added = published.models.filter(
    (model) =>
      model?.kind === "speech" &&
      model.family &&
      speech.some((known) => known.family === model.family) &&
      !bundled.models.some((known) => known.id === model.id),
  );
  if (!added.length) return bundled.models;
  // Give the preview server exactly the bytes it will independently verify.
  mkdirSync(preview, { recursive: true });
  writeFileSync(join(preview, saved), JSON.stringify({ json, signature }), {
    mode: 0o600,
  });
  return [
    ...bundled.models,
    ...added.map((model) => ({ ...model, recommended: false })),
  ];
}

async function shareCachedFile(shared: string, target: string) {
  try {
    linkSync(shared, target);
  } catch (error) {
    // The local cache and app data may live on different volumes.
    const code = (error as NodeJS.ErrnoException).code;
    if (code !== "EXDEV" && code !== "ENOTSUP" && code !== "EPERM") throw error;
    await copyFile(shared, target, constants.COPYFILE_EXCL);
  }
}

// ServeMate installs a model by renaming a finished download and removes
// only its directory entry. Share those immutable bytes between dev copies.
// The first copy always has its own bytes, separate from everyday TalkMate.
async function reuse(
  { bytes, sha256 }: Download,
  source: string,
  cache: string,
  target: string,
  files = [""],
) {
  if (
    !/^[a-f0-9]{64}$/.test(sha256) ||
    !Number.isSafeInteger(bytes) ||
    bytes <= 0
  )
    return false;
  const complete = (root: string) =>
    files.reduce((sum, file) => sum + size(join(root, file)), 0) === bytes;
  if (existsSync(target) || !complete(source)) return false;
  const shared = join(cache, sha256);
  if (!existsSync(shared)) {
    const temporary = join(cache, randomUUID());
    try {
      const checksum = createHash("sha256");
      for (const file of files) {
        const dest = join(temporary, file);
        mkdirSync(dirname(dest), { recursive: true });
        await copyFile(join(source, file), dest);
        for await (const chunk of createReadStream(dest))
          checksum.update(chunk);
      }
      if (checksum.digest("hex") !== sha256) return false;
      renameSync(temporary, shared);
    } finally {
      rmSync(temporary, { force: true, recursive: true });
    }
  }
  if (!complete(shared)) return false;
  for (const file of files) {
    const dest = join(target, file);
    mkdirSync(dirname(dest), { recursive: true });
    await shareCachedFile(join(shared, file), dest);
  }
  return true;
}

export async function seedModels(
  models: Model[],
  installed: string,
  cache: string,
  preview: string,
  platform = process.platform,
) {
  const ready: Model[] = [];
  for (const model of models) {
    const pack = platform === "darwin" ? model.coreml : undefined;
    const file = pack ? pack.folder : model.file;
    if (!/^[A-Za-z0-9_.-]+(?:\.gguf|-coreml)$/.test(file)) continue;
    const source = join(installed, file);
    const target = join(preview, file);
    const copied = await reuse(
      pack ?? model,
      source,
      cache,
      target,
      pack ? coreMLFiles : undefined,
    );
    if (!copied) continue;
    ready.push(model);
    // A completed device benchmark saves a long delay on first dictation.
    if (size(source + ".device") === 3)
      await copyFile(source + ".device", target + ".device");
    // ServeMate prepares this decoder locally. Its base model and decoder
    // version determine the bytes (server/src/models/cohere.rs).
    const context = ".context-v2.3";
    const decoderBytes = 160_438_560;
    if (
      model.id === "cohere_transcribe_2" &&
      size(source + context) === decoderBytes
    ) {
      const shared = join(cache, model.sha256 + context);
      if (size(shared) !== decoderBytes) {
        const temporary = join(cache, randomUUID());
        try {
          await copyFile(source + context, temporary);
          renameSync(temporary, shared);
        } finally {
          rmSync(temporary, { force: true });
        }
      }
      await shareCachedFile(shared, target + context);
    }
  }
  return ready;
}

function strings(value: unknown): value is string[] {
  return (
    Array.isArray(value) && value.every((item) => typeof item === "string")
  );
}

// Match ServeMate's Receipt::card. A file that its registry skips must
// never be selected over a working model.
function importedModel(id: string, json: string): Model | undefined {
  let info;
  try {
    info = JSON.parse(json);
  } catch {
    return;
  }
  if (
    typeof info?.digest !== "string" ||
    id !== "custom-" + info.digest ||
    typeof info.name !== "string" ||
    typeof info.family !== "string" ||
    !info.family ||
    !strings(info.languages) ||
    typeof info.vocabulary !== "boolean" ||
    typeof info.token_times !== "boolean"
  )
    return;
  const text = info.family === "llama";
  if (
    text
      ? !strings(info.template) || info.template.length !== 2
      : info.template != null
  )
    return;
  return {
    id,
    kind: text ? "text" : "speech",
    file: "model.gguf",
    bytes: info.bytes,
    sha256: info.digest,
  };
}

// Imported models have a receipt instead of a catalogue entry.
export async function seedImports(
  installed: string,
  cache: string,
  preview: string,
) {
  const ready: Model[] = [];
  if (!lstatSync(installed, { throwIfNoEntry: false })?.isDirectory())
    return ready;
  for (const entry of readdirSync(installed, { withFileTypes: true })) {
    const id = entry.name;
    if (!entry.isDirectory() || !/^custom-[a-f0-9]{64}$/.test(id)) continue;
    const source = join(installed, id);
    const receipt = join(source, "model.json");
    if (!size(receipt)) continue;
    const json = readFileSync(receipt, "utf8");
    const model = importedModel(id, json);
    if (!model) continue;
    const target = join(preview, id);
    if (
      await reuse(
        model,
        join(source, model.file),
        cache,
        join(target, model.file),
      )
    ) {
      writeFileSync(join(target, "model.json"), json, { mode: 0o600 });
      ready.push(model);
    }
  }
  return ready;
}
