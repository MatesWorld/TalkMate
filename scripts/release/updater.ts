// Checks updater signatures the way installed apps do.
import crypto from "node:crypto";

/** Every installed app trusts only this key and address, so neither can
 * change in tauri.conf.json without cutting those apps off from updates. */
export const INSTALLED_APPS = {
  pubkey:
    "dW50cnVzdGVkIGNvbW1lbnQ6IG1pbmlzaWduIHB1YmxpYyBrZXk6IDQ4MzE5N0Y5NkVGN0E0QUUKUldTdXBQZHUrWmN4U0J6M2FvSkhvdFo0RlVNbnFpbTVYYk13b0FBbFkrelc5VnlNV0tWWFN3cDUK",
  endpoint:
    "https://gettalkmate.com/updates/{{target}}/{{arch}}/{{current_version}}",
};

const ED25519_PREFIX = Buffer.from("302a300506032b6570032100", "hex");
const lines = (base64: string) =>
  Buffer.from(base64, "base64").toString("utf8").split("\n");

/** Model catalogues and updates use the same Tauri signing key. Returns
 * the authenticated comment so updates can also check their version. */
export function verifySignedFile(
  data: Uint8Array,
  signature: string,
  pubkey = INSTALLED_APPS.pubkey,
) {
  const key = Buffer.from(lines(pubkey)[1], "base64");
  const [, signed = "", comment = "", commentSignature = ""] = lines(signature);
  const packet = Buffer.from(signed, "base64");
  const trusted = comment.replace(/^trusted comment: /, "");
  const publicKey = crypto.createPublicKey({
    key: Buffer.concat([ED25519_PREFIX, key.subarray(10)]),
    format: "der",
    type: "spki",
  });
  const verify = (message: Uint8Array, proof: Uint8Array) =>
    proof.length === 64 && crypto.verify(null, message, publicKey, proof);

  if (packet.subarray(0, 2).toString() !== "ED" || packet.length !== 74)
    throw new Error("Not a prehashed minisign signature.");
  if (!packet.subarray(2, 10).equals(key.subarray(2, 10)))
    throw new Error("Signed with a key installed apps do not trust.");
  const proof = packet.subarray(10);
  const digest = crypto.createHash("blake2b512").update(data).digest();
  if (!verify(digest, proof))
    throw new Error("The updater signature does not match the file.");
  if (
    !verify(
      Buffer.concat([proof, Buffer.from(trusted)]),
      Buffer.from(commentSignature, "base64"),
    )
  )
    throw new Error("The updater signature's comment was altered.");
  return trusted;
}

export function verifyUpdate(
  data: Uint8Array,
  signature: string,
  version: string,
  pubkey = INSTALLED_APPS.pubkey,
) {
  const trusted = verifySignedFile(data, signature, pubkey);
  if (!trusted.split("\t").includes(`version:${version}`))
    throw new Error(`The updater signature is not for ${version}.`);
}
