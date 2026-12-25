import assert from "node:assert/strict";
import { isTemporaryDownloadError, retryDownload } from "./retryDownload";

for (const error of [
  "Download request failed with status: 503 Service Unavailable",
  "HTTP status client error (429 Too Many Requests)",
  "error sending request for url (https://example.test/update)",
  "operation timed out",
  "error decoding response body",
])
  assert.equal(isTemporaryDownloadError(error), true, error);
for (const error of [
  "Download request failed with status: 404 Not Found",
  "Download request failed with status: 403 Forbidden",
  "signature verification failed",
  "permission denied",
  "disk full",
  "installation timed out",
  "request cancelled",
])
  assert.equal(isTemporaryDownloadError(error), false, error);

const delays: number[] = [];
let attempts = 0;
const value = await retryDownload(
  async () => {
    attempts++;
    if (attempts < 3) throw "operation timed out";
    return "downloaded";
  },
  () => {},
  async (ms) => {
    delays.push(ms);
  },
);
assert.equal(value, "downloaded");
assert.equal(attempts, 3);
assert.deepEqual(delays, [1000, 2000]);

attempts = 0;
await assert.rejects(
  retryDownload(
    async () => {
      attempts++;
      throw new Error("operation timed out");
    },
    () => {},
    async () => {},
  ),
);
assert.equal(attempts, 3);

attempts = 0;
await assert.rejects(
  retryDownload(
    async () => {
      attempts++;
      throw new Error("signature verification failed");
    },
    () => {},
    async () => {},
  ),
);
assert.equal(attempts, 1);
console.log("Download retries: all assertions passed");
