import { test, expect, type Page } from "@playwright/test";

/** Mounts the Indicator row with the orb selected. */
async function mountIndicator(page: Page) {
  await page.addInitScript(() => {
    const calls: [string, unknown][] = [];
    Object.assign(window, {
      indicatorTest: { calls },
      __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
      __TAURI_INTERNALS__: {
        transformCallback: () => 0,
        invoke: async (command: string, args: unknown) => {
          calls.push([command, args]);
          return null;
        },
      },
    });
  });
  await page.route("**/indicator-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html><body><div id="root"></div><script type="module">
      import * as RefreshRuntime from '/@react-refresh';
      RefreshRuntime.injectIntoGlobalHook(window);
      window.$RefreshReg$ = () => {};
      window.$RefreshSig$ = () => type => type;
      window.__vite_plugin_react_preamble_installed__ = true;
      const { default: React } = await import('/node_modules/.vite/deps/react.js');
      const { default: ReactDOM } = await import('/node_modules/.vite/deps/react-dom_client.js');
      await import('/src/App.css');
      await import('/src/i18n/index.ts');
      const { useSettingsStore } = await import('/src/stores/settingsStore.ts');
      useSettingsStore.setState({ isLoading: false, settings: { app_language: 'en', overlay_style: 'minimal', dictation_indicator: 'orb' } });
      const { SettingsGroup } = await import('/src/components/ui/SettingsGroup.tsx');
      const { DictationIndicatorRow } = await import('/src/components/settings/DictationIndicatorRow.tsx');
      ReactDOM.createRoot(document.getElementById('root')).render(React.createElement('div', { style: { width: 600, padding: 24 } }, React.createElement(SettingsGroup, null, React.createElement(DictationIndicatorRow))));
    </script></body></html>`,
    }),
  );
  await page.goto("/indicator-test");
}

test("the Indicator row shows both looks and saves the one picked", async ({
  page,
}) => {
  await mountIndicator(page);
  const orb = page.getByRole("radio", { name: "Orb" });
  const capsule = page.getByRole("radio", { name: "Capsule" });
  await expect(orb).toBeChecked();
  await expect(orb.locator("[data-dictation-orb]")).toBeVisible();
  await expect(capsule.locator("[data-audio-waveform]")).toBeVisible();
  await capsule.click();
  await expect(capsule).toBeChecked();
  await expect(orb).not.toBeChecked();
  const calls: [string, unknown][] = await page.evaluate(
    () => (window as any).indicatorTest.calls,
  );
  expect(calls).toContainEqual([
    "change_dictation_indicator_setting",
    { indicator: "capsule" },
  ]);
});
