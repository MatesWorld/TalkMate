import { networkInterfaces } from "node:os";
import {
  branchName,
  cacheRoot,
  digest,
  id,
  run,
} from "../../scripts/dev/shared";
import { signingConfig, planBuild } from "./dev-build";
import { ownsMetro, switchScreens } from "./dev";

export function liveLaunchCommand(
  destination: string,
  bundle: string,
  address: string,
) {
  return [
    "xcrun",
    "devicectl",
    "device",
    "process",
    "launch",
    "--device",
    destination,
    "--terminate-existing",
    bundle,
    // Xcode 27 otherwise parses -RCT_jsLocation as a devicectl option.
    "--",
    "-RCT_jsLocation",
    address,
  ];
}

export function wifiHost(interfaces = networkInterfaces()) {
  for (const [name, addresses] of Object.entries(interfaces)) {
    if (!/^en\d+$/.test(name)) continue;
    const host = addresses?.find(
      (a) =>
        a.family === "IPv4" &&
        !a.internal &&
        /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(a.address),
    );
    if (host) return host.address;
  }
  throw new Error(
    "Connect the Mac and device to the same trusted Wi-Fi, or use the standalone install.",
  );
}

if (import.meta.main) {
  const [destination, option, ...extra] = process.argv.slice(2);
  if (
    process.platform !== "darwin" ||
    !destination ||
    extra.length ||
    (option !== undefined && option !== "--live")
  )
    throw new Error(
      "Run ios/Scripts/install-on-iphone.sh [--live] on the Mac.",
    );
  const live = option === "--live";
  const host = live ? wifiHost() : null;
  const { key, bundle, withApp } = planBuild({
    destination,
    config: signingConfig(),
    live,
  });
  if (live)
    console.log(
      "Sharing development screens on the local network. Use only on trusted Wi-Fi.",
    );
  await switchScreens(
    cacheRoot(),
    `device-${digest(destination)}`,
    id,
    live ? "lan" : "standalone",
    async (previous, port, fresh) => {
      const install = () =>
        withApp((app) =>
          run([
            "xcrun",
            "devicectl",
            "device",
            "install",
            "app",
            "--device",
            destination,
            app,
          ]),
        );
      const label = branchName();
      if (!host) {
        await install();
        console.log(
          `Open TalkMate Dev to test ${label}. No development server is needed.`,
        );
        return { key };
      }
      if (!port || !(await ownsMetro(port)))
        throw new Error("This worktree's screen server is unavailable.");
      const launch = () =>
        run(liveLaunchCommand(destination, bundle, `${host}:${port}`));
      if (previous?.key === key) {
        if (!fresh && previous.checkout === id && previous.port === port) {
          console.log(`TalkMate Dev is already showing ${label}.`);
          return { key };
        }
        // A different worktree with the same native code only needs a new URL.
        try {
          await launch();
        } catch {
          // The user might have removed the test app since the last install.
          await install();
          await launch();
        }
      } else {
        await install();
        await launch();
      }
      console.log(
        `TalkMate Dev · ${label}. Press Ctrl+C to end the Wi-Fi preview.`,
      );
      return { key };
    },
  );
}
