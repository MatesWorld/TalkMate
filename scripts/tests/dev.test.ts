import { expect, setSystemTime, test } from "bun:test";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  buildInputs,
  identity,
  previewBuildFolder,
} from "../../ios/Scripts/dev-build";
import {
  installDevice,
  liveLaunchCommand,
  wifiHost,
} from "../../ios/Scripts/install-dev";
import { connectedOrigin, installSite } from "../../ios/Scripts/install-link";
import { ownsMetro, switchScreens } from "../../ios/Scripts/dev";
import {
  checkoutId,
  digest,
  git,
  mirror,
  root,
  sources,
  tryLock,
} from "../dev/shared";
import { requestDesktop } from "../dev/switch";
import { trimBuilds } from "../dev/native";
import { seedModels } from "../dev/models";

function fixture(run: (dir: string) => void) {
  const path = mkdtempSync(join(tmpdir(), "talkmate-dev-"));
  try {
    run(path);
  } finally {
    rmSync(path, { recursive: true, force: true });
  }
}

test("T3 actions are manual and resolve to local development commands", () => {
  const { scripts } = JSON.parse(
    readFileSync(join(root, "package.json"), "utf8"),
  );
  const actions = JSON.parse(
    readFileSync(join(root, "t3.json"), "utf8"),
  ).scripts;
  expect(actions.map((a: { command: string }) => a.command)).toEqual([
    "bun run dev:desktop",
    "bun run dev:compare",
    "bun run dev:ios",
    "bun run dev:ipad",
    "bun run dev:device:live",
    "bun run dev:device",
    "bun run dev:device:link",
  ]);
  expect(actions.map((a: { name: string }) => a.name)).toEqual([
    "Preview desktop",
    "Open side by side",
    "Preview iPhone",
    "Preview iPad",
    "Preview physical device",
    "Install standalone build",
    "Create private install link",
  ]);
  for (const action of actions) {
    expect(action.runOnWorktreeCreate).toBe(false);
    expect(action.runOnSettle).toBeFalsy();
    expect(scripts[action.command.split(" ")[2]]).toBeTruthy();
  }
});

test("a checkout owns one session, and two checkouts have different identities", () => {
  fixture((dir) => {
    const one = checkoutId(join(dir, "a/notes"));
    const two = checkoutId(join(dir, "b/notes"));
    expect(one).not.toBe(two);
    expect(one).toMatch(/^[0-9a-f]{16}$/);
    const lock = join(dir, one + ".sqlite");
    const release = tryLock(lock)!;
    expect(tryLock(lock)).toBeUndefined();
    release();
    tryLock(lock)!();
  });
});

test("builds see staged, untracked and edited inputs, and forget files deleted by another checkout", () => {
  fixture((dir) => {
    const from = join(dir, "source");
    const to = join(dir, "build");
    mkdirSync(from);
    git(from, "init", "--quiet");
    const old = join(from, "existing.rs");
    writeFileSync(old, "first");
    git(from, "add", "existing.rs");
    const capture = () => sources(from, ["."]);
    const v1 = capture();
    mirror(from, to, v1);
    writeFileSync(old, "changed");
    writeFileSync(join(from, "new.rs"), "नमस्ते");
    const v2 = capture();
    expect(v2.get("existing.rs")).not.toEqual(v1.get("existing.rs"));
    mirror(from, to, v2);
    expect(readFileSync(join(to, "new.rs"), "utf8")).toEqual("नमस्ते");
    rmSync(old);
    mirror(from, to, capture());
    expect(existsSync(join(to, "existing.rs"))).toBe(false);
    writeFileSync(old, "other");
    expect(() => mirror(from, to, v1)).toThrow();
    mirror(from, to, capture());
    expect(readFileSync(join(to, "existing.rs"), "utf8")).toBe("other");
  });
});

test("older builds stay on disk until both preview windows release them", () => {
  fixture((dir) => {
    const builds = Array.from({ length: 5 }, (_, n) => {
      const path = join(dir, digest(String(n)));
      mkdirSync(path);
      utimesSync(path, 100 + n, 100 + n);
      return path;
    });
    const one = tryLock(builds[0] + ".sqlite", true)!;
    const two = tryLock(builds[0] + ".sqlite", true)!;
    trimBuilds(dir);
    expect(builds.map(existsSync)).toEqual([true, false, true, true, true]);
    one();
    trimBuilds(dir);
    expect(existsSync(builds[0])).toBe(true);
    two();
    trimBuilds(dir);
    expect(existsSync(builds[0])).toBe(false);
  });
});

