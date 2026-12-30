import { join } from "node:path";

// GitHub's build jobs configure their own toolchains.
// Local setup must not replace those compiler, SDK or output-directory choices.
export function getTauriCommand(
  platform: NodeJS.Platform,
  githubActions: string | undefined,
  tauriArgs: string[],
): string[] {
  return platform === "win32" && githubActions !== "true"
    ? [
        "powershell.exe",
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        join(import.meta.dir, "tauri-windows.ps1"),
        ...tauriArgs,
      ]
    : [
        join(
          import.meta.dir,
          "..",
          "node_modules",
          ".bin",
          platform === "win32" ? "tauri.exe" : "tauri",
        ),
        ...tauriArgs,
      ];
}

if (
  import.meta.main &&
  process.argv.length === 3 &&
  process.argv[2] === "dev" &&
  process.env.GITHUB_ACTIONS !== "true"
) {
  const { desktop } = await import("./dev/desktop");
  await desktop();
} else if (import.meta.main) {
  const processResult = Bun.spawnSync(
    getTauriCommand(
      process.platform,
      process.env.GITHUB_ACTIONS,
      process.argv.slice(2),
    ),
    {
      cwd: join(import.meta.dir, ".."),
      stdin: "inherit",
      stdout: "inherit",
      stderr: "inherit",
    },
  );

  process.exit(processResult.exitCode);
}
