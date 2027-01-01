// The release steps against a stand-in bucket and keys made for this test.
import { afterAll, beforeEach, describe, expect, test } from "bun:test";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { YAML } from "bun";
import { checkTests } from "../release/check-tests";
import {
  compareVersions,
  oldFiles,
  oldReleases,
  promote,
  pruneStorage,
  publishPreview,
  rollBack,
  type Manifest,
} from "../release/channels";
import { openFolder, sealFolder, sha256 } from "../release/handoff";
import { Storage } from "../release/storage";
import { INSTALLED_APPS, verifyUpdate } from "../release/updater";

const root = path.join(import.meta.dir, "../..");
const read = (file: string) => fs.readFileSync(path.join(root, file), "utf8");
const bytes = (text: string) => new TextEncoder().encode(text);

// Written by `tauri signer sign --app-version 2.0.0` with a throwaway key.
const PUBKEY =
  "dW50cnVzdGVkIGNvbW1lbnQ6IG1pbmlzaWduIHB1YmxpYyBrZXk6IEQ1QUI5RDY4MTQwQTNGNjUKUldSbFB3b1VhSjJyMWZVYXdWd2xTYkdpSkphYmY1eWNKWGphOWxaZXpLYlF1bFVDc21JZ2luZnkK";
const BUNDLE = bytes("mac update");
const BUNDLE_SIGNATURE =
  "dW50cnVzdGVkIGNvbW1lbnQ6IHNpZ25hdHVyZSBmcm9tIHRhdXJpIHNlY3JldCBrZXkKUlVSbFB3b1VhSjJyMWRTWXdWMmg2aWlpU1VHK3dPd3dwM1hIcG9qenlKMDV1Yk9LaHlQYnRHdDBFMFdLbzk1em44VVVRQURFVWREZC9oUHE5MHp6K3RLdkhUVFk3OG1sc0FJPQp0cnVzdGVkIGNvbW1lbnQ6IHRpbWVzdGFtcDoxNzk4MTg4NDkyCWZpbGU6VGFsa01hdGUuYXBwLnRhci5negl2ZXJzaW9uOjIuMC4wCnpDeHBPVWhtUzRRNzhlNStMSHI3bkJzUlIrMFh1MXVNdEMzSDYvU3d5TGEvK20wSUZ2c2EyY2NJb1pGWGQ0a0lHdFNoclk2NGVWVDBNb1Z0QU9YTEJnPT0K";
const SETUP = bytes("windows installer");
const SETUP_SIGNATURE =
  "dW50cnVzdGVkIGNvbW1lbnQ6IHNpZ25hdHVyZSBmcm9tIHRhdXJpIHNlY3JldCBrZXkKUlVSbFB3b1VhSjJyMVdEdy9ScXZkR3ozYlk4UmpxSUJ3ang0emdURTdxZ2gxUlRTbFIvSWNlUUdubkpxdUsvdkQ4YVhRSGFvTHdSbUJCdG14YVliRVRaZW9zSDVUeVFpSHdzPQp0cnVzdGVkIGNvbW1lbnQ6IHRpbWVzdGFtcDoxNzk4MTg4NDkyCWZpbGU6VGFsa01hdGVfMi4wLjBfeDY0LXNldHVwLmV4ZQl2ZXJzaW9uOjIuMC4wClpLVG84aEZUM1BxTFBHcDNsd1R0OGtJaEp0cVlCcHBRYXV5bGpiajFxWnNTVm1GY00wbitwQzJINGl2QjZZWjhvNnNEZEhHSnpMWmovVjQxL055d0NRPT0K";

