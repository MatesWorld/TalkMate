import { test, expect } from "@playwright/test";

// Exercise Vite's actual lazy imports without starting native audio or loading models.
test("loads only the chosen language, then loads a newly selected language with English fallback", async ({
  page,
}) => {
  const languages = new Set<string>();
  page.on("request", (request) => {
    const language = request
      .url()
      .match(/locales\/([^/]+)\/translation\.json/)?.[1];
    if (language) languages.add(language);
  });
  await page.addInitScript(() => {
    Object.assign(window, {
      __TAURI_INTERNALS__: {
        invoke: async (command: string) =>
          command === "get_app_settings" ? { app_language: "fr" } : null,
      },
    });
  });
  await page.route("**/language-test", (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<html><body><script type="module">
      import i18n from '/src/i18n/index.ts';
      window.testI18n = i18n;
    </script></body></html>`,
    }),
  );
  await page.goto("/language-test");
  await expect(page.locator("html")).toHaveAttribute("lang", "fr");
  expect([...languages].sort()).toEqual(["en", "fr"]);
  const labels = await page.evaluate(() => {
    const i18n = (window as any).testI18n;
    // Exercise fallback without relying on a real translation staying missing.
    i18n.addResource(
      "en",
      "translation",
      "test.onlyEnglish",
      "English fallback",
    );
    return [
      i18n.t("talkmateUi.voiceShortcuts.title"),
      i18n.t("test.onlyEnglish"),
    ];
  });
  expect(labels).toEqual(["Raccourcis", "English fallback"]);
  await page.evaluate(() => (window as any).testI18n.changeLanguage("ar"));
  await expect(page.locator("html")).toHaveAttribute("lang", "ar");
  await expect(page.locator("html")).toHaveAttribute("dir", "rtl");
  expect([...languages].sort()).toEqual(["ar", "en", "fr"]);
});
