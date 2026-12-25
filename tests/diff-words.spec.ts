import { test, expect } from "@playwright/test";
import { cleanupChanges } from "../src/components/onboarding/CleanupReveal";
import { diffWords } from "../src/components/onboarding/diffWords";

const kinds = (said: string, wrote: string) =>
  diffWords(said, wrote).map(({ kind, text }) => `${kind}:${text}`);

test("filler words and self-corrections drop, the written spelling stays", () => {
  expect(
    kinds("Um let's meet on Tuesday no wait Friday", "Let's meet on Friday."),
  ).toEqual([
    "drop:Um",
    "keep:Let's",
    "keep:meet",
    "keep:on",
    "drop:Tuesday",
    "drop:no",
    "drop:wait",
    "keep:Friday.",
  ]);
});

test("numbers and apostrophes are the same word, not corrections", () => {
  expect(kinds("lets meet at two", "Let's meet at 2.")).toEqual([
    "keep:Let's",
    "keep:meet",
    "keep:at",
    "keep:2.",
  ]);
});

test("a kept word remembers how it was said", () => {
  expect(diffWords("lets go", "Let's go.")[0].spoken).toBe("lets");
});

test("a rewritten word is a drop and an add", () => {
  expect(kinds("gonna go", "going to go")).toEqual([
    "drop:gonna",
    "add:going",
    "add:to",
    "keep:go",
  ]);
});

test("a clean sentence has nothing to change", () => {
  expect(kinds("All good here.", "All good here.")).toEqual([
    "keep:All",
    "keep:good",
    "keep:here.",
  ]);
  expect(diffWords("", "")).toEqual([]);
});

const removed = (said: string, wrote: string) =>
  cleanupChanges(said, wrote)
    ?.words.filter((word) => word.filler)
    .map((word) => word.text);

test("only removed words are marked as fillers", () => {
  expect(
    removed(
      "um can you make this email sound you know friendlier",
      "Can you make this email sound friendlier?",
    ),
  ).toEqual(["um", "you", "know"]);
  expect(
    removed(
      "things I need from the store eggs milk bread coffee and dish soap",
      "Things I need from the store:\n• Eggs\n• Milk\n• Bread\n• Coffee\n• Dish soap",
    ),
  ).toEqual(["and"]);
});

test("bare punctuation is never a word, kept or removed", () => {
  expect(kinds("a - b", "a • b")).toEqual([
    "keep:a",
    "drop:-",
    "add:•",
    "keep:b",
  ]);
  expect(removed("well - yes", "Well, yes.")).toBeUndefined();
});

test("no reveal when nothing changed or the text has no spaces", () => {
  expect(removed("All good here.", "All good here.")).toBeUndefined();
  expect(removed("嗯我想去商店", "我想去商店。")).toBeUndefined();
});

test("words line up across a correction and list markers", () => {
  expect(cleanupChanges("um eggs and milk", "• Eggs\n• Milk")?.from).toEqual([
    undefined,
    1,
    undefined,
    3,
  ]);
  const long = "a long dictation ".repeat(100);
  expect(cleanupChanges("um " + long, long)).toBeUndefined();
});