describe("handoff between jobs", () => {
  const { publicKey, privateKey } = crypto.generateKeyPairSync("rsa", {
    modulusLength: 2048,
    publicKeyEncoding: { type: "spki", format: "pem" },
    privateKeyEncoding: { type: "pkcs8", format: "pem" },
  });
  const work = fs.mkdtempSync(path.join(os.tmpdir(), "talkmate-handoff-"));
  afterAll(() => fs.rmSync(work, { recursive: true, force: true }));
  let count = 0;

  function sealed() {
    const folder = path.join(work, String(count++));
    const from = path.join(folder, "plain");
    fs.mkdirSync(from, { recursive: true });
    fs.writeFileSync(path.join(from, "app.tar"), "the unreleased app");
    fs.writeFileSync(path.join(from, "setup.exe"), "the installer");
    const to = path.join(folder, "sealed");
    const checksums = sealFolder(from, to, publicKey);
    const out = path.join(folder, "opened");
    return { to, out, checksums };
  }

  test("the signing job gets the files, and others cannot read them", () => {
    const { to, out, checksums } = sealed();
    const artifact = fs.readFileSync(path.join(to, "app.tar.sealed"));
    expect(artifact.includes("unreleased")).toBe(false);
    openFolder(to, out, privateKey, checksums);
    expect(fs.readFileSync(path.join(out, "app.tar"), "utf8")).toBe(
      "the unreleased app",
    );
  });

  test("an altered, replaced, missing or extra file stops the release", () => {
    const altered = sealed();
    const file = path.join(altered.to, "app.tar.sealed");
    const data = fs.readFileSync(file);
    data[data.length - 1] ^= 1;
    fs.writeFileSync(file, data);
    expect(() =>
      openFolder(altered.to, altered.out, privateKey, altered.checksums),
    ).toThrow();

    // Anyone can encrypt to the public key, so the checksum must catch this.
    const replaced = sealed();
    const other = path.join(work, "other");
    fs.mkdirSync(other);
    fs.writeFileSync(path.join(other, "app.tar"), "another app");
    sealFolder(other, replaced.to, publicKey);
    expect(() =>
      openFolder(replaced.to, replaced.out, privateKey, replaced.checksums),
    ).toThrow("not the file");

    const missing = sealed();
    fs.rmSync(path.join(missing.to, "setup.exe.sealed"));
    expect(() =>
      openFolder(missing.to, missing.out, privateKey, missing.checksums),
    ).toThrow("Expected");

    const extra = sealed();
    fs.writeFileSync(path.join(extra.to, "more.sealed"), "");
    expect(() =>
      openFolder(extra.to, extra.out, privateKey, extra.checksums),
    ).toThrow("Expected");
  });
});

describe("updater signatures", () => {
  test("accepts what Tauri signed, for its version only", () => {
    verifyUpdate(BUNDLE, BUNDLE_SIGNATURE, "2.0.0", PUBKEY);
    expect(() =>
      verifyUpdate(BUNDLE, BUNDLE_SIGNATURE, "2.0.1", PUBKEY),
    ).toThrow("not for 2.0.1");
  });

  test("refuses another file, another key and an edited comment", () => {
    expect(() =>
      verifyUpdate(SETUP, BUNDLE_SIGNATURE, "2.0.0", PUBKEY),
    ).toThrow("does not match");
    expect(() => verifyUpdate(BUNDLE, BUNDLE_SIGNATURE, "2.0.0")).toThrow(
      "do not trust",
    );
    const edited = Buffer.from(
      Buffer.from(BUNDLE_SIGNATURE, "base64")
        .toString()
        .replace("version:2.0.0", "version:9.0.0"),
    ).toString("base64");
    expect(() => verifyUpdate(BUNDLE, edited, "9.0.0", PUBKEY)).toThrow(
      "altered",
    );
  });
});

/** An S3 endpoint that keeps objects in memory and honours conditions. */
const objects = new Map<string, { data: Uint8Array; modified: string }>();
const writes: string[] = [];
/** Runs before a write, which fails when this returns true. */
let beforeWrite: ((key: string) => boolean | void) | undefined;
const etagOf = (data: Uint8Array) => `"${sha256(data).slice(0, 32)}"`;
const server = Bun.serve({
  port: 0,
  async fetch(request) {
    const url = new URL(request.url);
    expect(
      url.searchParams.has("X-Amz-Signature") ||
        request.headers.has("authorization"),
    ).toBe(true);
    const [, , ...rest] = decodeURIComponent(url.pathname).split("/");
    const key = rest.join("/");
    if (!key) {
      // Two to a page, to exercise paging.
      const after = url.searchParams.get("start-after") ?? "";
      const all = [...objects.keys()]
        .filter((k) => k.startsWith(url.searchParams.get("prefix")!))
        .filter((k) => k > after)
        .sort();
      const contents = all
        .slice(0, 2)
        .map(
          (k) =>
            `<Contents><Key>${k}</Key><LastModified>${objects.get(k)!.modified}</LastModified><Size>1</Size></Contents>`,
        );
      return new Response(
        `<?xml version="1.0" encoding="UTF-8"?><ListBucketResult><Name>test</Name><IsTruncated>${all.length > 2}</IsTruncated>${contents.join("")}</ListBucketResult>`,
      );
    }
    if (request.method === "PUT" && beforeWrite?.(key))
      return new Response(null, { status: 503 });
    const existing = objects.get(key);
    if (request.method === "PUT") {
      const match = request.headers.get("if-match");
      if (match && (!existing || etagOf(existing.data) !== match))
        return new Response(null, { status: 412 });
      if (request.headers.get("if-none-match") === "*" && existing)
        return new Response(null, { status: 412 });
      const data = new Uint8Array(await request.arrayBuffer());
      objects.set(key, { data, modified: new Date().toISOString() });
      writes.push(key);
      return new Response(null, { headers: { etag: etagOf(data) } });
    }
    if (!existing) return new Response(null, { status: 404 });
    if (request.method === "DELETE") {
      objects.delete(key);
      return new Response(null, { status: 204 });
    }
    return new Response(existing.data, {
      headers: { etag: etagOf(existing.data) },
    });
  },
});
afterAll(() => server.stop(true));

