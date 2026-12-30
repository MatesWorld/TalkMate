import { execFileSync } from "node:child_process";
import {
  existsSync,
  readFileSync,
  renameSync,
  writeFileSync,
  watch,
} from "node:fs";
import { createServer } from "node:net";
import { basename, join } from "node:path";
import {
  branchName,
  cacheRoot,
  id,
  root,
  run,
  exclusive,
} from "../../scripts/dev/shared";
import { planBuild } from "./dev-build";

const screens = join(root, "ios/AppScreens");
const command = (exe: string, ...args: string[]) =>
  execFileSync(exe, args, { encoding: "utf8" }).trim();
const sim = (...args: string[]) => command("xcrun", "simctl", ...args);

async function freePort() {
  const socket = createServer();
  return new Promise<number>((resolve, reject) => {
    socket.on("error", reject).listen(0, "127.0.0.1", () => {
      const address = socket.address();
      if (address && typeof address !== "string")
        socket.close(() => resolve(address.port));
      else reject(new Error("Could not select a local port for Metro."));
    });
  });
}

export async function ownsMetro(port: number, project = screens) {
  const status = await fetch(`http://127.0.0.1:${port}/status`, {
    signal: AbortSignal.timeout(1500),
  }).catch(() => null);
  return (
    status?.headers.get("X-React-Native-Project-Root") === encodeURI(project) &&
    (await status.text().catch(() => "")) === "packager-status:running"
  );
}

export async function startMetro(access: "localhost" | "lan" = "localhost") {
  await run(["bun", "install", "--frozen-lockfile"], screens);
  const port = await freePort();
  const env: NodeJS.ProcessEnv = {
    ...process.env,
    EXPO_NO_TELEMETRY: "1",
    EXPO_OFFLINE: "1",
  };
  // CI disables Fast Refresh. Don't inherit it from an agent's shell.
  delete env.CI;
  const metro = Bun.spawn(
    [
      "node",
      "node_modules/expo/bin/cli",
      "start",
      access === "localhost" ? "--localhost" : "--lan",
      "--port",
      String(port),
    ],
    {
      cwd: screens,
      env,
      stdin: "ignore",
      stdout: "inherit",
      stderr: "inherit",
    },
  );
  const stop = () => metro.kill();
  process.on("SIGINT", stop);
  process.on("SIGTERM", stop);
  process.on("exit", stop);
  const deadline = Date.now() + 120000;
  while (!(await ownsMetro(port))) {
    if (metro.exitCode !== null || Date.now() > deadline) {
      stop();
      throw new Error("The screen server could not start in this checkout.");
    }
    await Bun.sleep(200);
  }
  return { port, metro };
}

type Simulator = {
  name: string;
  udid: string;
  state: string;
  isAvailable: boolean;
};
function simulator(ipad: boolean) {
  const list = sim("list", "-j");
  const sdk = command(
    "xcrun",
    "--sdk",
    "iphonesimulator",
    "--show-sdk-version",
  );
  const [runtime, phone, pad] = execFileSync(
    "node",
    [join(root, "ios/Scripts/pick-simulator.mjs"), sdk],
    { input: list, encoding: "utf8" },
  ).split(" ");
  const name = `TalkMate Dev · ${ipad ? "iPad" : "iPhone"} (${basename(cacheRoot()).slice(0, 8)})`;
  const devices: Simulator[] = JSON.parse(list).devices[runtime] ?? [];
  const existing = devices.find((d) => d.name === name && d.isAvailable);
  return {
    existing,
    boot() {
      const udid =
        existing?.udid ?? sim("create", name, ipad ? pad : phone, runtime);
      if (existing?.state !== "Booted") sim("bootstatus", udid, "-b");
      return udid;
    },
  };
}

type Preview = { checkout: string; key: string; port?: number; udid?: string };
type Screens = {
  port: number;
  metro: Pick<ReturnType<typeof Bun.spawn>, "kill" | "exited">;
};

