import {
  copyFileSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  statSync,
  utimesSync,
} from "node:fs";
import { dirname, join } from "node:path";
import {
  cacheRoot,
  digest,
  exclusive,
  git,
  mirror,
  root,
  run,
  sources,
  tryLock,
} from "./shared";

const windows = process.platform === "win32";
const mac = process.platform === "darwin";
export const executable = windows ? "talkmate.exe" : "talkmate";

// src-tauri/build.rs also consumes the tray translations and the bundled licences.
const inputs = [
  "src-tauri",
  "core",
  ".cargo",
  "src/i18n/locales",
  "src/assets/fonts",
  "ios/Resources/Notices/Hex-LICENSE.txt",
  "LICENSE",
];

async function nativeFiles() {
  const server = join(root, "server");
  const pin = git(root, "rev-parse", ":server");
  if (
    !existsSync(join(server, "Cargo.toml")) ||
    git(server, "rev-parse", "HEAD") !== pin
  ) {
    if (
      existsSync(join(server, ".git")) &&
      git(server, "status", "--porcelain")
    )
      throw new Error(
        "ServeMate has local edits and the wrong revision. Save them before updating the submodule.",
      );
    await run(["git", "submodule", "update", "--init", "--", "server"]);
  }
  const files = sources(root, inputs);
  for (const [name, hash] of sources(server, ["."]))
    files.set("server/" + name, hash);
  return files;
}

async function compile(builder: string) {
  const src = join(builder, "src-tauri");
  const env = {
    ...process.env,
    TAURI_CONFIG: JSON.stringify({
      identifier: "com.talkmate.dev",
      productName: "TalkMate Dev",
      bundle: { icon: ["icons/dev.ico", "icons/dev.icns"] },
    }),
    CARGO_BUILD_JOBS: process.env.CARGO_BUILD_JOBS ?? "4",
    CMAKE_BUILD_PARALLEL_LEVEL: process.env.CMAKE_BUILD_PARALLEL_LEVEL ?? "4",
    CARGO_PROFILE_DEV_DEBUG: "line-tables-only",
    CARGO_TARGET_DIR: join(src, "target"),
    CARGO_BUILD_BUILD_DIR: join(src, "target"),
  };
  if (windows) {
    await run(
      [
        "powershell.exe",
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        join(root, "scripts", "tauri-windows.ps1"),
        "dev-native",
        builder,
      ],
      root,
      env,
    );
    const drive = readFileSync(join(builder, "drive"), "utf8");
    return join(src, "target", "native-" + drive, "debug");
  }
  const cargo = ["cargo", "build", "--locked", "--bin", "talkmate"];
  await run(
    mac ? [join(root, "scripts", "mac-check.sh"), ...cargo] : cargo,
    src,
    env,
  );
  return join(src, "target", "debug");
}

function stage(builder: string, output: string, dest: string) {
  const native = join(builder, "src-tauri");
  // Tauri recognises a development resources directory on macOS and Linux
  // by the target/debug layout AND the adjacent .cargo-lock file.
  copyFileSync(join(output, ".cargo-lock"), join(dest, ".cargo-lock"));
  for (const file of [
    executable,
    windows ? "talkmate-server.exe" : "talkmate-server",
  ])
    copyFileSync(join(output, file), join(dest, file));
  for (const file of readdirSync(output).filter((f) => f.endsWith(".metallib")))
    copyFileSync(join(output, file), join(dest, file));
  for (const name of ["resources", "licences"])
    cpSync(join(output, name), join(dest, name), { recursive: true });
  const libraries = join(
    native,
    windows ? "runtime-libs" : mac ? "macos-libs" : "linux-libs",
  );
  for (const file of readdirSync(libraries))
    copyFileSync(join(libraries, file), join(dest, file));
}

// Two checkouts can be running the same binary. Only evict an older build
// when no launcher has a read lock on it.
export function trimBuilds(apps: string) {
  const builds = readdirSync(apps, { withFileTypes: true })
    .filter((entry) => entry.isDirectory() && /^[0-9a-f]{64}$/.test(entry.name))
    .map((entry) => join(apps, entry.name))
    .sort((a, b) => statSync(b).mtimeMs - statSync(a).mtimeMs);
  for (const dir of builds.slice(3)) {
    const release = tryLock(dir + ".sqlite");
    if (!release) continue;
    try {
      rmSync(dir, { recursive: true, force: true });
    } catch (error) {
      console.warn("Could not retire an old development build.", error);
    } finally {
      release();
    }
  }
}

export async function nativeBuild() {
  const files = await nativeFiles();
  const compiler = Bun.spawnSync(["rustc", "-vV"]);
  if (!compiler.success)
    throw new Error("Install stable Rust to build TalkMate Dev.");
  const key = digest(
    JSON.stringify([
      compiler.stdout.toString(),
      process.platform,
      process.arch,
      process.env.RUSTFLAGS,
      process.env.CMAKE_ARGS,
      process.env.TRANSCRIBE_CMAKE_ARGS,
      process.env.TRANSCRIBE_DIR,
      process.env.VULKAN_SDK,
      digest(readFileSync(join(root, "scripts", "dev", "shared.ts"))),
      digest(
        readFileSync(
          join(root, "scripts", windows ? "tauri-windows.ps1" : "mac-check.sh"),
        ),
      ),
      digest(readFileSync(import.meta.path)),
      ...files,
    ]),
  );
  const cache = cacheRoot();
  const base = join(cache, "apps", key);
  const dist = join(base, "target", "debug");
  function cached() {
    const release = tryLock(base + ".sqlite", true);
    if (!release) return;
    if (!existsSync(join(dist, executable))) {
      release();
      return;
    }
    const now = new Date();
    utimesSync(base, now, now);
    return { dir: dist, release };
  }
  const hit = cached();
  if (hit) return hit;
  return exclusive(join(cache, "native.sqlite"), async () => {
    const ready = cached();
    if (ready) return ready;
    console.log("Building TalkMate Dev…");
    const builder = join(cache, "build");
    mirror(root, builder, files);
    const output = await compile(builder);
    mkdirSync(dirname(dist), { recursive: true });
    const temporary = mkdtempSync(join(dirname(dist), "stage-"));
    try {
      stage(builder, output, temporary);
      renameSync(temporary, dist);
    } finally {
      rmSync(temporary, { recursive: true, force: true });
    }
    const result = cached();
    if (!result) throw new Error("The new TalkMate build is unavailable.");
    trimBuilds(dirname(base));
    return result;
  });
}

if (import.meta.main) {
  const build = await nativeBuild();
  console.log(build.dir);
  build.release();
}
