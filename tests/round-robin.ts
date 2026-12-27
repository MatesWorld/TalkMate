import type { Reporter } from "@playwright/test/reporter";

// Playwright normally gives each shard a consecutive range. The longest tests
// sit together in the same files, so distribute them across machines.
export default class RoundRobin implements Reporter {
  preprocess: Reporter["preprocess"] = async ({ config, suite, testRun }) => {
    const { shard } = config;
    if (!shard) return;

    testRun.skipSharding();
    suite.allTests().forEach((test, index) => {
      if (index % shard.total !== shard.current - 1) testRun.exclude(test);
    });
  };
}