// One destination per simulator family and one per connected device. A
// simulator server can serve both families in the same worktree. Retire
// it only after the last client has successfully switched to a new source.
export async function switchScreens(
  cache: string,
  target: "iphone" | "ipad" | `device-${string}`,
  checkout: string,
  access: "localhost" | "lan" | "standalone",
  show: (
    previous: Preview | undefined,
    port: number | undefined,
    fresh: boolean,
  ) => Promise<{ key: string; udid?: string }>,
  start: (mode: "localhost" | "lan") => Promise<Screens> = startMetro,
  matches: (port: number) => Promise<boolean> = ownsMetro,
) {
  const physical = target.startsWith("device-");
  const group = physical ? [target] : ["iphone", "ipad"];
  const dir = join(cache, "screens");
  const file = (device: string) => join(dir, device + ".json");
  const read = (device: string): Preview | undefined =>
    existsSync(file(device))
      ? JSON.parse(readFileSync(file(device), "utf8"))
      : undefined;

  const owner = await exclusive(
    join(dir, (physical ? target : "simulators") + ".sqlite"),
    async () => {
      const previous = read(target);
      let server: Screens | undefined;
      let port: number | undefined;
      if (access !== "standalone") {
        for (const device of group) {
          const saved = read(device);
          if (
            saved?.checkout === checkout &&
            saved.port &&
            (await matches(saved.port))
          ) {
            port = saved.port;
            break;
          }
        }
        if (!port) {
          server = await start(access);
          port = server.port;
        }
      }
      try {
        const result = await show(previous, port, !!server);
        const next = file(target) + ".next";
        writeFileSync(next, JSON.stringify({ ...result, checkout, port }));
        renameSync(next, file(target));
        return server;
      } catch (error) {
        server?.metro.kill();
        throw error;
      }
    },
  );
  if (!owner) return;
  const retire = () => {
    if (
      !group.some((device) => {
        const current = read(device);
        return current?.checkout === checkout && current.port === owner.port;
      })
    )
      owner.metro.kill();
  };
  const watcher = watch(dir, (_, name) => {
    if (!name || name.endsWith(".json")) retire();
  });
  try {
    retire();
    await owner.metro.exited;
  } finally {
    watcher.close();
  }
}

async function preview(ipad: boolean) {
  const { bundle, key, withApp } = planBuild();
  await switchScreens(
    cacheRoot(),
    ipad ? "ipad" : "iphone",
    id,
    "localhost",
    async (old, port, fresh) => {
      const device = simulator(ipad);
      let udid = device.existing?.udid;
      let installed = false;
      if (udid && old?.udid === udid && old.key === key) {
        device.boot();
        try {
          installed = !!sim("get_app_container", udid, bundle, "app");
        } catch {
          /* Simulator was erased. */
        }
      }
      if (!installed)
        await withApp(async (app) => {
          udid = device.boot();
          sim("install", udid, app);
        });
      if (!udid || !port || !(await ownsMetro(port)))
        throw new Error("Restart the preview to reconnect to this worktree.");
      command("open", "-a", "Simulator", "--args", "-CurrentDeviceUDID", udid);
      const restart =
        !installed || fresh || old?.port !== port || old.checkout !== id;
      sim(
        "launch",
        ...(restart ? ["--terminate-running-process"] : []),
        udid,
        bundle,
        "-RCT_jsLocation",
        `127.0.0.1:${port}`,
        "-onboardingComplete",
        "YES",
      );
      console.log(
        `TalkMate Dev · ${branchName()} is ready. Rerun after native edits.`,
      );
      return { key, udid };
    },
  );
}

if (import.meta.main) {
  if (process.platform !== "darwin")
    throw new Error("Run the iOS preview on the Mac with Xcode.");
  if (process.argv.includes("--build-only"))
    await planBuild().withApp(async (app) => console.log(app));
  else await preview(process.argv.includes("--ipad"));
}
