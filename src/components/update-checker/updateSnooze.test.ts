// Standalone assert check (no JS unit-test runner in this repo). Run with:
//   bun src/components/update-checker/updateSnooze.test.ts
import assert from "node:assert/strict";
import {
  isUpdateSnoozed,
  snoozeUpdate,
  SNOOZE_MS,
  URGENT_SNOOZE_MS,
} from "./updateSnooze";

const values = new Map<string, string>();
const store = {
  getItem: (key: string) => values.get(key) ?? null,
  setItem: (key: string, value: string) => void values.set(key, value),
};
const now = Date.UTC(2026, 11, 23);
const snoozed = (version: string, urgent: boolean, at: number) =>
  isUpdateSnoozed(version, urgent, at, store);

// Nothing was declined yet.
assert.equal(snoozed("1.0.12", false, now), false);

// "Not now" hides that version for seven days.
snoozeUpdate("1.0.12", now, store);
assert.equal(snoozed("1.0.12", false, now), true);
assert.equal(snoozed("1.0.12", false, now + SNOOZE_MS - 1), true);
assert.equal(snoozed("1.0.12", false, now + SNOOZE_MS), false);

// An urgent version asks again after one day.
assert.equal(snoozed("1.0.12", true, now + URGENT_SNOOZE_MS - 1), true);
assert.equal(snoozed("1.0.12", true, now + URGENT_SNOOZE_MS), false);

// A newer version asks at once.
assert.equal(snoozed("1.0.13", false, now + 1), false);

// It lasts across restarts: only the store holds it.
assert.deepEqual(JSON.parse([...values.values()][0]), {
  version: "1.0.12",
  at: now,
});

// A clock set back, a damaged record or missing storage never hides it.
assert.equal(snoozed("1.0.12", false, now - 1), false);
values.set([...values.keys()][0], "not json");
assert.equal(snoozed("1.0.12", false, now), false);
const broken = {
  getItem: () => {
    throw new Error("storage unavailable");
  },
  setItem: () => {
    throw new Error("storage unavailable");
  },
};
assert.doesNotThrow(() => snoozeUpdate("1.0.12", now, broken));
assert.equal(isUpdateSnoozed("1.0.12", false, now, broken), false);

console.log("updateSnooze tests passed");
