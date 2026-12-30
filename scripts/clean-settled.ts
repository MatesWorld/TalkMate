// Frees disk space and deletes merged branches. T3 Code runs it in a thread's
// worktree each time the thread settles (see t3.json).
import { Database } from "bun:sqlite";
import {
  existsSync,
  lstatSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  statSync,
} from "node:fs";
import { homedir } from "node:os";
import { basename, join, resolve } from "node:path";

const IDLE_MS = 3 * 24 * 60 * 60 * 1000;
const DERIVED_DATA_IDLE_MS = 7 * 24 * 60 * 60 * 1000;

/** The worktrees of a thread and its sub-agents, or none while one of them is
 * still open: a sub-agent often settles before the main agent has used its
 * work. */
export function settledWorktrees(t3: Database, worktree: string): string[] {
  type Thread = {
    family: string | null;
    worktree: string | null;
    settledAt: string | null;
  };
  const rows = t3
    .query<Thread, []>(
      `SELECT payload_json ->> '$.lineage.rootThreadId' AS family,
              payload_json ->> '$.worktreePath' AS worktree,
              payload_json ->> '$.settledAt' AS settledAt
       FROM orchestration_v2_projection_threads WHERE deleted_at IS NULL`,
    )
    .all();
  const key = (path: string) =>
    process.platform === "win32" ? resolve(path).toLowerCase() : resolve(path);
  const families = new Set<string>();
  const open = new Set<string | null>();
  for (const row of rows) {
    if (row.family && row.worktree && key(row.worktree) === key(worktree))
      families.add(row.family);
    if (row.settledAt === null) open.add(row.family);
  }
  // A secondary worktree may also belong to a different, still open family.
  const busy = new Set<string>();
  const candidates = new Set<string>();
  for (const row of rows) {
    if (!row.worktree) continue;
    if (open.has(row.family)) busy.add(key(row.worktree));
    if (row.family && families.has(row.family)) candidates.add(row.worktree);
  }
  if (busy.has(key(worktree))) return [];
  return [...candidates].filter((path) => !busy.has(key(path)));
}

function run(command: string[], cwd?: string): string {
  const result = Bun.spawnSync(command, { cwd, stderr: "inherit" });
  if (!result.success) throw new Error(`Failed: ${command.join(" ")}`);
  return result.stdout.toString();
}

/** Deletes what Git ignores, mostly build output. T3 then removes the
 * worktree: it keeps one that holds another Git repository, and the iOS and
 * Swift builds download some. */
function cleanWorktrees() {
  const [, ...linked] = run(["git", "worktree", "list", "--porcelain"])
    .split("\n")
    .flatMap((line) => line.match(/^worktree (.+)$/)?.[1] ?? [])
    // On Windows, Git writes C:/ and T3 writes C:\.
    .map((path) => resolve(path));
  const t3 = new Database(join(homedir(), ".t3/userdata/statev2.sqlite"), {
    readonly: true,
  });
  const current = process.env.T3CODE_WORKTREE_PATH ?? process.cwd();
  for (const worktree of settledWorktrees(t3, current)) {
    if (linked.includes(worktree) && existsSync(worktree))
      run(["git", "clean", "-ffdXq"], worktree);
  }
}

/** The local branches whose last commit is the one a pull request merged,
 * except those checked out in a worktree: Git refuses to delete them. */
export function mergedBranches(
  repo: string,
  pullRequests: { headRefName: string; headRefOid: string }[],
): string[] {
  const merged = new Set(
    pullRequests.map((pr) => `${pr.headRefName} ${pr.headRefOid}`),
  );
  const format =
    "%(if)%(worktreepath)%(then)%(else)%(refname:short) %(objectname)%(end)";
  return run(["git", "for-each-ref", "refs/heads", `--format=${format}`], repo)
    .split("\n")
    .filter((branch) => merged.has(branch))
    .map((branch) => branch.split(" ")[0]);
}

/** Asks GitHub which branches were merged: a squash merge leaves no trace of
 * it in Git. */
function deleteMergedBranches() {
  const gh = Bun.which("gh");
  if (!gh) return;
  const list = "pr list --state merged --limit 1000 --json";
  const pullRequests = Bun.spawnSync([
    gh,
    ...list.split(" "),
    "headRefName,headRefOid",
  ]);
  if (!pullRequests.success) return; // Offline. The next cleanup tries again.
  const branches = mergedBranches(".", JSON.parse(`${pullRequests.stdout}`));
  if (branches.length) run(["git", "branch", "-D", ...branches]);
}

