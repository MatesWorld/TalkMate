import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, utimesSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  idleBuildFolders,
  mergedBranches,
  settledWorktrees,
} from "../clean-settled";

type Thread = { family: string; worktree: string | null; settled: boolean };

function t3With(threads: Thread[]): Database {
  const t3 = new Database(":memory:");
  t3.run(
    "CREATE TABLE orchestration_v2_projection_threads (payload_json TEXT, deleted_at TEXT)",
  );
  for (const { family, worktree, settled } of threads) {
    t3.run("INSERT INTO orchestration_v2_projection_threads VALUES (?, NULL)", [
      JSON.stringify({
        lineage: { rootThreadId: family },
        worktreePath: worktree,
        settledAt: settled ? "2026-12-11T00:00:00Z" : null,
      }),
    ]);
  }
  return t3;
}

const other = { family: "b", worktree: "/other", settled: false };

test("a settled sub-agent's work stays while its main agent is open", () => {
  const t3 = t3With([
    { family: "a", worktree: "/main", settled: false },
    { family: "a", worktree: "/sub", settled: true },
  ]);
  expect(settledWorktrees(t3, "/sub")).toEqual([]);
});

test("a settled main agent waits for its open sub-agents", () => {
  const t3 = t3With([
    { family: "a", worktree: "/main", settled: true },
    { family: "a", worktree: null, settled: false },
  ]);
  expect(settledWorktrees(t3, "/main")).toEqual([]);
});

test("once all have settled, each of their worktrees is cleaned", () => {
  const t3 = t3With([
    { family: "a", worktree: "/main", settled: true },
    { family: "a", worktree: "/main", settled: true },
    { family: "a", worktree: "/sub", settled: true },
    other,
  ]);
  expect(settledWorktrees(t3, "/main")).toEqual(["/main", "/sub"]);
});

test("a worktree T3 does not know is left alone", () => {
  expect(settledWorktrees(t3With([other]), "/unknown")).toEqual([]);
});

test("an open family protects a shared secondary worktree", () => {
  const t3 = t3With([
    { family: "a", worktree: "/main", settled: true },
    { family: "a", worktree: "/shared", settled: true },
    { family: "b", worktree: "/shared", settled: true },
    other,
  ]);
  expect(settledWorktrees(t3, "/main")).toEqual(["/main"]);
  expect(settledWorktrees(t3, "/shared")).toEqual([]);
});

test("an unrelated thread still using the path keeps it", () => {
  const t3 = t3With([
    { family: "a", worktree: "/main", settled: true },
    { family: "a", worktree: "/other", settled: true },
    other,
  ]);
  expect(settledWorktrees(t3, "/main")).toEqual(["/main"]);
});

test("only Cargo build folders that are idle are deleted", async () => {
  const root = mkdtempSync(join(tmpdir(), "clean-settled-"));
  const weekAgo = new Date(Date.now() - 7 * 24 * 60 * 60 * 1000);
  const addFolder = async (name: string, tag: string, builtAt: Date) => {
    const folder = join(root, name);
    mkdirSync(join(folder, "debug"), { recursive: true });
    await Bun.write(join(folder, tag), "# created by cargo.");
    await Bun.write(join(folder, "debug/app"), "");
    for (const file of [tag, "debug/app", "debug"])
      utimesSync(join(folder, file), builtAt, builtAt);
    return folder;
  };
  const idle = await addFolder("idle", "CACHEDIR.TAG", weekAgo);
  const nested = await addFolder("group/idle", "CACHEDIR.TAG", weekAgo);
  await addFolder("in-use", "CACHEDIR.TAG", new Date());
  await addFolder("documents", "notes.txt", weekAgo);

  expect(idleBuildFolders(root).sort()).toEqual([nested, idle].sort());
  rmSync(root, { recursive: true });
});

test("only merged branches with no newer work are deleted", () => {
  const repo = mkdtempSync(join(tmpdir(), "clean-settled-"));
  const git = (...args: string[]) =>
    Bun.spawnSync(
      ["git", "-c", "user.name=t", "-c", "user.email=t@t", ...args],
      { cwd: repo },
    )
      .stdout.toString()
      .trim();
  const commit = () => git("commit", "-q", "--allow-empty", "-m", "work");
  git("init", "-q", "-b", "main");
  commit();
  const headRefOid = git("rev-parse", "HEAD");
  for (const name of ["merged", "unmerged", "in-worktree", "newer-work"])
    git("branch", name);
  git("worktree", "add", "-q", join(repo, "worktree"), "in-worktree");
  git("switch", "-q", "newer-work");
  commit();
  git("switch", "-q", "main");

  const prs = ["merged", "in-worktree", "newer-work", "deleted"].map(
    (headRefName) => ({ headRefName, headRefOid }),
  );
  expect(mergedBranches(repo, prs)).toEqual(["merged"]);
  rmSync(repo, { recursive: true });
});
