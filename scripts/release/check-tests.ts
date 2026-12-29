// Reuse main's tests before building a preview. A green workflow alone can
// mean all the platform jobs were skipped, e.g. on an unlabelled PR.
import { execFileSync } from "node:child_process";

const repo = "MatesWorld/TalkMate";
const targets = {
  desktop: { workflow: "test.yml", jobs: ["rust-tests", "rust-tests-windows"] },
  ios: { workflow: "ios.yml", jobs: ["check"] },
};

type Run = {
  id: number;
  head_sha: string;
  head_branch: string;
  head_repository: { full_name: string } | null;
  event: string;
  conclusion: string | null;
};
type Job = { name: string; conclusion: string | null };

function github(path: string) {
  return JSON.parse(
    execFileSync("gh", ["api", `repos/${repo}/actions/${path}`], {
      encoding: "utf8",
    }),
  );
}

export function checkTests(
  platform: keyof typeof targets,
  commit: string,
  api = github,
) {
  if (!Object.hasOwn(targets, platform) || !/^[a-f0-9]{40}$/.test(commit))
    throw new Error("Expected desktop or ios and the full commit hash.");
  const { workflow, jobs } = targets[platform];
  const { workflow_runs: runs }: { workflow_runs: Run[] } = api(
    `workflows/${workflow}/runs?branch=main&head_sha=${commit}`,
  );
  const run = runs.find(
    (r) =>
      r.head_repository?.full_name === repo &&
      r.head_branch === "main" &&
      r.head_sha === commit &&
      ["push", "workflow_dispatch", "schedule"].includes(r.event),
  );
  if (!run)
    throw new Error(
      `No tests for ${commit}. Run ${workflow} on main before starting the preview.`,
    );
  const url = `https://github.com/${repo}/actions/runs/${run.id}`;
  if (run.conclusion !== "success")
    throw new Error(`Tests ${run.conclusion ?? "still pending"}. See ${url}`);
  const result: { jobs: Job[] } = api(`runs/${run.id}/jobs`);
  for (const name of jobs)
    if (!result.jobs.some((j) => j.name === name && j.conclusion === "success"))
      throw new Error(`${name} did not pass. See ${url}`);
  return url;
}

if (import.meta.main) {
  try {
    const [, , platform, sha] = process.argv;
    console.log(
      "Tests passed",
      checkTests(platform as keyof typeof targets, sha),
    );
  } catch (error) {
    console.error(error instanceof Error ? error.message : error);
    process.exitCode = 1;
  }
}
