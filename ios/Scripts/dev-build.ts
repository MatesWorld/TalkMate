import { execFileSync } from "node:child_process";
import {
  copyFileSync,
  existsSync,
  readFileSync,
  rmSync,
  statfsSync,
  writeFileSync,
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
} from "../../scripts/dev/shared";

export type Device = { config: string } & (
  | { destination: string; live: boolean }
  | { destination: null; live: false }
);
export function identity(config?: string) {
  const physical = config !== undefined;
  const value = (key: string) =>
    config?.match(
      new RegExp(`^\\s*${key}\\s*=\\s*([A-Za-z0-9.-]+)\\s*(?://.*)?$`, "m"),
    )?.[1];
  const base = value("TALKMATE_BUNDLE_ID");
  const team = value("DEVELOPMENT_TEAM");
  const group = value("TALKMATE_APP_GROUP");
  if (
    physical &&
    (!base || !group?.startsWith("group.") || !team?.match(/^[A-Z0-9]{10}$/))
  )
    throw new Error(
      "Set your Apple team, bundle ID and App Group in ios/Configuration/Local.xcconfig.",
    );
  return {
    bundle: physical ? `${base}.dev` : "local.talkmate.dev.sim",
    group: physical ? `${group}.dev` : "group.local.talkmate.dev.sim",
    scheme: physical ? "talkmate-dev" : "talkmate-dev-sim",
    name: "TalkMate Dev",
    team,
    chatgpt: value("CHATGPT_SIGN_IN") === "NO" ? "NO" : "YES",
  };
}

export function signingConfig() {
  const file = "ios/Configuration/Local.xcconfig";
  const primary = dirname(
    git(root, "rev-parse", "--path-format=absolute", "--git-common-dir"),
  );
  const path = [join(root, file), join(primary, file)].find(existsSync);
  if (!path)
    throw new Error(
      "Set up ios/Configuration/Local.xcconfig in the main checkout first.",
    );
  return readFileSync(path, "utf8");
}

// A debug framework takes its JavaScript and assets from this worktree's Metro.
// Everything else, including the keyboard and Swift bridge, must match exactly.
export function buildInputs(files: Map<string, string>, live: boolean) {
  return [...files].filter(
    ([path]) =>
      !live || !/^ios\/AppScreens\/(src\/|assets\/|index\.js$)/.test(path),
  );
}

// Xcode thins the keyboard's images for the target device. Reusing a signed
// product across devices can leave the old signature on a new asset catalog.
export function previewBuildFolder(destination?: string | null) {
  if (destination === null) return "preview-archive";
  return destination
    ? "preview-device-" + digest(destination).slice(0, 16)
    : "preview-sim";
}

export function validate(app: string, expected: ReturnType<typeof identity>) {
  const check = (folder: string, key: string, value: string) => {
    const actual = execFileSync(
      "/usr/libexec/PlistBuddy",
      ["-c", "Print :" + key, join(folder, "Info.plist")],
      { encoding: "utf8" },
    ).trim();
    if (actual !== value)
      throw new Error(`Unexpected ${key} in ${folder}. Installation stopped.`);
  };
  const keyboard = join(app, "PlugIns/TalkMateKeyboard.appex");
  check(app, "CFBundleIdentifier", expected.bundle);
  check(keyboard, "CFBundleIdentifier", expected.bundle + ".keyboard");
  check(app, "CFBundleURLTypes:0:CFBundleURLSchemes:0", expected.scheme);
  for (const product of [app, keyboard]) {
    check(product, "TalkMateAppGroup", expected.group);
    check(product, "TalkMateURLScheme", expected.scheme);
    check(product, "CFBundleDisplayName", expected.name);
    if (expected.team) {
      execFileSync("/usr/bin/codesign", ["--verify", "--strict", product]);
    }
  }
}

