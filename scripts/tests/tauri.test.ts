import { expect, test } from "bun:test";
import { join } from "node:path";
import { getTauriCommand } from "../tauri";

const scriptsDirectory = join(import.meta.dir, "..");
const binaryDirectory = join(scriptsDirectory, "..", "node_modules", ".bin");

test("local Windows commands use the setup launcher and preserve arguments", () => {
  expect(getTauriCommand("win32", undefined, ["dev", "--no-watch"])).toEqual([
    "powershell.exe",
    "-NoProfile",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    join(scriptsDirectory, "tauri-windows.ps1"),
    "dev",
    "--no-watch",
  ]);
});

test("Windows GitHub builds keep the workflow's own environment", () => {
  const args = ["build", "--target", "aarch64-pc-windows-msvc"];
  expect(getTauriCommand("win32", "true", args)).toEqual([
    join(binaryDirectory, "tauri.exe"),
    ...args,
  ]);
});

test("Mac and Linux use the normal Tauri CLI locally and in GitHub", () => {
  for (const platform of ["darwin", "linux"] as const) {
    for (const githubActions of [undefined, "true"]) {
      const args = ["build", "--verbose"];
      expect(getTauriCommand(platform, githubActions, args)).toEqual([
        join(binaryDirectory, "tauri"),
        ...args,
      ]);
    }
  }
});
