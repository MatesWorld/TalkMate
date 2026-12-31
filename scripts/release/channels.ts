// What each update channel offers. The website reads two manifests from the
// private bucket: releases/preview.json for testers' apps, and
// releases/latest.json for downloads and every other app. Writing one is what
// makes a version live there.
import { parseChecksums, sha256 } from "./handoff";
import type { Listed, Storage, Stored } from "./storage";
import { verifyUpdate } from "./updater";

const PREVIEW = "releases/preview.json";
const LATEST = "releases/latest.json";
/** Private rollback targets. The website serves nothing outside releases/. */
const PREVIOUS = "manifests/previous.json";
const JSON_TYPE = "application/json";
const RECENT_DAYS = 3;
const KEPT_STABLE = 3;

export interface Manifest {
  version: string;
  pub_date: string;
  notes: string;
  /** Absent before releases moved to GitHub's machines. */
  commit?: string;
  run?: string;
  platforms: Record<
    string,
    { signature: string; key: string; sha256?: string }
  >;
  downloads: Record<
    string,
    { key: string; filename: string; contentType: string; sha256?: string }
  >;
}

export interface ReleaseFile {
  name: string;
  data: Uint8Array;
  sha256: string;
}

const parse = ({ data }: Pick<Stored, "data">) =>
  JSON.parse(new TextDecoder().decode(data)) as Manifest;

export function compareVersions(left: string, right: string) {
  const [a, b] = [left, right].map((version) => {
    if (!/^\d+\.\d+\.\d+$/.test(version))
      throw new Error(`"${version}" is not a plain version.`);
    return version.split(".").map(Number);
  });
  return a[0] - b[0] || a[1] - b[1] || a[2] - b[2];
}

export const fileNames = (version: string) => ({
  dmg: `TalkMate_${version}_aarch64.dmg`,
  bundle: "TalkMate.app.tar.gz",
  setup: `TalkMate_${version}_x64-setup.exe`,
});

async function readChannel(storage: Storage, key: string) {
  const stored = await storage.get(key);
  if (!stored) throw new Error(`${key} is missing.`);
  return { ...stored, manifest: parse(stored) };
}

/** Uploads the signed files and offers them to testers. */
export async function publishPreview(
  storage: Storage,
  release: {
    version: string;
    notes: string;
    commit: string;
    run: string;
    checksums: string;
    files: Map<string, Uint8Array>;
    pubkey?: string;
  },
) {
  const { version, commit, run, files } = release;
  const names = fileNames(version);
  const sums = parseChecksums(release.checksums);
  const file = (name: string) => {
    const data = files.get(name);
    if (!data || sha256(data) !== sums.get(name))
      throw new Error(`${name} is missing or not the file that was signed.`);
    return data;
  };
  const signature = (name: string) => {
    const text = new TextDecoder().decode(file(`${name}.sig`)).trim();
    verifyUpdate(file(name), text, version, release.pubkey);
    return text;
  };

  const [latest, preview] = await Promise.all([
    readChannel(storage, LATEST),
    readChannel(storage, PREVIEW),
  ]);
  // A repeated job finds its own work done.
  if (preview.manifest.version === version && preview.manifest.run === run)
    return;
  for (const { manifest } of [latest, preview])
    if (compareVersions(version, manifest.version) <= 0)
      throw new Error(`Choose a version newer than ${manifest.version}.`);

  // The website serves an update's file only while a channel the app may
  // follow lists its key.
  const folder = `releases/${version}`;
  const entry = (name: string) => ({
    key: `${folder}/${name}`,
    sha256: sums.get(name),
  });
  const mac = "application/x-apple-diskimage";
  const windows = "application/x-msdownload";
  const manifest: Manifest = {
    version,
    pub_date: new Date().toISOString().replace(/\.\d+Z$/, "Z"),
    notes: release.notes.trim() || `TalkMate ${version}.`,
    commit,
    run,
    platforms: {
      "darwin-aarch64": {
        signature: signature(names.bundle),
        ...entry(names.bundle),
      },
      // The installer doubles as the updater bundle on Windows.
      "windows-x86_64": {
        signature: signature(names.setup),
        ...entry(names.setup),
      },
    },
    downloads: {
      mac: { ...entry(names.dmg), filename: names.dmg, contentType: mac },
      windows: {
        ...entry(names.setup),
        filename: names.setup,
        contentType: windows,
      },
    },
  };
  // Validate all three files before starting any transfer. Wait for every
  // upload to finish, including on failure, before a retry can replace them.
  const uploads = [
    [names.dmg, mac],
    [names.bundle, "application/gzip"],
    [names.setup, windows],
  ].map(([name, type]) => ({ name, type, data: file(name) }));
  const results = await Promise.allSettled(
    uploads.map(({ name, type, data }) =>
      storage.put(`${folder}/${name}`, data, type, "anything"),
    ),
  );
  for (const result of results)
    if (result.status === "rejected") throw result.reason;
  await storage.put(
    PREVIEW,
    Buffer.from(JSON.stringify(manifest, null, 2)),
    JSON_TYPE,
    preview,
  );
}

