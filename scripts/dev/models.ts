import { createHash, randomUUID } from "node:crypto";
import {
  createReadStream,
  existsSync,
  linkSync,
  mkdirSync,
  readFileSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { copyFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import { cacheRoot, exclusive, id, root } from "./shared";

type Model = {
  file: string;
  bytes: number;
  sha256: string;
  recommended?: boolean;
};

// ServeMate installs a model by renaming a finished download and removes
// only its directory entry. Share those immutable bytes between dev copies.
// Never link to the installed app's files, or read its settings or accounts.
export async function seedModels(
  models: Model[],
  installed: string,
  cache: string,
  preview: string,
) {
  for (const { file, bytes, sha256, recommended } of models) {
    if (
      !recommended ||
      !/^[A-Za-z0-9_.-]+\.gguf$/.test(file) ||
      !/^[a-f0-9]{64}$/.test(sha256)
    )
      continue;
    const source = join(installed, file);
    const shared = join(cache, sha256);
    const target = join(preview, file);
    if (existsSync(target)) continue;
    if (!existsSync(shared)) {
      if (!existsSync(source) || statSync(source).size !== bytes) continue;
      mkdirSync(cache, { recursive: true });
      const temporary = join(cache, randomUUID());
      try {
        await copyFile(source, temporary);
        const checksum = createHash("sha256");
        for await (const chunk of createReadStream(temporary))
          checksum.update(chunk);
        if (checksum.digest("hex") !== sha256) continue;
        renameSync(temporary, shared);
      } finally {
        rmSync(temporary, { force: true });
      }
    }
    mkdirSync(preview, { recursive: true });
    try {
      linkSync(shared, target);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "EXDEV") throw error;
      await copyFile(shared, target);
    }
  }
}

export async function prepareModels(session: string) {
  const stamp = join(session, "initial-models");
  if (existsSync(stamp)) return;
  const data =
    process.platform === "win32"
      ? process.env.APPDATA!
      : process.platform === "darwin"
        ? join(homedir(), "Library/Application Support")
        : process.env.XDG_DATA_HOME || join(homedir(), ".local/share");
  const catalogue = JSON.parse(
    readFileSync(join(root, "server/src/catalogue.json"), "utf8"),
  );
  const cache = cacheRoot();
  await exclusive(join(cache, "models.sqlite"), async () => {
    await seedModels(
      catalogue.models,
      join(data, "com.talkmate.app", "server", "models"),
      join(cache, "models"),
      join(data, "com.talkmate.dev.w" + id, "server", "models"),
    );
    writeFileSync(stamp, "ready");
  });
}
