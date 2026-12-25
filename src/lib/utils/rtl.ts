import { LANGUAGE_METADATA } from "@/i18n/languages";

/** Resolve direction from the base language code, defaulting to left-to-right. */
export const getLanguageDirection = (langCode: string): "ltr" | "rtl" => {
  if (!langCode) return "ltr";
  const code = langCode.split("-")[0].toLowerCase();
  return LANGUAGE_METADATA[code]?.direction === "rtl" ? "rtl" : "ltr";
};

/** Keep the document language and direction in sync with the app. */
export const initializeRTL = (langCode: string): void => {
  if (typeof document !== "undefined") {
    document.documentElement.setAttribute(
      "dir",
      getLanguageDirection(langCode),
    );
    document.documentElement.setAttribute("lang", langCode);
  }
};