const storage = new Storage({
  R2_ACCESS_KEY_ID: "test",
  R2_SECRET_ACCESS_KEY: "test",
  R2_BUCKET: "test",
  R2_ENDPOINT: `http://localhost:${server.port}`,
});

function put(key: string, data: Uint8Array | string, modified?: string) {
  objects.set(key, {
    data: typeof data === "string" ? bytes(data) : data,
    modified: modified ?? new Date().toISOString(),
  });
}
const channel = (name: string) =>
  JSON.parse(
    new TextDecoder().decode(objects.get(`releases/${name}.json`)!.data),
  ) as Manifest;

/** What the old release script left: 1.0.0 live in both channels. */
const OLD: Manifest = {
  version: "1.0.0",
  pub_date: "2026-12-01T00:00:00Z",
  notes: "TalkMate 1.0.0.",
  platforms: {},
  downloads: {
    mac: {
      key: "releases/1.0.0/TalkMate_1.0.0_aarch64.dmg",
      filename: "TalkMate_1.0.0_aarch64.dmg",
      contentType: "application/x-apple-diskimage",
    },
  },
};

const DMG = bytes("signed disk image");
const signedFiles = () =>
  new Map<string, Uint8Array>([
    ["TalkMate_2.0.0_aarch64.dmg", DMG],
    ["TalkMate.app.tar.gz", BUNDLE],
    ["TalkMate.app.tar.gz.sig", bytes(BUNDLE_SIGNATURE)],
    ["TalkMate_2.0.0_x64-setup.exe", SETUP],
    ["TalkMate_2.0.0_x64-setup.exe.sig", bytes(SETUP_SIGNATURE)],
  ]);
const publish = (
  change: {
    version?: string;
    run?: string;
    files?: Map<string, Uint8Array>;
  } = {},
) =>
  publishPreview(storage, {
    version: "2.0.0",
    notes: "For testers",
    commit: "c".repeat(40),
    run: "7",
    checksums: [...signedFiles()]
      .map(([name, data]) => `${sha256(data)}  ${name}`)
      .join("\n"),
    files: signedFiles(),
    pubkey: PUBKEY,
    ...change,
  });
const accept = () => {};