test("previews reuse verified model files without linking or writing to the installed app", async () => {
  const path = mkdtempSync(join(tmpdir(), "talkmate-models-"));
  try {
    const cache = join(path, "cache");
    const installed = join(path, "installed");
    mkdirSync(installed);
    const good = {
      id: "main",
      kind: "speech" as const,
      file: "model.gguf",
      recommended: true,
      bytes: 5,
      sha256: digest("model"),
    };
    const wrong = { ...good, file: "wrong.gguf" };
    const optional = {
      ...good,
      id: "extra",
      file: "extra.gguf",
      recommended: false,
      sha256: digest("extra"),
    };
    const original = join(installed, good.file);
    writeFileSync(original, "model");
    writeFileSync(join(installed, wrong.file), "other");
    writeFileSync(join(installed, optional.file), "extra");
    const one = join(path, "dev-1");
    const two = join(path, "dev-2");
    await seedModels(
      [{ ...wrong, sha256: digest("other checksum") }, good, optional],
      installed,
      cache,
      one,
    );
    expect(existsSync(join(one, wrong.file))).toBe(false);
    expect(readFileSync(join(one, optional.file), "utf8")).toBe("extra");
    expect(statSync(original).nlink).toBe(1);
    await seedModels([good], installed, cache, two);
    rmSync(join(one, good.file));
    expect(readFileSync(join(two, good.file), "utf8")).toBe("model");
    expect(readFileSync(original, "utf8")).toBe("model");
  } finally {
    rmSync(path, { recursive: true, force: true });
  }
});

const config =
  "DEVELOPMENT_TEAM = ABCD234567\nTALKMATE_BUNDLE_ID = com.example.talkmate\nTALKMATE_APP_GROUP = group.com.example.talkmate\nCHATGPT_SIGN_IN = NO\n";
test("the device always has one Dev app and keyboard separate from the regular app", () => {
  const phone = identity(config);
  expect(phone).toMatchObject({
    bundle: "com.example.talkmate.dev",
    group: "group.com.example.talkmate.dev",
    name: "TalkMate Dev",
    scheme: "talkmate-dev",
    chatgpt: "NO",
  });
  expect(identity()).toMatchObject({
    bundle: "local.talkmate.dev.sim",
    group: "group.local.talkmate.dev.sim",
    scheme: "talkmate-dev-sim",
  });
  expect(() => identity("")).toThrow();
});

test("physical previews pass the live screen address to the app after Xcode's options", () => {
  const { bundle } = identity(config);
  const cmd = liveLaunchCommand("phone", bundle, "192.168.1.4:8081");
  expect(cmd.slice(cmd.indexOf("--device"))).toEqual([
    "--device",
    "phone",
    "--terminate-existing",
    bundle,
    "--",
    "-RCT_jsLocation",
    "192.168.1.4:8081",
  ]);
});

test("live preview restores its build after a link replaced the app on the device", async () => {
  const build = {
    bundle: identity(config).bundle,
    withApp: (use: (app: string) => Promise<void>) => use("live.app"),
  };
  let installed = "";
  const launched: string[] = [];
  const preview = () =>
    installDevice("phone", build, "192.168.1.4:8081", async (cmd) => {
      if (cmd.includes("install")) installed = cmd.at(-1)!;
      if (cmd.includes("launch")) launched.push(installed);
    });
  await preview();
  installed = "standalone.app";
  await preview();
  expect(launched).toEqual(["live.app", "live.app"]);
});

test("iPhone and iPad builds keep separate signed output and reuse it on the same device", () => {
  const phone = previewBuildFolder("phone");
  expect(previewBuildFolder(null)).not.toBe(phone);
  expect(previewBuildFolder(null)).not.toBe(previewBuildFolder());
  expect(previewBuildFolder("phone")).toBe(phone);
  expect(previewBuildFolder("tablet")).not.toBe(phone);
  expect(previewBuildFolder()).toBe("preview-sim");
  expect(phone).not.toContain("phone");
});

test("the install link waits for the tunnel to connect, without an early DNS lookup", () => {
  const origin = "https://some-new-link.trycloudflare.com";
  const message = "INF Registered tunnel connection connIndex=0";
  expect(connectedOrigin(origin)).toBeUndefined();
  expect(connectedOrigin(message)).toBeUndefined();
  expect(connectedOrigin(`| ${origin} |\n${message}`)).toBe(origin);
});

