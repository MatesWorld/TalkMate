#!/usr/bin/env node
// A small stand-in for the website's screen-update routes, for Scripts/prove-screens.sh and
// for checks on Linux. It speaks the Expo Updates protocol (version 1) as the app's
// expo-updates reads it: signed manifests and directives in a multipart answer, and files
// named by their SHA-256. It is a test tool: the website's own routes replace it.
//
//   server.mjs serve    --store <dir> --port <port>
//   server.mjs publish  --store <dir> --export <expo export dir> --runtime <version> --key <private-key.pem> --url <base url>
//   server.mjs rollback --store <dir> --runtime <version> --key <private-key.pem>
//   server.mjs check    --url <base url> --runtime <version> --certificate <certificate.pem> [--current <update id>] [--failed <update id>]
import {
  createHash,
  createSign,
  createVerify,
  randomUUID,
  X509Certificate,
} from "node:crypto";
import {
  appendFileSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  writeFileSync,
} from "node:fs";
import { createServer } from "node:http";
import { join } from "node:path";

const [command, ...rest] = process.argv.slice(2);
const options = {};
for (let i = 0; i < rest.length; i += 2)
  options[rest[i].replace(/^--/, "")] = rest[i + 1];
const need = (name) => options[name] ?? fail(`Missing --${name}`);
function fail(message) {
  console.error(message);
  process.exit(1);
}

const sha256 = (data) => createHash("sha256").update(data).digest("base64url");
/** The value of the `expo-signature` header for these exact bytes. */
const signature = (text, keyPath) =>
  `sig="${createSign("RSA-SHA256").update(text).sign(readFileSync(keyPath), "base64")}", keyid="main", alg="rsa-v1_5-sha256"`;
const pointerPath = (store, runtime) =>
  join(store, "pointers", `${runtime}.json`);
const contentTypes = {
  jpg: "image/jpeg",
  png: "image/png",
  ttf: "font/ttf",
  json: "application/json",
};

function publish() {
  const store = need("store");
  const exported = need("export");
  const files = JSON.parse(
    readFileSync(join(exported, "metadata.json"), "utf8"),
  ).fileMetadata.ios;
  mkdirSync(join(store, "assets"), { recursive: true });
  mkdirSync(join(store, "updates"), { recursive: true });
  mkdirSync(join(store, "pointers"), { recursive: true });
  const base = need("url").replace(/\/$/, "");
  /**
   * Stores one file under its hash and describes it for the manifest. A phone never downloads
   * a key it already has, so the key has to change with the file: Expo names a picture by its
   * contents, and the bundle goes by its hash.
   */
  const asset = (path, name, extension, contentType) => {
    const hash = sha256(readFileSync(join(exported, path)));
    const key = name ?? hash;
    copyFileSync(join(exported, path), join(store, "assets", hash));
    return {
      hash,
      key,
      contentType,
      ...(extension ? { fileExtension: `.${extension}` } : {}),
      url: `${base}/assets/${hash}`,
    };
  };
  const manifest = {
    id: randomUUID(),
    createdAt: new Date().toISOString(),
    runtimeVersion: need("runtime"),
    launchAsset: asset(files.bundle, null, null, "application/javascript"),
    assets: files.assets.map((file) =>
      asset(
        file.path,
        file.path.split("/").pop(),
        file.ext,
        contentTypes[file.ext] ?? "application/octet-stream",
      ),
    ),
    metadata: {},
    extra: {},
  };
  const text = JSON.stringify(manifest);
  // Files first, then the update, then the pointer: a phone never gets a manifest whose files are missing.
  writeFileSync(
    join(store, "updates", `${manifest.id}.json`),
    JSON.stringify({ manifest: text, signature: signature(text, need("key")) }),
  );
  writeFileSync(
    pointerPath(store, manifest.runtimeVersion),
    JSON.stringify({ update: manifest.id }),
  );
  console.log(
    JSON.stringify({
      id: manifest.id,
      assets: manifest.assets.map((each) => each.hash),
      bundle: manifest.launchAsset.hash,
    }),
  );
}

function rollback() {
  const store = need("store");
  const directive = JSON.stringify({
    type: "rollBackToEmbedded",
    parameters: { commitTime: new Date().toISOString() },
  });
  mkdirSync(join(store, "pointers"), { recursive: true });
  writeFileSync(
    pointerPath(store, need("runtime")),
    JSON.stringify({
      rollback: { directive, signature: signature(directive, need("key")) },
    }),
  );
  console.log(JSON.stringify({ rollback: true }));
}