describe("channels", () => {
  beforeEach(() => {
    objects.clear();
    writes.length = 0;
    beforeWrite = undefined;
    put("releases/latest.json", JSON.stringify(OLD));
    put("releases/preview.json", JSON.stringify(OLD));
    put(OLD.downloads.mac.key, "old disk image");
  });

  test("a release reaches testers only, once its files are up", async () => {
    await publish();
    expect(writes.at(-1)).toBe("releases/preview.json");
    expect(channel("latest").version).toBe("1.0.0");
    const { platforms, downloads, ...preview } = channel("preview");
    expect(preview).toMatchObject({
      version: "2.0.0",
      notes: "For testers",
      commit: "c".repeat(40),
      run: "7",
    });
    // The website and installed apps read exactly these names and keys.
    expect(platforms).toEqual({
      "darwin-aarch64": {
        signature: BUNDLE_SIGNATURE,
        key: "releases/2.0.0/TalkMate.app.tar.gz",
        sha256: sha256(BUNDLE),
      },
      "windows-x86_64": {
        signature: SETUP_SIGNATURE,
        key: "releases/2.0.0/TalkMate_2.0.0_x64-setup.exe",
        sha256: sha256(SETUP),
      },
    });
    expect(downloads.mac.key).toBe("releases/2.0.0/TalkMate_2.0.0_aarch64.dmg");
    expect(downloads.windows.key).toBe(platforms["windows-x86_64"].key);
  });

  test("a missing or altered platform publishes nothing", async () => {
    const missing = signedFiles();
    missing.delete("TalkMate_2.0.0_x64-setup.exe");
    await expect(publish({ files: missing })).rejects.toThrow("missing");
    const altered = signedFiles().set("TalkMate.app.tar.gz", bytes("other"));
    await expect(publish({ files: altered })).rejects.toThrow("not the file");
    expect(writes).toEqual([]);
  });

  test("a version is published once, and a repeated job is harmless", async () => {
    await publish();
    writes.length = 0;
    await publish();
    expect(writes).toEqual([]);
    await expect(publish({ run: "8" })).rejects.toThrow("newer than 2.0.0");
  });

  test("a job that failed while uploading can be repeated", async () => {
    beforeWrite = (key) => key.endsWith(".exe");
    await expect(publish()).rejects.toThrow("503");
    expect(channel("preview").version).toBe("1.0.0");
    beforeWrite = undefined;
    await publish();
    expect(channel("preview").version).toBe("2.0.0");
  });

  test("a shared installer must match both the update and download records", async () => {
    await publish();
    const preview = channel("preview");
    preview.downloads.windows.sha256 = sha256(bytes("different installer"));
    put("releases/preview.json", JSON.stringify(preview));
    await expect(promote(storage, "2.0.0", accept, PUBKEY)).rejects.toThrow(
      "changed after it was tested",
    );
    expect(channel("latest").version).toBe("1.0.0");
  });

  test("promoting gives everyone the bytes testers have", async () => {
    await publish();
    writes.length = 0;
    const checked: string[] = [];
    const { files } = await promote(
      storage,
      "2.0.0",
      (found, commit) => {
        expect(channel("latest").version).toBe("1.0.0");
        checked.push(commit, ...found.map(({ name }) => name));
      },
      PUBKEY,
    );
    expect(checked).toEqual([
      "c".repeat(40),
      "TalkMate.app.tar.gz",
      "TalkMate_2.0.0_x64-setup.exe",
      "TalkMate_2.0.0_aarch64.dmg",
    ]);
    expect(files.find(({ name }) => name.endsWith(".dmg"))!.data).toEqual(DMG);
    expect(objects.get("releases/latest.json")!.data).toEqual(
      objects.get("releases/preview.json")!.data,
    );
    expect(writes).toEqual(["manifests/previous.json", "releases/latest.json"]);
    // A repeat, for a failed GitHub step, changes nothing.
    await promote(storage, "2.0.0", accept, PUBKEY);
    expect(writes.length).toBe(2);
  });

  test("an untested version, altered file or unproven build is not promoted", async () => {
    await publish();
    await expect(promote(storage, "2.0.1", accept, PUBKEY)).rejects.toThrow(
      "The preview is 2.0.0",
    );
    await expect(
      promote(
        storage,
        "2.0.0",
        () => {
          throw new Error("no attestation");
        },
        PUBKEY,
      ),
    ).rejects.toThrow("no attestation");
    put("releases/2.0.0/TalkMate_2.0.0_aarch64.dmg", "altered");
    await expect(promote(storage, "2.0.0", accept, PUBKEY)).rejects.toThrow(
      "changed after it was tested",
    );
    expect(channel("latest").version).toBe("1.0.0");
  });

  test("a preview from the old release script has no build record", async () => {
    put("releases/preview.json", JSON.stringify({ ...OLD, version: "1.0.1" }));
    await expect(promote(storage, "1.0.1", accept, PUBKEY)).rejects.toThrow(
      "no build record",
    );
  });

  test("a channel that moved meanwhile is left alone", async () => {
    await publish();
    beforeWrite = (key) => {
      if (key === "releases/latest.json")
        put(key, JSON.stringify({ ...OLD, version: "1.0.5" }));
    };
    await expect(promote(storage, "2.0.0", accept, PUBKEY)).rejects.toThrow(
      "412",
    );
    expect(channel("latest").version).toBe("1.0.5");
  });

  test("failed promotions keep the live version's rollback available", async () => {
    const previous = JSON.stringify({ ...OLD, version: "0.9.0" });
    put("manifests/previous.json", previous);
    await publish();
    beforeWrite = (key) => key === "releases/latest.json";
    for (let attempt = 0; attempt < 2; attempt++) {
      await expect(promote(storage, "2.0.0", accept, PUBKEY)).rejects.toThrow(
        "503",
      );
      expect(channel("latest").version).toBe("1.0.0");
    }
    beforeWrite = undefined;
    await rollBack(storage, "0.9.0", PUBKEY);
    expect(objects.get("releases/latest.json")!.data).toEqual(bytes(previous));
  });

  test("retrying a failed promotion switches the rollback target only on success", async () => {
    put(
      "manifests/previous.json",
      JSON.stringify({ ...OLD, version: "0.9.0" }),
    );
    await publish();
    beforeWrite = (key) => key === "releases/latest.json";
    await expect(promote(storage, "2.0.0", accept, PUBKEY)).rejects.toThrow(
      "503",
    );
    beforeWrite = undefined;
    await promote(storage, "2.0.0", accept, PUBKEY);
    await expect(rollBack(storage, "0.9.0", PUBKEY)).rejects.toThrow(
      "Only 1.0.0",
    );
    await rollBack(storage, "1.0.0", PUBKEY);
    expect(channel("latest")).toEqual(OLD);
    await expect(rollBack(storage, "0.9.0", PUBKEY)).rejects.toThrow(
      "Only 1.0.0",
    );
  });

  test("rolling back restores exactly the version before", async () => {
    const before = objects.get("releases/latest.json")!.data;
    await publish();
    await promote(storage, "2.0.0", accept, PUBKEY);
    await expect(rollBack(storage, "0.9.0", PUBKEY)).rejects.toThrow(
      "Only 1.0.0 can be restored",
    );
    await rollBack(storage, "1.0.0", PUBKEY);
    expect(objects.get("releases/latest.json")!.data).toEqual(before);
    expect(channel("preview").version).toBe("2.0.0");
  });

  test("cleanup reads every page and keeps what channels offer", async () => {
    const long = "2026-01-01T00:00:00Z";
    for (const version of ["0.7.0", "0.8.0", "0.9.0", "0.9.1"])
      put(`releases/${version}/app`, "app", long);
    put("models/catalogue.json", "{}", long);
    const releases = ["0.8.0", "0.9.0", "0.9.1"].map((version, id) => ({
      id,
      tag_name: `v${version}`,
      draft: false,
      prerelease: false,
      published_at: long,
    }));
    const noPlatforms = pruneStorage(storage, releases);
    await expect(noPlatforms).rejects.toThrow("files are missing");
    await publish();
    await promote(storage, "2.0.0", accept, PUBKEY);
    // The old manifest still has no platforms, even when stored as a rollback target.
    await expect(pruneStorage(storage, releases)).rejects.toThrow(
      "files are missing",
    );
    objects.delete("manifests/previous.json");
    expect(await pruneStorage(storage, releases)).toBe(1);
    expect(objects.has("releases/0.7.0/app")).toBe(false);
    expect(objects.has("releases/0.8.0/app")).toBe(true);
    expect(objects.has("models/catalogue.json")).toBe(true);
  });
});

