import { execFileSync } from "node:child_process";
import { readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { root, run } from "../../scripts/dev/shared";
import { identity, planBuild, signingConfig, validate } from "./dev-build";

function readPlist(file: string, key: string) {
  return execFileSync(
    "/usr/libexec/PlistBuddy",
    ["-c", "Print :" + key, file],
    {
      encoding: "utf8",
    },
  ).trim();
}

function devices(product: string, team: string): string[] {
  const profile = execFileSync("/usr/bin/security", [
    "cms",
    "-D",
    "-i",
    join(product, "embedded.mobileprovision"),
  ]);
  const field = (name: string) =>
    JSON.parse(
      execFileSync(
        "/usr/bin/plutil",
        ["-extract", name, "json", "-o", "-", "-"],
        { input: profile, encoding: "utf8" },
      ),
    );
  if (!field("TeamIdentifier").includes(team))
    throw new Error("The test build was signed by a different Apple team.");
  return field("ProvisionedDevices");
}

export async function exportDev(dir: string) {
  const config = signingConfig();
  const expected = identity(config);
  const { archive, withApp } = planBuild({
    config,
    destination: null,
    live: false,
  });
  const options = join(dir, "ExportOptions.plist");
  const out = join(dir, "Export");
  writeFileSync(
    options,
    `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>method</key><string>release-testing</string>
  <key>destination</key><string>export</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>${expected.team}</string>
  <key>thinning</key><string>&lt;none&gt;</string>
</dict></plist>`,
  );
  // Re-export even a cached archive so newly registered devices can be included.
  await withApp(() =>
    run([
      join(root, "scripts/mac-check.sh"),
      "xcodebuild",
      "-exportArchive",
      "-archivePath",
      archive!,
      "-exportOptionsPlist",
      options,
      "-exportPath",
      out,
      "-allowProvisioningUpdates",
    ]),
  );

  const packages = readdirSync(out).filter((file) => file.endsWith(".ipa"));
  if (packages.length !== 1)
    throw new Error("Expected one universal iOS package.");
  const ipa = join(out, packages[0]);
  // Export signs the app again. Check the actual download before sharing it.
  await run(["/usr/bin/ditto", "-x", "-k", ipa, dir]);
  const app = join(dir, "Payload/TalkMate.app");
  const keyboard = join(app, "PlugIns/TalkMateKeyboard.appex");
  validate(app, expected);
  const build = readPlist(join(app, "Info.plist"), "CFBundleVersion");
  if (
    !/^\d+$/.test(build) ||
    readPlist(join(keyboard, "Info.plist"), "CFBundleVersion") !== build
  )
    throw new Error("The app and keyboard need matching build numbers.");
  const allowed = new Set(devices(keyboard, expected.team!));
  const count = devices(app, expected.team!).filter((id) =>
    allowed.has(id),
  ).length;
  if (!count)
    throw new Error(
      "Register a device for both TalkMate Dev and its keyboard in Xcode.",
    );
  console.log(
    `Verified TalkMate Dev and its keyboard for ${count} registered device(s).`,
  );
  return { ipa, bundle: expected.bundle, build };
}
