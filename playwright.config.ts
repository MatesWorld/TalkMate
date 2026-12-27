import { defineConfig, devices } from "@playwright/test";

// Not 1420: that's `tauri dev`'s server, and sharing it with a running app
// made tests fail. A port of their own gets a fresh server.
const port = Number(process.env.TALKMATE_TEST_PORT ?? 1430);
const baseURL = `http://localhost:${port}`;

export default defineConfig({
  testDir: "./tests",
  fullyParallel: true,
  forbidOnly: !!process.env.CI,
  // No retries: a test that passes only on a second try has a bug to find.
  retries: 0,
  // One worker per core on the standard private-repository Linux runner.
  workers: process.env.CI ? 2 : undefined,
  // Keep test names in the job log even if the job ends before the HTML report.
  reporter: process.env.CI
    ? [
        ["./tests/round-robin.ts"],
        ["list", { printFailuresInline: true }],
        ["html", { open: "never" }],
      ]
    : "html",
  use: {
    baseURL,
    trace: "retain-on-failure",
  },
  projects: [
    {
      name: "chromium",
      use: { ...devices["Desktop Chrome"] },
    },
    {
      name: "webkit",
      // The Mac app runs in WebKit. Only tests tagged @webkit run again here:
      // the ones whose result can differ between engines (layout, focus,
      // pointer and drag, animation, text editing). The rest run once, in Chromium.
      grep: /@webkit/,
      use: { ...devices["Desktop Safari"] },
    },
  ],
  webServer: {
    command: `bun x vite dev --port ${port}`,
    url: baseURL,
    reuseExistingServer: !process.env.CI,
    timeout: 30000,
  },
});