describe("retention", () => {
  const now = new Date("2026-09-20T00:00:00Z");
  const release = (n: number, change = {}) => ({
    id: n,
    tag_name: `v1.0.${n}`,
    draft: false,
    prerelease: false,
    published_at: `2026-09-0${n + 1}T00:00:00Z`,
    ...change,
  });
  const five = [1, 2, 3, 4, 5].map((n) => release(n));
  const file = (n: number, modified = "2026-09-01T00:00:00Z") => ({
    key: `releases/1.0.${n}/app`,
    modified,
  });
  const files = [1, 2, 3, 4, 5].map((n) => file(n));
  const live = (n: number): Manifest => ({
    ...OLD,
    version: `1.0.${n}`,
    platforms: { mac: { signature: "", key: file(n).key } },
    downloads: { mac: { ...OLD.downloads.mac, key: file(n).key } },
  });
  const old = (...n: number[]) => n.map((version) => file(version).key);

  test("keeps the newest three stable versions", () => {
    expect(oldFiles(five, files, [live(5)], now)).toEqual(old(1, 2));
    expect(oldReleases(five, now).map(({ id }) => id)).toEqual([2, 1]);
  });

  test("keeps recent, restored, previewed and drafted versions", () => {
    const recent = [file(1, "2026-09-19T00:00:00Z"), ...files.slice(1)];
    expect(oldFiles(five, recent, [live(5)], now)).toEqual(old(2));
    expect(oldFiles(five, files, [live(1)], now)).toEqual(old(2));
    expect(oldFiles(five, files, [live(5), live(2)], now)).toEqual(old(1));
    const drafted = [release(1, { draft: true }), ...five.slice(1)];
    expect(oldFiles(drafted, files, [live(5)], now)).toEqual(old(2));
    expect(oldReleases(drafted, now).map(({ id }) => id)).toEqual([2]);
  });

  test("deletes nothing with too few releases or a broken channel", () => {
    expect(oldFiles(five.slice(3), files, [live(5)], now)).toEqual([]);
    expect(oldReleases(five.slice(3), now)).toEqual([]);
    expect(() => oldFiles(five, files, [live(6)], now)).toThrow("missing");
  });

  test("compares versions as numbers", () => {
    expect(compareVersions("1.0.10", "1.0.9")).toBeGreaterThan(0);
    expect(() => compareVersions("1.0.0-beta", "1.0.0")).toThrow("plain");
  });
});

