// The steps of the Release and Promote workflows. Each job passes only the
// secrets its step needs. Outside GitHub Actions nothing here can publish.
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import {
  compareVersions,
  fileNames,
  oldReleases,
  promote,
  pruneStorage,
  publishPreview,
  rollBack,
  type GitHubRelease,
} from "./channels";
import { openFolder, sealFolder } from "./handoff";
import { Storage } from "./storage";
import { INSTALLED_APPS, verifyUpdate } from "./updater";

const SITE = "https://gettalkmate.com";
const root = path.join(import.meta.dir, "../..");

function need(name: string): string {
  const value = process.env[name];
  if (!value) throw new Error(`${name} is not set.`);
  return value;
}

function output(name: string, value: string) {
  fs.appendFileSync(need("GITHUB_OUTPUT"), `${name}<<EOF\n${value}\nEOF\n`);
}

function gh(...args: string[]) {
  const result = spawnSync("gh", args, {
    encoding: "utf8",
    maxBuffer: 64 * 1024 * 1024,
  });
  if (result.status !== 0)
    throw new Error(`gh ${args[0]} ${args[1]} failed: ${result.stderr}`);
  return result.stdout;
}

const repo = () => need("GITHUB_REPOSITORY");
const releases = () =>
  (
    JSON.parse(
      gh(
        "api",
        "--paginate",
        "--slurp",
        `repos/${repo()}/releases?per_page=100`,
      ),
    ) as GitHubRelease[][]
  ).flat();

/** The commit a version's tag names, or null before the version is released. */
function taggedCommit(version: string): string | null {
  const tags = JSON.parse(
    gh("api", `repos/${repo()}/git/matching-refs/tags/v${version}`),
  ) as { ref: string; object: { sha: string } }[];
  return (
    tags.find(({ ref }) => ref === `refs/tags/v${version}`)?.object.sha ?? null
  );
}

/** Only commits on main are released or promoted. */
function requireOnMain(commit: string) {
  const { status } = JSON.parse(
    gh("api", `repos/${repo()}/compare/main...${commit}`),
  ) as { status: string };
  if (status !== "identical" && status !== "behind")
    throw new Error(`${commit} is not on main.`);
}

async function stableVersion(target: string): Promise<string> {
  const response = await fetch(`${SITE}/updates/${target}/0.0.0`);
  if (response.status !== 200)
    throw new Error(`${SITE} answered ${response.status} for ${target}.`);
  return ((await response.json()) as { version: string }).version;
}

