import { expect, test } from "@playwright/test";
import { readFileSync } from "node:fs";
import { mockNative, type Native } from "./writeForMe";

const { security } = JSON.parse(
  readFileSync("src-tauri/tauri.conf.json", "utf8"),
).app;
const policy = Object.entries(security.csp)
  .map(([name, sources]) => `${name} ${sources}`)
  .join("; ");

// Vite normally inserts the development preamble inline. Load it from
// the app origin so the production script policy stays in force.
const preamble = `
  import * as RefreshRuntime from '/@react-refresh';
  RefreshRuntime.injectIntoGlobalHook(window);
  window.$RefreshReg$ = () => {};
  window.$RefreshSig$ = () => type => type;
  window.__vite_plugin_react_preamble_installed__ = true;
`;

test("production allows the editor but blocks inline, external and evaluated scripts", async ({
  page,
}) => {
  await mockNative(page, {
    window: "write_editor",
    editor: { request: "A sample request", selection: false, opened: 1 },
  });
  await page.route("**/editor-entry.js", (route) =>
    route.fulfill({
      contentType: "text/javascript",
      body: `${preamble}
      try { new Function('window.ran = true')(); } catch {}
      await import('/src/overlay/write.tsx');
    `,
    }),
  );
  await page.route("https://unapproved.invalid/**", (route) =>
    route.fulfill({
      contentType: "text/javascript",
      body: "window.ran = true",
    }),
  );
  await page.route("**/security-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      headers: { "Content-Security-Policy": policy },
      body: `<div id="root"></div>
      <script>window.ran = true</script>
      <script src="https://unapproved.invalid/script.js"></script>
      <script src="data:text/javascript,window.ran=true"></script>
      <script type="module" src="/editor-entry.js"></script>`,
    }),
  );
  await page.goto("/security-test");
  await expect(page.getByRole("textbox")).toHaveValue("A sample request");
  expect(await page.evaluate(() => "ran" in window)).toBe(false);
  expect(security.assetProtocol?.enable).toBeFalsy();
});

test(
  "the bar toast keeps its layout with Tauri's style nonces",
  { tag: "@webkit" },
  async ({ page }) => {
    await mockNative(page, { window: "bar_toast" });
    // Tauri adds a nonce to each inline style and expands each token in
    // the HTML separately. Browsers then ignore unsafe-inline for styles.
    const nonces: string[] = [];
    const html = readFileSync("src/overlay/toast.html", "utf8")
      .replaceAll("<style>", '<style nonce="__TAURI_STYLE_NONCE__">')
      .replaceAll("__TAURI_STYLE_NONCE__", () => {
        const nonce = `test${nonces.length}`;
        nonces.push(`'nonce-${nonce}'`);
        return nonce;
      })
      .replace("/src/overlay/toast.tsx", "/toast-entry.js");
    await page.route("**/toast-entry.js", (route) =>
      route.fulfill({
        contentType: "text/javascript",
        body: `${preamble} await import('/src/overlay/toast.tsx');`,
      }),
    );
    await page.route("**/bar-toast", (route) =>
      route.fulfill({
        contentType: "text/html",
        headers: {
          "Content-Security-Policy": policy.replace(
            "style-src",
            `style-src ${nonces.join(" ")}`,
          ),
        },
        body: html,
      }),
    );
    await page.goto("/bar-toast");
    const region = page.locator(".toasts");
    await region.waitFor({ state: "attached" });
    await page.evaluate(() =>
      ((window as any).native as Native).emit("save-to-notes-failed", null),
    );
    await expect(region.getByText("Couldn't save")).toBeVisible();
    await expect(region).toHaveCSS("position", "fixed");
    await expect(region).toHaveCSS("display", "flex");
    await expect(region).toHaveCSS("bottom", "0px");
    await expect(region).toHaveCSS("right", "0px");
  },
);

test("Write for me displays provider output literally", async ({ page }) => {
  const text =
    '<img src=x onerror="window.ran=1"><script>window.ran=1</script>';
  await mockNative(page, {
    window: "recording_overlay",
    card: {
      kind: "result",
      text,
      request: "Write this",
      action: "copy",
      answer: false,
    },
  });
  await page.goto("/src/overlay/index.html");
  await expect(page.getByText(text, { exact: true })).toBeVisible();
  await expect(page.locator(".wr-card img, .wr-card script")).toHaveCount(0);
  expect(await page.evaluate(() => "ran" in window)).toBe(false);
});
