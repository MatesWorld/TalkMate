import { expect, test } from "bun:test";
import { getAllKeyPaths, hasTranslation } from "../check-translations";

const english = { menu: { label: "Files", files_other: "files" } };

test("a present translation must be text, including plural forms", () => {
  for (const value of [null, false, 0, [], ["files"], {}, { nested: "x" }]) {
    for (const key of ["label", "files_few"]) {
      expect(() => getAllKeyPaths({ menu: { [key]: value } }, english)).toThrow(
        `menu.${key}`,
      );
    }
  }
});

test("missing translations can fall back and extra plural forms are valid", () => {
  expect(getAllKeyPaths({ menu: {} }, english)).toEqual([]);
  const paths = getAllKeyPaths({ menu: { files_few: "pliki" } }, english);
  expect(paths).toEqual([["menu", "files_few"]]);
  expect(hasTranslation(english, paths[0])).toBe(true);
  expect(hasTranslation(english, ["menu", "other_few"])).toBe(false);
});
