import i18n, { type BackendModule } from "i18next";
import { initReactI18next } from "react-i18next";
import { locale } from "@tauri-apps/plugin-os";
import { commands } from "@/bindings";
import english from "./locales/en/translation.json";
import { initializeRTL } from "@/lib/utils/rtl";

// Discover languages without importing their text into either window's startup bundle.
const localeModules = import.meta.glob<{ default: Record<string, unknown> }>([
  "./locales/*/translation.json",
  "!./locales/en/translation.json",
]);

const languageBackend: BackendModule = {
  type: "backend",
  init() {},
  read(language, _namespace, callback) {
    if (language === "en") {
      callback(null, english);
      return;
    }
    const load = localeModules[`./locales/${language}/translation.json`];
    if (!load) {
      callback(new Error(`Unsupported language: ${language}`), false);
      return;
    }
    load().then(
      (module) => callback(null, module.default),
      (error: Error) => callback(error, false),
    );
  },
};

const supportedLanguages = new Map(
  ["en", ...Object.keys(localeModules).map((path) => path.split("/")[2])].map(
    (code) => [code.toLowerCase(), code],
  ),
);

// Check if a language code is supported
export const getSupportedLanguage = (
  langCode: string | null | undefined,
): string | null => {
  if (!langCode) return null;

  const normalized = langCode.toLowerCase().replace(/_/g, "-");
  const subtags = normalized.split("-");
  const language = subtags[0];
  const isHant = subtags.includes("hant");
  const isHans = subtags.includes("hans");
  const isTraditionalRegion = ["tw", "hk", "mo"].some((region) =>
    subtags.includes(region),
  );

  const exact = supportedLanguages.get(normalized);
  if (exact) return exact;
  if (language === "zh" && (isHant || (!isHans && isTraditionalRegion))) {
    return supportedLanguages.get("zh-tw") ?? null;
  }
  // Cantonese uses Traditional Chinese unless explicitly tagged as Hans.
  if (language === "yue")
    return supportedLanguages.get(isHans ? "zh" : "zh-tw") ?? null;
  return supportedLanguages.get(language) ?? null;
};

// Initialize i18n with English as default
// Language will be synced from settings after init
i18n
  .use(languageBackend)
  .use(initReactI18next)
  .init({
    resources: { en: { translation: english } },
    partialBundledLanguages: true,
    load: "currentOnly",
    lng: "en",
    fallbackLng: "en",
    interpolation: {
      escapeValue: false, // React already escapes values
    },
    react: {
      useSuspense: false, // Disable suspense for SSR compatibility
    },
  });

/** Apply a saved language without fetching settings again. */
export const applyLanguage = async (language?: string | null) => {
  const supported = getSupportedLanguage(language || (await locale()));
  if (supported && supported !== i18n.language) {
    await i18n.changeLanguage(supported);
  }
};

// Sync language from app settings
export const syncLanguageFromSettings = async () => {
  try {
    const result = await commands.getAppSettings();
    await applyLanguage(
      result.status === "ok" ? result.data.app_language : null,
    );
  } catch (e) {
    console.warn("Failed to sync language from settings:", e);
  }
};

// Run language sync on init
syncLanguageFromSettings();

// Listen for language changes to update HTML dir and lang attributes
i18n.on("languageChanged", initializeRTL);

export default i18n;