test("one private link serves the same complete package to both devices and expires", async () => {
  const build = {
    ipa: join(root, "package.json"),
    bundle: identity(config).bundle,
    build: "36",
  };
  const origin = "https://test.trycloudflare.com";
  const { url, handle, expires } = installSite(build, origin, "fix/<keyboard>");
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: handle });
  const request = (address: string, options?: RequestInit) =>
    fetch(new URL(new URL(address).pathname, server.url), options);
  try {
    expect(url).not.toBe(installSite(build, origin, "fix").url);
    const page = await request(url);
    expect(page.headers.get("cache-control")).toContain("no-store");
    const html = await page.text();
    expect(html).toContain("fix/&lt;keyboard&gt;");
    const href = html.match(/href="(itms-services:[^"]+)"/)![1];
    const action = new URL(href.replace("&amp;", "&")).searchParams;
    expect(action.get("action")).toBe("download-manifest");
    const manifest = action.get("url")!;
    expect(manifest).toBe(url + "/manifest.plist");
    const response = await request(manifest);
    expect(response.headers.get("content-type")).toContain("text/xml");
    const xml = await response.text();
    expect(xml).toContain("<string>com.example.talkmate.dev</string>");
    expect(xml).toContain("<string>36</string>");
    const ipa = url + "/TalkMate.ipa";
    expect(xml).toContain(`<string>${ipa}</string>`);
    const bytes = readFileSync(build.ipa);
    expect(
      (await request(ipa, { method: "HEAD" })).headers.get("content-length"),
    ).toBe(String(bytes.length));
    for (const device of ["iPhone", "iPad"]) {
      const download = await request(ipa, {
        headers: { "User-Agent": device },
      });
      expect(download.headers.get("content-type")).toBe(
        "application/octet-stream",
      );
      expect(Buffer.from(await download.arrayBuffer())).toEqual(bytes);
    }
    const partial = await request(ipa, { headers: { Range: "bytes=1-3" } });
    expect(partial.status).toBe(206);
    expect(Buffer.from(await partial.arrayBuffer())).toEqual(
      bytes.subarray(1, 4),
    );
    for (const unknown of [
      origin,
      origin + "/TalkMate.ipa",
      url + "/ExportOptions.plist",
      url + "/../package.json",
    ])
      expect((await request(unknown)).status).toBe(404);
    expect((await request(ipa, { method: "POST" })).status).toBe(404);
    setSystemTime(expires);
    for (const route of [url, manifest, ipa])
      expect((await request(route)).status).toBe(404);
  } finally {
    setSystemTime();
    await server.stop(true);
  }
});

test("replacing waits for a successful build, comparisons keep both, and the latest click wins", async () => {
  const cache = mkdtempSync(join(tmpdir(), "talkmate-switch-"));
  const a = checkoutId("first"),
    b = checkoutId("second");
  const first = (await requestDesktop(cache, a, false))!;
  const retired = () => existsSync(join(first.session, "close"));
  let second: typeof first | undefined;
  try {
    expect(await first.activate()).toBe(true);
    const failed = (await requestDesktop(cache, b, false))!;
    failed.release();
    expect(retired()).toBe(false);
    const slow = (await requestDesktop(cache, b, false))!;
    expect(await requestDesktop(cache, a, false)).toBeUndefined();
    expect(await slow.activate()).toBe(false);
    slow.release();
    second = (await requestDesktop(cache, b, true))!;
    expect(await second.activate()).toBe(true);
    expect(retired()).toBe(false);
    expect(await requestDesktop(cache, a, true)).toBeUndefined();
    expect(existsSync(join(first.session, "focus"))).toBe(true);
    const focus = requestDesktop(cache, b, false);
    await Bun.sleep(10);
    expect(retired()).toBe(true);
    first.release();
    expect(await focus).toBeUndefined();
    expect(existsSync(join(second.session, "focus"))).toBe(true);
  } finally {
    if (existsSync(join(first.session, "ready"))) first.release();
    second?.release();
    rmSync(cache, { recursive: true, force: true });
  }
});