describe("tests before a preview", () => {
  const sha = "a".repeat(40);
  const main = {
    id: 42,
    head_sha: sha,
    head_branch: "main",
    head_repository: { full_name: "MatesWorld/TalkMate" },
    event: "push",
    conclusion: "success",
  };
  const api = (runs: unknown[], passed: string[]) => (path: string) =>
    path === "runs/42/jobs"
      ? { jobs: passed.map((name) => ({ name, conclusion: "success" })) }
      : { workflow_runs: runs };

  test("requires both desktop jobs on the selected main commit", () => {
    for (const event of ["push", "workflow_dispatch", "schedule"]) {
      const desktop = api(
        [{ ...main, event }],
        ["rust-tests", "rust-tests-windows"],
      );
      expect(checkTests(sha, desktop)).toEndWith("/runs/42");
    }
    expect(() => checkTests(sha, api([main], ["rust-tests"]))).toThrow(
      "rust-tests-windows",
    );
    expect(() => checkTests(sha, api([main], ["rust-tests-windows"]))).toThrow(
      "rust-tests did not pass",
    );
  });

  test("rejects an unrelated pass or a newer incomplete or failed run", () => {
    for (const other of [
      { event: "pull_request" },
      { head_branch: "feature" },
      { head_sha: "b".repeat(40) },
      { head_repository: { full_name: "fork/TalkMate" } },
    ])
      expect(() =>
        checkTests(
          sha,
          api([{ ...main, ...other }], ["rust-tests", "rust-tests-windows"]),
        ),
      ).toThrow("No tests");
    for (const conclusion of ["failure", "cancelled", null])
      expect(() =>
        checkTests(
          sha,
          api(
            [{ ...main, conclusion }, main],
            ["rust-tests", "rust-tests-windows"],
          ),
        ),
      ).toThrow("Tests");
  });
});

interface Step {
  uses?: string;
  if?: string;
  run?: string;
  env?: Record<string, string>;
  with?: Record<string, unknown>;
}
interface Job {
  needs?: string | string[];
  if?: string;
  uses?: string;
  secrets?: unknown;
  environment?: string;
  permissions?: Record<string, string>;
  "runs-on"?: string;
  strategy?: { matrix: { os: string[] } };
  with?: Record<string, unknown>;
  steps?: Step[];
}
interface Workflow {
  name: string;
  concurrency: { group: string; "cancel-in-progress": boolean };
  on: Record<string, unknown>;
  permissions: Record<string, string>;
  jobs: Record<string, Job>;
}