function serve() {
  const store = need("store");
  mkdirSync(store, { recursive: true });
  const log = (line) =>
    appendFileSync(join(store, "requests.log"), `${line}\n`);
  const nothing = (response) => {
    response.writeHead(204, {
      "expo-protocol-version": "1",
      "expo-sfv-version": "0",
      "cache-control": "private, max-age=0",
    });
    response.end();
  };
  const server = createServer((request, response) => {
    const url = new URL(request.url, "http://localhost");
    if (request.method !== "GET") return response.writeHead(405).end();
    if (url.pathname.startsWith("/assets/")) {
      const hash = url.pathname.slice("/assets/".length);
      const path = join(store, "assets", hash);
      if (!/^[A-Za-z0-9_-]+$/.test(hash) || !existsSync(path)) {
        log(`asset ${hash} 404`);
        return response.writeHead(404).end();
      }
      log(`asset ${hash} 200`);
      response.writeHead(200, {
        "cache-control": "public, max-age=31536000, immutable",
      });
      return response.end(readFileSync(path));
    }
    if (url.pathname !== "/manifest") return response.writeHead(404).end();
    const header = (name) => String(request.headers[name] ?? "");
    const runtime = header("expo-runtime-version");
    const current = header("expo-current-update-id");
    const failed = header("expo-recent-failed-update-ids");
    const describe = `manifest runtime=${runtime} current=${current || "none"} embedded=${header("expo-embedded-update-id") || "none"} failed=${failed || "none"}`;
    if (
      header("expo-protocol-version") !== "1" ||
      header("expo-platform") !== "ios" ||
      !/^[A-Za-z0-9._-]+$/.test(runtime)
    ) {
      log(`${describe} -> 400`);
      return response.writeHead(400).end();
    }
    const path = pointerPath(store, runtime);
    if (!existsSync(path)) {
      log(`${describe} -> 204 no pointer`);
      return nothing(response);
    }
    const pointer = JSON.parse(readFileSync(path, "utf8"));
    let name, body, sign;
    if (pointer.rollback) {
      // A phone already on its embedded screens has nothing to go back to.
      if (current && current === header("expo-embedded-update-id")) {
        log(`${describe} -> 204 already embedded`);
        return nothing(response);
      }
      [name, body, sign] = [
        "directive",
        pointer.rollback.directive,
        pointer.rollback.signature,
      ];
    } else {
      if (current === pointer.update || failed.includes(pointer.update)) {
        log(
          `${describe} -> 204 ${current === pointer.update ? "current" : "failed there"}`,
        );
        return nothing(response);
      }
      const update = JSON.parse(
        readFileSync(join(store, "updates", `${pointer.update}.json`), "utf8"),
      );
      [name, body, sign] = ["manifest", update.manifest, update.signature];
    }
    const boundary = `talkmate-${randomUUID()}`;
    const part = [
      `--${boundary}`,
      `content-disposition: form-data; name="${name}"`,
      "content-type: application/json; charset=utf-8",
      `expo-signature: ${sign}`,
      "",
      body,
      `--${boundary}--`,
      "",
    ].join("\r\n");
    log(
      `${describe} -> 200 ${name}${pointer.update ? ` ${pointer.update}` : ""}`,
    );
    response.writeHead(200, {
      "expo-protocol-version": "1",
      "expo-sfv-version": "0",
      "cache-control": "private, max-age=0",
      "content-type": `multipart/mixed; boundary=${boundary}`,
    });
    response.end(part);
  });
  server.listen(Number(need("port")), "127.0.0.1", () =>
    log(`listening ${server.address().port}`),
  );
  process.on("SIGTERM", () => process.exit(0));
}

/** Asks as a phone does and checks the answer as a phone would: the signature, then every file's hash. */
async function check() {
  const base = need("url").replace(/\/$/, "");
  const response = await fetch(`${base}/manifest`, {
    headers: {
      accept: "multipart/mixed,application/expo+json,application/json",
      "expo-platform": "ios",
      "expo-protocol-version": "1",
      "expo-runtime-version": need("runtime"),
      "expo-channel-name": "production",
      ...(options.current ? { "expo-current-update-id": options.current } : {}),
      ...(options.embedded
        ? { "expo-embedded-update-id": options.embedded }
        : {}),
      ...(options.failed
        ? { "expo-recent-failed-update-ids": `"${options.failed}"` }
        : {}),
    },
  });
  if (response.headers.get("expo-protocol-version") !== "1")
    fail("The answer has no expo-protocol-version: 1");
  if (response.status === 204)
    return console.log(JSON.stringify({ status: 204 }));
  if (response.status !== 200) fail(`Unexpected status ${response.status}`);
  const boundary =
    /boundary=([^;]+)/.exec(response.headers.get("content-type") ?? "")?.[1] ??
    fail("No multipart boundary");
  const text = await response.text();
  const parts = text.split(`--${boundary}`).slice(1, -1);
  if (parts.length !== 1) fail(`Expected one part, got ${parts.length}`);
  const [head, body] = parts[0]
    .replace(/^\r\n/, "")
    .replace(/\r\n$/, "")
    .split("\r\n\r\n");
  const name = /name="([^"]+)"/.exec(head)?.[1];
  const sig =
    /expo-signature: sig="([^"]+)", keyid="main", alg="rsa-v1_5-sha256"/.exec(
      head,
    )?.[1] ?? fail("The part is not signed");
  const key = new X509Certificate(readFileSync(need("certificate"))).publicKey;
  if (!createVerify("RSA-SHA256").update(body).verify(key, sig, "base64"))
    fail("The signature does not match the certificate");
  const content = JSON.parse(body);
  if (name === "directive")
    return console.log(
      JSON.stringify({ status: 200, directive: content.type }),
    );
  if (name !== "manifest") fail(`Unexpected part ${name}`);
  for (const file of [content.launchAsset, ...content.assets]) {
    const data = Buffer.from(await (await fetch(file.url)).arrayBuffer());
    if (sha256(data) !== file.hash)
      fail(`The file ${file.key} does not match its hash`);
  }
  const hermes =
    Buffer.from(await (await fetch(content.launchAsset.url)).arrayBuffer())
      .subarray(0, 4)
      .toString("hex") === "c61fbc03";
  console.log(
    JSON.stringify({
      status: 200,
      id: content.id,
      runtime: content.runtimeVersion,
      files: content.assets.length + 1,
      hermes,
    }),
  );
}

const commands = { publish, rollback, serve, check };
await (
  commands[command] ?? (() => fail(`Unknown command: ${command ?? ""}`))
)();
