// The private download bucket, over R2's S3 API. An "Object Read & Write"
// token limited to one bucket works only there, not with Wrangler.
import { S3Client } from "bun";

export interface Stored {
  data: Uint8Array;
  etag: string;
}

export interface Listed {
  key: string;
  modified: string;
}

/** What a write may replace. An ETag allows only the version read earlier. */
export type Replaces = "anything" | "nothing" | { etag: string };

export class Storage {
  private client: S3Client;

  constructor(env: Record<string, string | undefined>) {
    const { R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY } = env;
    if (!R2_ACCESS_KEY_ID || !R2_SECRET_ACCESS_KEY)
      throw new Error(
        "R2_ACCESS_KEY_ID and R2_SECRET_ACCESS_KEY are not set. Add them to the desktop-publish environment.",
      );
    this.client = new S3Client({
      accessKeyId: R2_ACCESS_KEY_ID,
      secretAccessKey: R2_SECRET_ACCESS_KEY,
      bucket: env.R2_BUCKET,
      endpoint: env.R2_ENDPOINT,
      region: "auto",
    });
  }

  private async request(
    method: "GET" | "PUT" | "DELETE",
    key: string,
    init: RequestInit = {},
  ) {
    const url = this.client.presign(key, { method, expiresIn: 3600 });
    const response = await fetch(url, { ...init, method });
    if (!response.ok && response.status !== 404)
      // Never the URL: it carries a signature.
      throw new Error(`${method} ${key} failed (${response.status}).`);
    return response;
  }

  async get(key: string): Promise<Stored | null> {
    // Compressing a response would change its ETag.
    const response = await this.request("GET", key, {
      headers: { "accept-encoding": "identity" },
    });
    if (response.status === 404) return null;
    const etag = response.headers.get("etag");
    if (!etag) throw new Error(`${key} came without an ETag.`);
    return { data: new Uint8Array(await response.arrayBuffer()), etag };
  }

  async put(
    key: string,
    data: Uint8Array,
    contentType: string,
    replaces: Replaces,
  ) {
    const condition: Record<string, string> =
      replaces === "anything"
        ? {}
        : replaces === "nothing"
          ? { "if-none-match": "*" }
          : { "if-match": replaces.etag };
    const response = await this.request("PUT", key, {
      body: data,
      headers: { "content-type": contentType, ...condition },
    });
    if (!response.ok) throw new Error(`${key} is gone.`);
  }

  async delete(key: string) {
    await this.request("DELETE", key);
  }

  async list(prefix: string): Promise<Listed[]> {
    const found: Listed[] = [];
    let startAfter: string | undefined;
    for (;;) {
      const page = await this.client.list({ prefix, startAfter });
      const objects = page.contents ?? [];
      for (const { key, lastModified } of objects) {
        if (!lastModified) throw new Error(`${key} has no date.`);
        found.push({ key, modified: String(lastModified) });
      }
      if (!page.isTruncated) return found;
      if (objects.length === 0) throw new Error("The file list is incomplete.");
      startAfter = objects.at(-1)!.key;
    }
  }
}