const commands: Record<string, (...args: string[]) => void | Promise<void>> = {
  /** Before anything is built: is this commit a release nobody has had? */
  async check() {
    const config = JSON.parse(
      fs.readFileSync(path.join(root, "src-tauri/tauri.conf.json"), "utf8"),
    );
    const { version, plugins } = config;
    const { pubkey, endpoints } = plugins.updater;
    if (
      pubkey !== INSTALLED_APPS.pubkey ||
      !endpoints.includes(INSTALLED_APPS.endpoint)
    )
      throw new Error("Installed apps could not update to this version.");
    requireOnMain(need("GITHUB_SHA"));
    if (taggedCommit(version))
      throw new Error(`${version} was already released. Raise the version.`);
    const stable = await stableVersion("darwin/aarch64");
    if (compareVersions(version, stable) <= 0)
      throw new Error(`Choose a version newer than ${stable}.`);
    output("version", version);
  },

  seal(from, to) {
    const key = need("RELEASE_HANDOFF_PUBLIC_KEY");
    output("checksums", sealFolder(from, to, key));
  },

  open(from, to) {
    const key = need("RELEASE_HANDOFF_PRIVATE_KEY");
    openFolder(from, to, key, need("CHECKSUMS"));
  },

  "verify-update"(file, version) {
    const signature = fs.readFileSync(`${file}.sig`, "utf8").trim();
    verifyUpdate(fs.readFileSync(file), signature, version);
  },

  async publish(folder, version) {
    // Straight from the event: a workflow expression would print the
    // testers' notes in a public log.
    const event = JSON.parse(
      fs.readFileSync(need("GITHUB_EVENT_PATH"), "utf8"),
    ) as { inputs?: { notes?: string } };
    const files = new Map(
      fs
        .readdirSync(folder)
        .map((name) => [name, fs.readFileSync(path.join(folder, name))]),
    );
    await publishPreview(new Storage(process.env), {
      version,
      notes: event.inputs?.notes ?? "",
      commit: need("GITHUB_SHA"),
      run: need("GITHUB_RUN_ID"),
      checksums: need("CHECKSUMS"),
      files,
    });
    console.log(`TalkMate ${version} is out to testers.`);
  },

  async "prune-storage"() {
    const count = await pruneStorage(new Storage(process.env), releases());
    console.log(`Deleted ${count} old files.`);
  },

  /** Marks the released commit, so its version is never used again. */
  tag(version) {
    const commit = need("GITHUB_SHA");
    const existing = taggedCommit(version);
    if (existing === commit) return;
    if (existing) throw new Error(`v${version} names another commit.`);
    gh(
      ...["api", `repos/${repo()}/git/refs`, "-f", `ref=refs/tags/v${version}`],
      ...["-f", `sha=${commit}`],
    );
  },

  async promote(version, folder) {
    const { manifest, files } = await promote(
      new Storage(process.env),
      version,
      (files, commit) => {
        requireOnMain(commit);
        if (taggedCommit(version) !== commit)
          throw new Error(`v${version} does not name the tested commit.`);
        for (const { name, data } of files) {
          const copy = path.join(need("RUNNER_TEMP"), name);
          fs.writeFileSync(copy, data);
          gh(
            ...["attestation", "verify", copy, "--repo", repo()],
            ...["--signer-workflow", `${repo()}/.github/workflows/release.yml`],
            ...["--source-ref", "refs/heads/main", "--source-digest", commit],
            "--deny-self-hosted-runners",
          );
        }
      },
    );
    // From here on the version, its files and its notes are public.
    const names = fileNames(version);
    const assets = files.filter(({ name }) => name !== names.bundle);
    fs.mkdirSync(folder, { recursive: true });
    for (const { name, data } of assets)
      fs.writeFileSync(path.join(folder, name), data);
    fs.writeFileSync(
      path.join(folder, "SHA256SUMS"),
      assets.map(({ name, sha256 }) => `${sha256}  ${name}\n`).join(""),
    );
    const { commit, run } = manifest;
    fs.writeFileSync(
      path.join(folder, "notes.md"),
      `${manifest.notes}\n\nBuilt from ${commit} by ${need("GITHUB_SERVER_URL")}/${repo()}/actions/runs/${run}.\n`,
    );
    console.log(`TalkMate ${version} is out to everyone.`);
  },

  async "roll-back"(version) {
    await rollBack(new Storage(process.env), version);
    console.log(`New downloads and updates get TalkMate ${version} again.`);
  },

  "prune-releases"() {
    for (const { id, tag_name } of oldReleases(releases(), new Date())) {
      gh("api", "--method", "DELETE", `repos/${repo()}/releases/${id}`);
      console.log(`Deleted the ${tag_name} release. Its tag stays.`);
    }
  },

  /** The website offers this version to everyone, on both platforms. */
  async "check-site"(version) {
    for (const target of ["darwin/aarch64", "windows/x86_64"]) {
      const offered = await stableVersion(target);
      if (offered !== version)
        throw new Error(`${SITE} offers ${offered} for ${target}.`);
    }
  },
};

const [name, ...args] = process.argv.slice(2);
const command = Object.hasOwn(commands, name ?? "") ? commands[name] : null;
if (!command || args.length < command.length) {
  console.error(`Usage: cli.ts ${Object.keys(commands).join(" | ")}`);
  process.exit(1);
}
try {
  await command(...args);
} catch (error) {
  console.error(`ERROR: ${error instanceof Error ? error.message : error}`);
  process.exit(1);
}
