import { randomBytes } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { branchName, root } from "../../scripts/dev/shared";
import { exportDev } from "./export-dev";

type Build = Awaited<ReturnType<typeof exportDev>>;
const lifetime = 30 * 60 * 1000;

export function installSite(build: Build, origin: string, label: string) {
  const path = "/" + randomBytes(32).toString("hex");
  const url = origin + path;
  const expires = Date.now() + lifetime;
  const manifest = `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>items</key><array><dict>
  <key>assets</key><array><dict>
    <key>kind</key><string>software-package</string>
    <key>url</key><string>${url}/TalkMate.ipa</string>
  </dict></array>
  <key>metadata</key><dict>
    <key>bundle-identifier</key><string>${build.bundle}</string>
    <key>bundle-version</key><string>${build.build}</string>
    <key>kind</key><string>software</string>
    <key>title</key><string>TalkMate Dev</string>
  </dict>
</dict></array></dict></plist>`;
  const install =
    "itms-services://?action=download-manifest&amp;url=" +
    encodeURIComponent(url + "/manifest.plist");
  const page = `<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Install TalkMate Dev</title>
<style>
:root{color-scheme:light dark;font:-apple-system-body;background:light-dark(#f5f5f5,#171414);color:light-dark(#1c1c1c,#fdfcfc)}
body{margin:0;min-height:100svh;display:grid;place-items:center;text-align:center}
main{padding:24px;max-width:22rem;overflow-wrap:anywhere}
img{border-radius:22%}h1{font-size:1.53rem;font-weight:600;margin:16px 0 4px}
p{margin:0 0 24px;color:light-dark(#6b6b6b,#a8a5a5)}
a{display:block;padding:15px 32px;border-radius:14px;background:light-dark(#1c1c1c,#fdfcfc);color:light-dark(white,#201d1d);font-weight:600;text-decoration:none}
</style>
<main><img src="${path}/dev.png" width="88" height="88" alt="">
<h1>TalkMate Dev</h1><p>${Bun.escapeHTML(label)}</p>
<a href="${install}">Install app and keyboard</a></main></html>`;
  function handle(req: Request) {
    const route = new URL(req.url).pathname;
    const response = (body: string | Blob, type: string) =>
      new Response(body, {
        headers: {
          "Content-Type": type,
          "Cache-Control": "private, no-store",
          "Referrer-Policy": "no-referrer",
          "X-Robots-Tag": "noindex, nofollow",
          "Content-Security-Policy":
            "default-src 'none'; style-src 'unsafe-inline'; img-src 'self'; frame-ancestors 'none'",
        },
      });
    if (
      Date.now() < expires &&
      (req.method === "GET" || req.method === "HEAD")
    ) {
      switch (route) {
        case path:
        case path + "/":
          return response(page, "text/html; charset=utf-8");
        case path + "/dev.png":
          return response(
            Bun.file(join(root, "ios/Scripts/dev-icons/dev.png")),
            "image/png",
          );
        case path + "/manifest.plist":
          return response(manifest, "text/xml");
        case path + "/TalkMate.ipa":
          return response(Bun.file(build.ipa), "application/octet-stream");
      }
    }
    return new Response(null, { status: 404 });
  }
  return { url, handle, expires };
}

// The Mac may cache a failed lookup for the new hostname while DNS propagates.
// Wait for Cloudflare's connection acknowledgement without querying it early.
export function connectedOrigin(log: string) {
  if (!log.includes("Registered tunnel connection")) return;
  return log.match(/https:\/\/[a-z0-9-]+\.trycloudflare\.com\b/)?.[0];
}

async function share(build: Build, dir: string) {
  let site: ReturnType<typeof installSite> | undefined;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    development: false,
    fetch: (req) => site?.handle(req) ?? new Response(null, { status: 404 }),
  });
  // Keep the link independent of any named tunnels configured on this Mac.
  const tunnel = Bun.spawn(
    ["cloudflared", "tunnel", "--no-autoupdate", "--url", server.url.href],
    {
      env: { PATH: process.env.PATH, HOME: dir },
      stdin: "ignore",
      stdout: "ignore",
      stderr: "pipe",
    },
  );
  let stopped = false;
  const stop = () => {
    stopped = true;
    tunnel.kill();
  };
  process.on("SIGINT", stop);
  process.on("SIGTERM", stop);
  process.on("exit", stop);
  let timeout = setTimeout(stop, 60000);
  try {
    let log = "";
    for await (const chunk of tunnel.stderr) {
      if (site) continue;
      log = (log + Buffer.from(chunk).toString()).slice(-8192);
      const origin = connectedOrigin(log);
      if (!origin || stopped) continue;
      site = installSite(build, origin, branchName());
      clearTimeout(timeout);
      timeout = setTimeout(stop, site.expires - Date.now());
      console.log(
        `Open in Safari on your registered iPhone or iPad:\n${site.url}\nThe address may take a moment to work. Keep it private. It expires in 30 minutes. Press Ctrl+C to close it sooner.`,
      );
    }
    if (!site)
      throw new Error(
        "Cloudflare could not start a Quick Tunnel. Check the connection and cloudflared configuration.",
      );
    if (!stopped)
      throw new Error("The tunnel closed early. Create a new install link.");
  } finally {
    clearTimeout(timeout);
    process.off("SIGINT", stop);
    process.off("SIGTERM", stop);
    process.off("exit", stop);
    stop();
    await server.stop(true);
  }
}

if (import.meta.main) {
  const [option, ...extra] = process.argv.slice(2);
  if (
    process.platform !== "darwin" ||
    extra.length ||
    (option && option !== "--check-only")
  )
    throw new Error("On the Mac, run bun run dev:device:link [--check-only].");
  if (!option && !Bun.which("cloudflared"))
    throw new Error(
      "On the Mac, install cloudflared with brew install cloudflared first.",
    );
  const dir = mkdtempSync(join(tmpdir(), "talkmate-link-"));
  try {
    const build = await exportDev(dir);
    if (!option) await share(build, dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}