/** Downloads everything a manifest offers and checks it against its record. */
async function fetchFiles(
  storage: Storage,
  manifest: Manifest,
  pubkey?: string,
): Promise<ReleaseFile[]> {
  const offered = [
    ...Object.values(manifest.platforms),
    ...Object.values(manifest.downloads),
  ];
  if (offered.length === 0) throw new Error("The manifest offers no files.");
  // The Windows installer also serves as the updater. Download it once,
  // then check both records even if the two checksums disagree.
  const keys = new Set(offered.map(({ key }) => key));
  const files = new Map(
    await Promise.all(
      [...keys].map(async (key) => {
        const stored = await storage.get(key);
        const name = key.split("/").at(-1)!;
        if (!stored) throw new Error(`${name} is missing from storage.`);
        return [
          key,
          { name, data: stored.data, sha256: sha256(stored.data) },
        ] as const;
      }),
    ),
  );
  for (const { key, sha256: expected } of offered) {
    const file = files.get(key)!;
    if (manifest.commit ? file.sha256 !== expected : expected !== undefined)
      throw new Error(`${file.name} changed after it was tested.`);
  }
  for (const { key, signature } of Object.values(manifest.platforms))
    verifyUpdate(files.get(key)!.data, signature, manifest.version, pubkey);
  return [...files.values()];
}

// Keep the rollback for both sides of a promotion. The conditional write of
// latest.json alone selects which one is active, even if the job stops there.
function rollbackTarget(latest: Stored, previous: Stored | null) {
  if (!previous) return null;
  const record = JSON.parse(new TextDecoder().decode(previous.data));
  if (record.version) return previous.data; // Original single-manifest format.
  const target = record[sha256(latest.data)];
  return target ? Buffer.from(target, "base64") : null;
}

/** Offers the tested preview to everyone, and returns it with its files. */
export async function promote(
  storage: Storage,
  version: string,
  verifyBuild: (files: ReleaseFile[], commit: string) => void | Promise<void>,
  pubkey?: string,
) {
  // Read this first so a concurrent promotion also invalidates our write.
  const previous = await storage.get(PREVIOUS);
  const [latest, preview] = await Promise.all([
    readChannel(storage, LATEST),
    readChannel(storage, PREVIEW),
  ]);
  // A repeated run finds the version live, and only returns its files.
  const live = latest.manifest.version === version;
  const source = live ? latest : preview;
  const { manifest } = source;
  if (manifest.version !== version)
    throw new Error(`The preview is ${manifest.version}, not ${version}.`);
  if (!live && compareVersions(version, latest.manifest.version) < 0)
    throw new Error(`${version} is older than ${latest.manifest.version}.`);
  if (!manifest.commit)
    throw new Error(`${version} has no build record. Release a new version.`);

  const files = await fetchFiles(storage, manifest, pubkey);
  await verifyBuild(files, manifest.commit);
  if (!live) {
    const prior = rollbackTarget(latest, previous);
    const targets = {
      [sha256(latest.data)]: prior && Buffer.from(prior).toString("base64"),
      [sha256(source.data)]: Buffer.from(latest.data).toString("base64"),
    };
    await storage.put(
      PREVIOUS,
      Buffer.from(JSON.stringify(targets)),
      JSON_TYPE,
      previous ?? "nothing",
    );
    await storage.put(LATEST, source.data, JSON_TYPE, latest);
  }
  return { manifest, files };
}

/** Undoes the last promotion. Apps that already updated keep the version they
 * have until a newer one ships. */