export function planBuild(device?: Device) {
  const cache = cacheRoot();
  const target = identity(device?.config);
  const live = device?.live ?? true;
  const config = live ? "Debug" : "Release";
  const sdk = device ? "iphoneos" : "iphonesimulator";
  const builder = join(cache, "ios-build");
  const ios = join(builder, "ios");
  const derived = join(
    ios,
    ".build-support",
    previewBuildFolder(device?.destination),
  );
  // A link needs a universal archive, independent of any connected device.
  const archive =
    device?.destination === null
      ? join(derived, "TalkMate.xcarchive")
      : undefined;
  const app = archive
    ? join(archive, "Products/Applications/TalkMate.app")
    : join(derived, "Build/Products", config + "-" + sdk, "TalkMate.app");
  const stamp = join(derived, config + "-preview-key");
  const files = sources(root, [
    ".cargo",
    "core",
    "ios",
    "LICENSE",
    "src-tauri/tauri.conf.json",
  ]);
  const tools = [
    execFileSync("xcodebuild", ["-version"], { encoding: "utf8" }),
    execFileSync("rustc", ["-vV"], { encoding: "utf8" }),
  ];
  const key = digest(
    JSON.stringify([
      target,
      tools,
      device?.destination,
      config,
      buildInputs(files, live),
    ]),
  );
  // An already-installed simulator can keep running even while a different
  // worktree is using the shared compiler.
  const withApp = (use: (app: string) => Promise<void>) =>
    exclusive(join(cache, "ios.sqlite"), async () => {
      if (
        !existsSync(app) ||
        !existsSync(stamp) ||
        readFileSync(stamp, "utf8") !== key
      ) {
        // build-screens.sh needs 15 GiB on a clean build. Check that floor
        // before fetching and compiling llama.cpp or the keyboard model.
        const screens = join(
          ios,
          ".build-support",
          live ? "screens-debug" : "screens",
        );
        if (!existsSync(join(screens, "package/Package.swift"))) {
          const { bavail, bsize } = statfsSync(cache);
          if (bavail * bsize < 15 * 1024 ** 3)
            throw new Error(
              "The screens need at least 15 GiB free for a first build. Free space on the Mac and try again.",
            );
        }
        console.log(`Building ${target.name}…`);
        rmSync(stamp, { force: true });
        mirror(root, builder, files);
        // Only the private build copy gets the development icon.
        copyFileSync(
          join(ios, "Scripts/dev-icons/dev.png"),
          join(ios, "Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png"),
        );
        const env = { ...process.env };
        for (const k of Object.keys(env)) {
          if (
            /^(TALKMATE_SCREENS_|EXPO_PUBLIC_|SCREENS_REUSE_NATIVE|XCODE_XCCONFIG_FILE|CARGO_(TARGET_DIR|BUILD_BUILD_DIR))/.test(
              k,
            )
          )
            delete env[k];
        }
        const build = (...args: string[]) =>
          run([join(root, "scripts/mac-check.sh"), ...args], ios, env);
        await build("bash", "Scripts/prepare-llama.sh");
        await build("bash", "Scripts/prepare-lingoboard.sh");
        await build("bash", "Scripts/build-bridge.sh");
        await build(
          "bash",
          "Scripts/build-screens.sh",
          ...(live ? ["--debug"] : []),
        );
        if (archive) rmSync(archive, { recursive: true, force: true });
        await build(
          "xcodebuild",
          ...(archive ? ["archive", "-archivePath", archive] : ["build"]),
          "-quiet",
          "-jobs",
          "4",
          "-project",
          "TalkMate.xcodeproj",
          "-scheme",
          "TalkMate",
          "-configuration",
          config,
          "-destination",
          archive
            ? "generic/platform=iOS"
            : device
              ? `id=${device.destination}`
              : "generic/platform=iOS Simulator",
          "-derivedDataPath",
          derived,
          `TALKMATE_BUNDLE_ID=${target.bundle}`,
          `TALKMATE_APP_GROUP=${target.group}`,
          `TALKMATE_URL_SCHEME=${target.scheme}`,
          `TALKMATE_DISPLAY_NAME=${target.name}`,
          `CHATGPT_SIGN_IN=${target.chatgpt}`,
          "COMPILER_INDEX_STORE_ENABLE=NO",
          ...(device
            ? [
                `DEVELOPMENT_TEAM=${target.team}`,
                "-allowProvisioningUpdates",
                ...(archive ? [] : ["-allowProvisioningDeviceRegistration"]),
              ]
            : [
                "CODE_SIGNING_ALLOWED=NO",
                "ARCHS=arm64",
                "ONLY_ACTIVE_ARCH=YES",
              ]),
        );
        await run(["bash", "Scripts/check-keyboard-clean.sh", app], ios);
        validate(app, target);
        writeFileSync(stamp, key);
      } else {
        validate(app, target);
        console.log(`Reusing ${target.name}.`);
      }
      await use(app);
    });
  return { key, bundle: target.bundle, archive, withApp };
}
