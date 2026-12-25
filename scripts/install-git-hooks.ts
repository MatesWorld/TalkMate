import { existsSync } from "node:fs";
import { join } from "node:path";

const root = join(import.meta.dir, "..");

// Source archives have no Git metadata; CI runs the checks in its workflow.
if (!process.env.CI && existsSync(join(root, ".git"))) {
  const existing = Bun.spawnSync(["git", "config", "--get", "core.hooksPath"], {
    cwd: root,
  });
  const hooksPath = existing.stdout.toString().trim();

  if (hooksPath && hooksPath !== ".githooks") {
    throw new Error(
      `Git hooks already use ${hooksPath}. Call .githooks/pre-push from your pre-push hook to protect main.`,
    );
  }

  const result = Bun.spawnSync(
    ["git", "config", "--local", "core.hooksPath", ".githooks"],
    { cwd: root, stdout: "inherit", stderr: "inherit" },
  );
  process.exit(result.exitCode);
}