export async function rollBack(
  storage: Storage,
  version: string,
  pubkey?: string,
) {
  const latest = await readChannel(storage, LATEST);
  if (latest.manifest.version === version) return;
  const targets = await storage.get(PREVIOUS);
  const data = rollbackTarget(latest, targets);
  if (!targets || !data)
    throw new Error("No previous release can be restored.");
  const previous = parse({ data });
  if (previous.version !== version)
    throw new Error(
      `Only ${previous.version} can be restored, not ${version}.`,
    );
  await fetchFiles(storage, previous, pubkey);
  // Retire the older target before restoring its release. Retrying this
  // rollback is safe, but a second rollback cannot go back another version.
  await storage.put(PREVIOUS, data, JSON_TYPE, targets);
  await storage.put(LATEST, data, JSON_TYPE, latest);
}

export interface GitHubRelease {
  id: number;
  tag_name: string;
  draft: boolean;
  prerelease: boolean;
  published_at: string | null;
}

const recent = (date: string, now: Date) =>
  now.getTime() - Date.parse(date) <= RECENT_DAYS * 24 * 60 * 60 * 1000;
const versionOf = (release: GitHubRelease) =>
  release.tag_name.replace(/^v/, "");

function published(releases: GitHubRelease[]) {
  return releases
    .filter((r) => !r.draft && /^\d+\.\d+\.\d+$/.test(versionOf(r)))
    .sort((a, b) => Date.parse(b.published_at!) - Date.parse(a.published_at!));
}

const newestStable = (releases: GitHubRelease[]) =>
  published(releases)
    .filter((r) => !r.prerelease)
    .slice(0, KEPT_STABLE);

/** GitHub releases to delete: all but the newest three and recent ones. */
export function oldReleases(releases: GitHubRelease[], now: Date) {
  const kept = newestStable(releases);
  if (kept.length < KEPT_STABLE) return [];
  return published(releases).filter(
    (r) => !kept.includes(r) && !recent(r.published_at!, now),
  );
}

/** Stored files to delete: those of versions that are neither live, recent
 * nor among the newest three stable ones. */
export function oldFiles(
  releases: GitHubRelease[],
  objects: Listed[],
  live: Manifest[],
  now: Date,
) {
  const stable = newestStable(releases);
  if (stable.length < KEPT_STABLE) return [];
  const keep = new Set(
    [...stable, ...releases.filter((r) => r.draft)].map(versionOf),
  );
  const stored = new Set(objects.map(({ key }) => key));
  for (const manifest of live) {
    keep.add(manifest.version);
    for (const entries of [manifest.platforms, manifest.downloads]) {
      const keys = Object.values(entries).map(({ key }) => key);
      if (keys.length === 0 || keys.some((key) => !stored.has(key)))
        throw new Error(`${manifest.version} is live but files are missing.`);
      for (const key of keys) keep.add(key.split("/")[1]);
    }
  }
  const versionOfKey = (key: string) =>
    key.match(/^releases\/(\d+\.\d+\.\d+)\/./)?.[1];
  for (const { key, modified } of objects) {
    const version = versionOfKey(key);
    if (version && recent(modified, now)) keep.add(version);
  }
  return objects
    .map(({ key }) => key)
    .filter((key) => {
      const version = versionOfKey(key);
      return version !== undefined && !keep.has(version);
    });
}

export async function pruneStorage(
  storage: Storage,
  releases: GitHubRelease[],
  now = new Date(),
) {
  const channels = [LATEST, PREVIEW, PREVIOUS];
  const read = () => Promise.all(channels.map((key) => storage.get(key)));
  const before = await read();
  const [latest, preview, previous] = before;
  if (!latest) throw new Error(`${LATEST} is missing.`);
  const live = [parse(latest)];
  if (preview) live.push(parse(preview));
  const target = rollbackTarget(latest, previous);
  if (target) live.push(parse({ data: target }));
  const old = oldFiles(releases, await storage.list("releases/"), live, now);
  // Stop if a channel moved while the files were being listed.
  const after = await read();
  if (before.some((stored, index) => stored?.etag !== after[index]?.etag))
    throw new Error("The channels changed during cleanup. Run it again.");
  for (const key of old) await storage.delete(key);
  return old.length;
}
