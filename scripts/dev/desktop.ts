import { existsSync, readFileSync, watch } from "node:fs";
import { dirname, join } from "node:path";
import { branchName, cacheRoot, id, root } from "./shared";
import { requestDesktop } from "./switch";
import { executable, nativeBuild } from "./native";
import {
  activateProfile,
  previewEnvironment,
  profilePaths,
  shouldSeedProfile,
} from "./profile";
import { webServer } from "./web";

export async function desktop(compare = false) {
  const cache = cacheRoot();
  const request = await requestDesktop(cache, id, compare);
  if (!request) {
    console.log("Opening the existing TalkMate Dev window…");
    return;
  }
  const { session, activate, release: releaseSession } = request;
  const label = branchName();
  console.log(`TalkMate Dev · ${label}`);
  const { installed, preview } = profilePaths();
  const web = await webServer(label, shouldSeedProfile(installed, preview));
  const env = {
    ...previewEnvironment(preview),
    TALKMATE_DEV_PORT: String(web.port),
    TALKMATE_DEV_ID: id,
    TALKMATE_DEV_LABEL: label,
  };
  const start = (dir: string) =>
    Bun.spawn([join(dir, executable)], {
      cwd: join(root, "src-tauri"),
      stdin: "pipe",
      stdout: "inherit",
      stderr: "inherit",
      env: { ...env, DYLD_LIBRARY_PATH: dir, LD_LIBRARY_PATH: dir },
    });
  let app: ReturnType<typeof start> | undefined;
  let closed = false;
  let building = false;
  let exitCode: number | undefined;
  const stop = async (code: number, replacing = false) => {
    if (closed) return;
    closed = true;
    if (replacing && app) {
      app.stdin.write("replace\n");
      await app.stdin.flush();
    }
    app?.stdin.end();
    await app?.exited;
    await web.close();
    releaseSession();
    // Let an in-flight compiler finish before its shared cache lock drops.
    if (building) exitCode = code;
    else process.exit(code);
  };
  process.on("SIGINT", () => void stop(0));
  process.on("SIGTERM", () => void stop(0));
  watch(session, (_, file) => {
    if (closed) return;
    if (file === "close") void stop(0, true);
    if (file === "focus" && app) {
      app.stdin.write("focus\n");
      void app.stdin.flush();
    }
  });
  let loaded: string | undefined;
  let changed = false;
  let pending = false;
  const selection = join(dirname(cache), "selected");
  const selected = () =>
    !existsSync(selection) ||
    readFileSync(selection, "utf8") === "com.talkmate.dev.w" + id;
  async function refresh() {
    if (closed) return;
    changed = true;
    if (building) return;
    building = true;
    try {
      while (changed && !closed) {
        changed = false;
        const { dir, release } = await nativeBuild();
        // Don't take focus back from a different preview when a slow build finishes.
        pending = !!app && loaded !== dir && !selected();
        if (closed || changed || pending || loaded === dir) {
          release();
          continue;
        }
        if (!loaded) {
          let opening;
          try {
            opening = await activateProfile(
              cache,
              async () => !closed && !changed && (await activate()) && !closed,
            );
          } catch (error) {
            release();
            throw error;
          }
          if (!opening) {
            release();
            if (changed && !closed) continue;
            await stop(0);
            return;
          }
        }
        const previous = app;
        app = undefined;
        previous?.stdin.end();
        await previous?.exited;
        if (closed) {
          release();
          break;
        }
        const current = start(dir);
        app = current;
        loaded = dir;
        console.log(
          `Running ${label} on ${env.TALKMATE_DEV_PORT}. Close the app or press Ctrl+C to stop.`,
        );
        void current.exited.then((code) => {
          release();
          if (app === current) void stop(code);
        });
      }
    } catch (error) {
      if (!app) throw error;
      console.error(error);
      console.error(
        "Build failed. Keeping the previous window open until the next edit.",
      );
    } finally {
      building = false;
      if (exitCode !== undefined) process.exit(exitCode);
    }
  }
  let timer: ReturnType<typeof setTimeout>;
  const schedule = () => {
    clearTimeout(timer);
    timer = setTimeout(() => void refresh(), 400);
  };
  watch(dirname(selection), (_, name) => {
    if (pending && name === "selected" && selected()) schedule();
  });
  for (const folder of [
    "src-tauri/src",
    "src-tauri/vendor",
    "src-tauri/resources",
    "src-tauri/capabilities",
    "src-tauri/permissions",
    "core/src",
    "src/i18n/locales",
    "server/src",
    "server/native",
  ]) {
    if (existsSync(join(root, folder)))
      watch(join(root, folder), { recursive: true }, schedule);
  }
  for (const folder of ["src-tauri", "core", "server", ".cargo"]) {
    if (existsSync(join(root, folder)))
      watch(join(root, folder), (_, file) => {
        if (
          file &&
          /^(Cargo\.(toml|lock)|config.toml|build\.rs|tauri(\.\w+)?\.conf\.json)$/.test(
            file,
          )
        )
          schedule();
      });
  }
  await refresh();
}

if (import.meta.main) await desktop(process.argv.includes("--side-by-side"));