describe("who can release, and with what", () => {
  const load = (name: string) =>
    YAML.parse(read(`.github/workflows/${name}.yml`)) as Workflow;
  const workflows = {
    release: load("release"),
    promote: load("promote"),
    rollback: load("rollback"),
  };
  const jobs = Object.values(workflows).flatMap(({ jobs }) =>
    Object.entries(jobs),
  );
  const pinned = /^[\w.-]+\/[\w./-]+@[0-9a-f]{40}$/;

  test("GitHub checks screens and TestFlight requires the full local suite before archiving", () => {
    const ios = load("ios");
    expect(ios.on).not.toHaveProperty("push");
    expect(Object.keys(ios.jobs)).toEqual(["screens-code"]);
    expect(ios.jobs["screens-code"]["runs-on"]).toStartWith("ubuntu-");
    const script = read("ios/Scripts/testflight.sh");
    expect(script).not.toContain("check-tests.ts");
    const preflight = script.indexOf(
      'if [ "$check_only" = yes ]; then exit 0; fi',
    );
    const tests = script.indexOf(
      "\n../scripts/mac-check.sh Scripts/check.sh\n",
    );
    const recheck = script.indexOf("\ncheck_source\n", tests);
    expect(preflight).toBeGreaterThan(0);
    expect(tests).toBeGreaterThan(preflight);
    expect(recheck).toBeGreaterThan(tests);
    expect(script.indexOf("\nxcodebuild archive ")).toBeGreaterThan(recheck);
  });

  test("release and rollback are separate actions that cannot run together", () => {
    const { promote, rollback } = workflows;
    expect(promote.name).toBe("Desktop Release");
    expect(rollback.name).toBe("Desktop Rollback");
    expect(rollback.concurrency).toEqual(promote.concurrency);
    expect(promote.concurrency["cancel-in-progress"]).toBe(false);
    for (const workflow of [promote, rollback]) {
      const dispatch = workflow.on.workflow_dispatch as {
        inputs: Record<string, unknown>;
      };
      expect(Object.keys(dispatch.inputs)).toEqual(["version"]);
      expect(dispatch.inputs.version).toMatchObject({ required: true });
      expect(workflow.jobs.approve.environment).toBe("desktop-public-approval");
      expect(workflow.jobs.channel.needs).toBe("approve");
      expect(workflow.jobs.channel.environment).toBe("desktop-publish");
      expect(workflow.jobs["github-release"].needs).toBe("channel");
    }
    expect(JSON.stringify(workflows.release)).not.toContain(
      "desktop-public-approval",
    );
    const steps = (workflow: Workflow) =>
      Object.values(workflow.jobs)
        .flatMap((job) => job.steps?.map((step) => step.run))
        .join("\n");
    expect(steps(promote)).toContain('cli.ts promote "$VERSION"');
    expect(steps(promote)).not.toContain("cli.ts roll-back");
    expect(steps(rollback)).toContain('cli.ts roll-back "$VERSION"');
    expect(steps(rollback)).not.toMatch(/cli\.ts promote|gh release create/);
  });

  test("desktop builds wait for credentials and check packaging on the build Mac", () => {
    const { jobs } = workflows.release;
    expect(workflows.release.name).toBe("Desktop Preview");
    expect(jobs.check.permissions?.actions).toBe("read");
    expect(
      jobs.check.steps?.some((step) =>
        step.run?.includes('check-tests.ts "$GITHUB_SHA"'),
      ),
    ).toBe(true);
    for (const build of [jobs.macos, jobs.windows]) {
      expect(build.needs).toBe("preflight");
      expect(build.with).toMatchObject({ release: true, "no-cache": true });
    }
    const steps = load("build").jobs.build.steps!;
    const tools = steps.findIndex((step) =>
      step.run?.includes("install-dmgbuild.sh"),
    );
    expect(tools).toBeGreaterThanOrEqual(0);
    expect(steps[tools].if).toBe("runner.os == 'macOS' && inputs.release");
    expect(tools).toBeLessThan(
      steps.findIndex((step) => step.run?.includes("tauri build")),
    );
    expect(jobs.sign.needs).toEqual(
      expect.arrayContaining(["macos", "windows"]),
    );
    expect(
      jobs.sign.steps?.some((step) =>
        step.run?.includes("install-dmgbuild.sh"),
      ),
    ).toBe(true);
  });

  test.skipIf(!Bun.which("bash") || !Bun.which("openssl"))(
    "the handoff check accepts a matching pair and diagnoses missing or mismatched keys",
    () => {
      const check = workflows.release.jobs.preflight.steps!.find(
        (step) => step.env?.RELEASE_HANDOFF_PUBLIC_KEY,
      )!.run!;
      const { privateKey, publicKey } = crypto.generateKeyPairSync("rsa", {
        modulusLength: 2048,
        privateKeyEncoding: { type: "pkcs8", format: "pem" },
        publicKeyEncoding: { type: "spki", format: "pem" },
      });
      const run = (key: string, expected: string) =>
        Bun.spawnSync(["bash", "-eo", "pipefail", "-c", check], {
          env: {
            PATH: process.env.PATH,
            SYSTEMROOT: process.env.SYSTEMROOT,
            ENVIRONMENT: "fixture",
            RELEASE_HANDOFF_PRIVATE_KEY: key,
            RELEASE_HANDOFF_PUBLIC_KEY: expected,
          },
        });
      expect(run(privateKey, publicKey).exitCode).toBe(0);
      for (const result of [run("", publicKey), run(privateKey, "wrong")]) {
        expect(result.exitCode).not.toBe(0);
        expect(result.stderr.toString()).toContain("missing or do not match");
        expect(result.stderr.toString()).not.toContain(privateKey);
      }
    },
  );

  test("only the owner, by hand, from main", () => {
    for (const { on, permissions, jobs } of Object.values(workflows)) {
      expect(Object.keys(on)).toEqual(["workflow_dispatch"]);
      expect(permissions).toEqual({});
      expect(Object.values(jobs)[0].if).toBe(
        "github.repository == 'MatesWorld/TalkMate' && github.ref == 'refs/heads/main' && github.actor_id == '309725944' && github.triggering_actor == 'TalkMate-App'",
      );
    }
    // A single job can be run again, so each privileged one checks who asks.
    for (const [name, job] of jobs)
      if (job.environment || job.permissions?.contents === "write")
        expect([name, job.if]).toEqual([
          name,
          expect.stringContaining("github.triggering_actor == 'TalkMate-App'"),
        ]);
  });

  test("secrets reach only jobs in an environment, never the builds", () => {
    for (const [name, job] of jobs) {
      const secrets = JSON.stringify(job).includes("secrets.");
      expect([name, secrets]).toEqual([
        name,
        job.environment !== undefined &&
          job.environment !== "desktop-public-approval",
      ]);
      expect(job.secrets).toBeUndefined();
      // Nothing holds a secret and writes to the repository.
      if (job.environment)
        expect(Object.values(job.permissions ?? {})).not.toContain("write");
    }
    expect(read(".github/workflows/build.yml")).not.toMatch(
      /secrets\.(?!GITHUB_TOKEN)/,
    );
  });

  test("every job uses the approved commit and GitHub's machines", () => {
    for (const [, job] of jobs) {
      const machine = job["runs-on"] ?? job.with?.platform;
      const machines =
        machine === "${{ matrix.os }}" ? job.strategy!.matrix.os : [machine];
      for (const os of machines)
        expect(String(os)).toMatch(/^(ubuntu-24\.04|macos-26|windows-2025)$/);
      if (job.uses) expect(job.with?.ref).toBe("${{ github.sha }}");
      for (const step of job.steps ?? []) {
        if (step.uses) expect(step.uses).toMatch(pinned);
        if (!step.uses?.startsWith("actions/checkout@")) continue;
        expect(step.with).toMatchObject({
          ref: "${{ github.sha }}",
          "persist-credentials": false,
        });
      }
    }
  });

  test("both finished installers must start before testers get the preview", () => {
    const { jobs } = workflows.release;
    expect(jobs.publish.needs).toContain("try");
    expect(jobs.try.needs).toContain("sign");
    expect(jobs.try["runs-on"]).toBe("${{ matrix.os }}");
    expect(jobs.try.strategy!.matrix.os).toEqual(["macos-26", "windows-2025"]);
    for (const os of ["macOS", "Windows"]) {
      const launch = jobs.try.steps!.find(
        (step) => step.if === `runner.os == '${os}'`,
      );
      expect(launch?.run).toContain(
        `scripts/release/check-${os.toLowerCase()}`,
      );
      expect(launch?.env).toEqual({
        VERSION: "${{ needs.check.outputs.version }}",
      });
    }
  });

  test("a release build runs only pinned actions", () => {
    const skipped = /ubuntu|no-cache|inputs\.upload-artifacts/;
    for (const step of load("build").jobs.build.steps ?? [])
      if (step.uses && !skipped.test(step.if ?? ""))
        expect(step.uses).toMatch(pinned);
  });

  test("inputs never enter a script or a public log as testers' notes", () => {
    for (const [, job] of jobs)
      for (const step of job.steps ?? [])
        expect(step.run ?? "").not.toMatch(/\$\{\{/);
    expect(JSON.stringify(workflows)).not.toContain("inputs.notes");
  });

  test("installed apps can still update, and source builds need no keys", () => {
    const { bundle, plugins } = JSON.parse(read("src-tauri/tauri.conf.json"));
    expect(plugins.updater.pubkey).toBe(INSTALLED_APPS.pubkey);
    expect(plugins.updater.endpoints).toEqual([INSTALLED_APPS.endpoint]);
    expect(bundle.createUpdaterArtifacts).toBe(false);
    expect(bundle.macOS.signingIdentity).toBe("-");
  });
});
