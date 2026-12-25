// Moves installers between the release jobs. Anyone can download the
// artifacts of a public repository, so each file is encrypted to the release
// key first: build jobs need only its public half, and hold no secrets.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";

const SUFFIX = ".sealed";

export const sha256 = (data: Uint8Array) =>
  crypto.createHash("sha256").update(data).digest("hex");

/** RSA-OAEP wraps a fresh AES-256-GCM key: wrapped key, nonce, tag, data. */
export function seal(data: Uint8Array, publicKey: string): Buffer {
  const key = crypto.randomBytes(32);
  const nonce = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv("aes-256-gcm", key, nonce);
  const body = Buffer.concat([cipher.update(data), cipher.final()]);
  const wrapped = crypto.publicEncrypt(
    { key: publicKey, oaepHash: "sha256" },
    key,
  );
  return Buffer.concat([wrapped, nonce, cipher.getAuthTag(), body]);
}

export function open(sealed: Uint8Array, privateKey: string): Buffer {
  const { modulusLength } =
    crypto.createPrivateKey(privateKey).asymmetricKeyDetails ?? {};
  if (!modulusLength) throw new Error("The handoff key is not an RSA key.");
  const wrapped = modulusLength / 8;
  const key = crypto.privateDecrypt(
    { key: privateKey, oaepHash: "sha256" },
    sealed.subarray(0, wrapped),
  );
  const decipher = crypto.createDecipheriv(
    "aes-256-gcm",
    key,
    sealed.subarray(wrapped, wrapped + 12),
  );
  decipher.setAuthTag(sealed.subarray(wrapped + 12, wrapped + 28));
  return Buffer.concat([
    decipher.update(sealed.subarray(wrapped + 28)),
    decipher.final(),
  ]);
}

/** Encrypts every file of `from`, and returns the originals' checksums in
 * sha256sum's format. */
export function sealFolder(from: string, to: string, publicKey: string) {
  const names = fs.readdirSync(from).sort();
  if (names.length === 0) throw new Error(`Nothing to hand over in ${from}.`);
  fs.mkdirSync(to, { recursive: true });
  return names
    .map((name) => {
      const data = fs.readFileSync(path.join(from, name));
      fs.writeFileSync(path.join(to, name + SUFFIX), seal(data, publicKey));
      return `${sha256(data)}  ${name}`;
    })
    .join("\n");
}

export function parseChecksums(text: string): Map<string, string> {
  const sums = new Map<string, string>();
  for (const line of text.trim().split("\n")) {
    const match = line.match(/^([0-9a-f]{64}) {2}([\w.-]+)$/);
    if (!match) throw new Error(`Not a checksum: "${line}"`);
    sums.set(match[2], match[1]);
  }
  return sums;
}

/** Decrypts exactly the files the earlier job listed, unaltered. */
export function openFolder(
  from: string,
  to: string,
  privateKey: string,
  checksums: string,
) {
  const expected = parseChecksums(checksums);
  const received = fs.readdirSync(from).sort();
  const wanted = [...expected.keys()].map((name) => name + SUFFIX).sort();
  if (received.join() !== wanted.join())
    throw new Error(
      `Expected ${wanted.join(", ")}; got ${received.join(", ")}`,
    );
  fs.mkdirSync(to, { recursive: true });
  for (const [name, sum] of expected) {
    const data = open(
      fs.readFileSync(path.join(from, name + SUFFIX)),
      privateKey,
    );
    if (sha256(data) !== sum)
      throw new Error(`${name} is not the file the earlier job produced.`);
    fs.writeFileSync(path.join(to, name), data);
  }
}
