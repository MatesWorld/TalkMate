// Standalone assert check (no JS unit-test runner in this repo). Run with:
//   bun src/components/update-checker/pendingUpdate.test.ts
import assert from "node:assert/strict";
import {
  forgetPendingUpdate,
  rememberPendingUpdate,
  takePendingUpdate,
} from "./pendingUpdate";

const values = new Map<string, string>();
const store = {
  getItem: (key: string) => values.get(key) ?? null,
  setItem: (key: string, value: string) => void values.set(key, value),
  removeItem: (key: string) => void values.delete(key),
};

// No update was pending.
assert.equal(takePendingUpdate("1.0.37", store), null);

// The restart reached the new version.
rememberPendingUpdate("1.0.37", store);
assert.equal(takePendingUpdate("1.0.37", store), "installed");

// The restart came back as the old version: reported once.
rememberPendingUpdate("1.0.37", store);
assert.equal(takePendingUpdate("1.0.36", store), "failed");
assert.equal(takePendingUpdate("1.0.36", store), null);

// A failure reported right away is not reported again at the next start.
rememberPendingUpdate("1.0.37", store);
forgetPendingUpdate(store);
assert.equal(takePendingUpdate("1.0.36", store), null);

// Unavailable storage never reports a failure.
const broken = {
  getItem: () => {
    throw new Error("denied");
  },
  setItem: () => {
    throw new Error("denied");
  },
  removeItem: () => {
    throw new Error("denied");
  },
};
rememberPendingUpdate("1.0.37", broken);
assert.equal(takePendingUpdate("1.0.36", broken), null);

console.log("pendingUpdate tests passed");
