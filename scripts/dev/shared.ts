import { Database } from "bun:sqlite";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join, resolve, sep } from "node:path";

export const root = realpathSync(join(import.meta.dir, "../.."));

export function digest(value: string | Buffer) {
  return createHash("sha256").update(value).digest("hex");
}

export function git(cwd: string, ...args: string[]) {
  return execFileSync("git", args, {
    cwd,
    windowsHide: true,
    encoding: "utf8",
    maxBuffer: 16 * 1024 * 1024,
  }).trimEnd();
}

export function checkoutId(path: string) {
  return digest(process.platform === "win32" ? path.toLowerCase() : path).slice(
    0,
    16,
  );
}

export const id = checkoutId(root);
export function branchName() {
  return (
    git(root, "branch", "--show-current").replace(/^t3\//, "") || basename(root)
  );
}

export function cacheRoot() {
  const common = realpathSync(
    git(root, "rev-parse", "--path-format=absolute", "--git-common-dir"),
  );
  const base =
    process.platform === "win32"
      ? process.env.LOCALAPPDATA!
      : process.platform === "darwin"
        ? join(homedir(), "Library", "Caches")
        : process.env.XDG_CACHE_HOME || join(homedir(), ".cache");
  return join(base, "TalkMateDev", checkoutId(common));
}

// SQLite releases the lock even if T3 closes a terminal during a build.
export function tryLock(
  file: string,
  shared = false,
): (() => void) | undefined {
  mkdirSync(dirname(file), { recursive: true });
  const db = new Database(file);
  try {
    db.exec(
      shared ? "BEGIN; SELECT count(*) FROM sqlite_schema" : "BEGIN EXCLUSIVE",
    );
    return () => db.close();
  } catch (error) {
    db.close();
    if ((error as { code?: string }).code !== "SQLITE_BUSY") throw error;
  }
}

export async function exclusive<T>(file: string, body: () => Promise<T>) {
  let release = tryLock(file);
  if (!release) console.log("Waiting for the other build to finish…");
  while (!release) {
    await Bun.sleep(250);
    release = tryLock(file);
  }
  try {
    return await body();
  } finally {
    release();
  }
}

export async function run(cmd: string[], cwd = root, env = process.env) {
  const child = Bun.spawn(cmd, {
    cwd,
    env,
    stdin: "ignore",
    stdout: "inherit",
    stderr: "inherit",
  });
  const code = await child.exited;
  if (code !== 0) throw new Error(`${cmd[0]} failed (${code}).`);
}

// Match Git's blob ID so committing a change doesn't invalidate a build.
function blob(path: string) {
  const bytes = readFileSync(path);
  return createHash("sha1")
    .update(`blob ${bytes.length}\0`)
    .update(bytes)
    .digest("hex");
}

// Git already knows the contents of unmodified files. Reading every vendor
// source again on every launch can be very slow on Windows.
export function sources(cwd: string, paths: string[]) {
  const pathsInGit = git(
    cwd,
    "ls-files",
    "-z",
    "-t",
    "--stage",
    "--cached",
    "--modified",
    "--others",
    "--exclude-standard",
    "--",
    ...paths,
  );
  const files = new Map<string, string>();
  for (const entry of pathsInGit.split("\0")) {
    if (!entry) continue;
    if (entry.startsWith("? ")) {
      const name = entry.slice(2);
      files.set(name, blob(join(cwd, name)));
      continue;
    }
    const [status, , oid] = entry.split(" ", 3);
    const name = entry.slice(entry.indexOf("\t") + 1);
    if (status === "H" && oid.length === 40) files.set(name, oid);
    else if (status === "M")
      throw new Error(`Resolve the conflict in ${name} before previewing.`);
    else if (existsSync(join(cwd, name)))
      files.set(name, blob(join(cwd, name)));
    else files.delete(name);
  }
  return new Map([...files].sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)));
}

// Keep Cargo, CMake and their sources at stable paths across checkouts. Only
// the compiler writes here. A running preview uses a finished copy below.
export function mirror(from: string, to: string, files: Map<string, string>) {
  mkdirSync(to, { recursive: true });
  const manifest = join(to, "inputs.json");
  const previous = new Map<string, string>(
    existsSync(manifest) ? JSON.parse(readFileSync(manifest, "utf8")) : [],
  );
  for (const name of previous.keys()) {
    if (!files.has(name) && resolve(to, name).startsWith(resolve(to) + sep))
      rmSync(join(to, name), { force: true });
  }
  // Record every possible copy before writing so an interrupted build is recoverable.
  writeFileSync(
    manifest,
    JSON.stringify([...files.keys()].map((name) => [name, null])),
  );
  for (const [name, hash] of files) {
    const target = join(to, name);
    if (
      existsSync(target) &&
      (previous.get(name) === hash || blob(target) === hash)
    )
      continue;
    mkdirSync(dirname(target), { recursive: true });
    copyFileSync(join(from, name), target);
    if (blob(target) !== hash)
      throw new Error(`${name} changed during preparation. Try again.`);
    // On Windows copyFile preserves the original timestamp, possibly older than the last build.
    const now = new Date();
    utimesSync(target, now, now);
  }
  writeFileSync(manifest, JSON.stringify([...files]));
}