test("the last button pressed during a build decides whether to keep the first window", async () => {
  const cache = mkdtempSync(join(tmpdir(), "talkmate-choice-"));
  const a = checkoutId("a"),
    b = checkoutId("b");
  const first = (await requestDesktop(cache, a, false))!;
  const second = (await requestDesktop(cache, b, true))!;
  try {
    await first.activate();
    expect(await requestDesktop(cache, b, false)).toBeUndefined();
    const opening = second.activate();
    const closing = existsSync(join(first.session, "close"));
    first.release();
    expect(await opening).toBe(true);
    expect(closing).toBe(true);
  } finally {
    if (existsSync(join(first.session, "ready"))) first.release();
    second.release();
    rmSync(cache, { recursive: true, force: true });
  }
});

test("switching iPhone leaves iPad running and retires the old server only after the last switch", async () => {
  const cache = mkdtempSync(join(tmpdir(), "talkmate-screens-"));
  const servers = new Map<number, () => void>();
  const owners: Promise<void>[] = [];
  let port = 7000;
  const start = async () => {
    const n = ++port;
    const { promise: exited, resolve } = Promise.withResolvers<number>();
    const kill = () => {
      servers.delete(n);
      resolve(0);
    };
    servers.set(n, kill);
    return { port: n, metro: { exited, kill } };
  };
  const show = async (
    target: "iphone" | "ipad" | "device-test",
    checkout: string,
    offline = false,
  ) => {
    const ready = Promise.withResolvers<number | undefined>();
    const owner = switchScreens(
      cache,
      target,
      checkout,
      offline ? "standalone" : target === "device-test" ? "lan" : "localhost",
      async (_, selected) => {
        ready.resolve(selected);
        return { key: "matching" };
      },
      start,
      async (p) => servers.has(p),
    );
    owners.push(owner);
    return Promise.race([ready.promise, owner.then(() => ready.promise)]);
  };
  try {
    const a = await show("iphone", "notes");
    expect(await show("ipad", "notes")).toBe(a);
    const b = await show("iphone", "settings");
    expect(a).not.toBe(b);
    expect(servers.size).toBe(2);
    await expect(
      switchScreens(
        cache,
        "ipad",
        "broken",
        "localhost",
        async () => {
          throw Error("failed build");
        },
        start,
        async (p) => servers.has(p),
      ),
    ).rejects.toThrow("failed build");
    expect(servers.size).toBe(2);
    expect(await show("ipad", "settings")).toBe(b);
    await owners[0];
    expect([...servers.keys()]).toEqual([b!]);
    const device = await show("device-test", "settings");
    expect(device).not.toBe(b);
    const replacement = await show("device-test", "notes");
    await owners[4];
    expect([...servers.keys()]).toEqual([b!, replacement!]);
    expect(await show("device-test", "notes", true)).toBeUndefined();
    await owners[5];
    expect([...servers.keys()]).toEqual([b!]);
  } finally {
    for (const stop of servers.values()) stop();
    await Promise.all(owners);
    rmSync(cache, { recursive: true, force: true });
  }
});

test("only live screens and their assets can change without rebuilding the iOS app", () => {
  const app = new Map([
    ["ios/AppScreens/src/page.tsx", "a"],
    ["ios/AppScreens/assets/picture.png", "b"],
    ["ios/AppScreens/contract/bridge.ts", "c"],
    ["ios/TalkMateKeyboard/Keys.swift", "d"],
    ["ios/AppScreens/package.json", "e"],
    ["core/src/lib.rs", "f"],
  ]);
  expect(buildInputs(app, false)).toEqual([...app]);
  expect(buildInputs(app, true)).toEqual([...app].slice(2));
});

test("the simulator refuses another worktree's screen server", async () => {
  const project = "/preview/feature A";
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: () =>
      new Response("packager-status:running", {
        headers: { "X-React-Native-Project-Root": encodeURI(project) },
      }),
  });
  try {
    expect(await ownsMetro(server.port!, project)).toBe(true);
    expect(await ownsMetro(server.port!, "/preview/feature B")).toBe(false);
  } finally {
    server.stop(true);
  }
});

test("a live device preview only uses a private local address", () => {
  const addr = (address: string) => ({
    family: "IPv4" as const,
    internal: false,
    address,
    netmask: "255.255.255.0",
    cidr: null,
    mac: "",
  });
  expect(
    wifiHost({
      lo0: [addr("127.0.0.1")],
      utun0: [addr("10.1.1.5")],
      en0: [addr("192.168.1.4")],
    }),
  ).toBe("192.168.1.4");
  expect(() => wifiHost({ en0: [addr("203.0.113.1")] })).toThrow(
    "trusted Wi-Fi",
  );
});