/** Erases each large simulator that no app was installed on for a few days. */
function resetIdleSimulators() {
  const bytesAllowed = 5e9;
  type Simulator = { udid: string; dataPath: string; dataPathSize?: number };
  const { devices } = JSON.parse(
    run(["xcrun", "simctl", "list", "devices", "--json"]),
  ) as { devices: Record<string, Simulator[]> };
  for (const { udid, dataPath, dataPathSize = 0 } of Object.values(
    devices,
  ).flat()) {
    if (dataPathSize < bytesAllowed) continue;
    const apps = join(dataPath, "Containers/Bundle/Application");
    const installs = existsSync(apps) ? readdirSync(apps) : [];
    const isIdle = installs.every(
      (app) => Date.now() - statSync(join(apps, app)).mtimeMs > IDLE_MS,
    );
    if (!isIdle) continue;
    // Fails when it is already off, which is fine.
    Bun.spawnSync(["xcrun", "simctl", "shutdown", udid]);
    run(["xcrun", "simctl", "erase", udid]);
  }
}

function subfolders(folder: string): string[] {
  try {
    return readdirSync(folder, { withFileTypes: true })
      .filter((entry) => entry.isDirectory())
      .map((entry) => join(folder, entry.name));
  } catch {
    return []; // Windows does not let us read it.
  }
}

function isRealDirectory(path: string): boolean {
  try {
    const stat = lstatSync(path);
    return !stat.isSymbolicLink() && stat.isDirectory();
  } catch {
    return false;
  }
}

function isIdleTree(
  root: string,
  maxAgeMs: number,
  includeRoot: boolean,
): boolean {
  const cutoff = Date.now() - maxAgeMs;
  const rootStat = lstatSync(root);
  if (rootStat.isSymbolicLink() || !rootStat.isDirectory()) return false;
  if (includeRoot && rootStat.mtimeMs > cutoff) return false;
  const stack = [root];
  const dirs: string[] = [root];
  const files: string[] = [];
  while (stack.length) {
    const dir = stack.pop();
    if (!dir) continue;
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name);
      const stat = lstatSync(path);
      if (stat.mtimeMs > cutoff) return false;
      if (!stat.isSymbolicLink() && stat.isDirectory()) {
        stack.push(path);
        dirs.push(path);
      } else {
        files.push(path);
      }
    }
  }
  if (includeRoot) {
    const latestCutoff = Date.now() - maxAgeMs;
    for (const dir of dirs) {
      const stat = lstatSync(dir);
      if (stat.isSymbolicLink() || stat.mtimeMs > latestCutoff) return false;
    }
    for (const file of files) {
      if (lstatSync(file).mtimeMs > latestCutoff) return false;
    }
  }
  return true;
}

/** The Cargo build folders up to two levels below `root` that nothing was
 * built in for a few days. */
export function idleBuildFolders(root: string): string[] {
  return subfolders(root)
    .flatMap((folder) => [folder, ...subfolders(folder)])
    .filter((folder) => {
      const tag = join(folder, "CACHEDIR.TAG");
      if (!existsSync(tag) || !readFileSync(tag, "utf8").includes("by cargo"))
        return false;
      return isIdleTree(folder, IDLE_MS, false);
    });
}

export function isStaleDerivedData(folder: string): boolean {
  if (!/^TalkMate-[a-z]{28}$/.test(basename(folder))) return false;
  try {
    return isIdleTree(folder, DERIVED_DATA_IDLE_MS, true);
  } catch {
    return false;
  }
}

/** TalkMate Xcode DerivedData folders untouched for a week. */
export function staleDerivedDataFolders(root: string): string[] {
  if (!isRealDirectory(root)) return [];
  return subfolders(root).filter(isStaleDerivedData);
}

export function deleteStaleDerivedData(
  root = join(homedir(), "Library/Developer/Xcode/DerivedData"),
  confirmIdle: (folder: string) => boolean = isStaleDerivedData,
) {
  if (!isRealDirectory(root)) return;
  for (const folder of subfolders(root)) {
    if (!isStaleDerivedData(folder)) continue;
    try {
      if (!isRealDirectory(root) || !confirmIdle(folder)) continue;
      rmSync(folder, { recursive: true, force: true });
    } catch {
      // The next cleanup tries again.
    }
  }
}

/** Windows builds fail when paths are long, so agents build in short folders
 * such as C:\t, where no worktree cleanup finds them. */
function deleteIdleBuilds() {
  for (const root of ["C:\\", process.env.LOCALAPPDATA ?? []].flat()) {
    for (const folder of idleBuildFolders(root)) {
      const trash = `${folder}.deleting`;
      try {
        // Fails while a program has a file open, before anything is deleted.
        renameSync(folder, trash);
        rmSync(trash, { recursive: true, force: true });
      } catch {
        // The next cleanup tries again.
      }
    }
  }
}

if (import.meta.main) {
  cleanWorktrees();
  deleteMergedBranches();
  if (process.platform === "darwin") {
    resetIdleSimulators();
    deleteStaleDerivedData();
  }
  if (process.platform === "win32") deleteIdleBuilds();
}
