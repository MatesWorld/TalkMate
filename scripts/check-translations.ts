import fs from "fs";
import path from "path";
import { fileURLToPath } from "url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));

const LOCALES_DIR = path.join(__dirname, "..", "src", "i18n", "locales");
const REFERENCE_LANG = "en";

type TranslationData = Record<string, unknown>;

function getLanguages(): string[] {
  const entries = fs.readdirSync(LOCALES_DIR, { withFileTypes: true });
  return entries
    .filter((entry) => entry.isDirectory() && entry.name !== REFERENCE_LANG)
    .map((entry) => entry.name)
    .sort();
}

// Colors for terminal output
const colors: Record<string, string> = {
  reset: "\x1b[0m",
  red: "\x1b[31m",
  green: "\x1b[32m",
  yellow: "\x1b[33m",
  blue: "\x1b[34m",
};

function colorize(text: string, color: string): string {
  return `${colors[color]}${text}${colors.reset}`;
}

export function getAllKeyPaths(
  obj: unknown,
  reference?: TranslationData,
  prefix: string[] = [],
): string[][] {
  if (!obj || typeof obj !== "object" || Array.isArray(obj))
    throw new Error("Expected a translation object");
  let paths: string[][] = [];
  for (const [key, value] of Object.entries(obj)) {
    const currentPath = prefix.concat([key]);
    if (typeof value === "string") {
      paths.push(currentPath);
    } else if (
      value &&
      typeof value === "object" &&
      !Array.isArray(value) &&
      !(reference && hasTranslation(reference, currentPath))
    ) {
      paths = paths.concat(getAllKeyPaths(value, reference, currentPath));
    } else {
      throw new Error(`Expected a string at ${currentPath.join(".")}`);
    }
  }
  return paths;
}

function hasKeyPath(obj: TranslationData, keyPath: string[]): boolean {
  let current: unknown = obj;
  for (const key of keyPath) {
    if (
      typeof current !== "object" ||
      current === null ||
      !Object.hasOwn(current, key)
    ) {
      return false;
    }
    current = (current as Record<string, unknown>)[key];
  }
  return typeof current === "string";
}

// A plural form English lacks, such as Polish "few", is not extra.
export function hasTranslation(reference: TranslationData, path: string[]) {
  return (
    hasKeyPath(reference, path) ||
    hasKeyPath(reference, [
      ...path.slice(0, -1),
      path[path.length - 1].replace(/_(zero|two|few|many)$/, "_other"),
    ])
  );
}

function loadTranslationFile(lang: string, reference?: TranslationData) {
  const filePath = path.join(LOCALES_DIR, lang, "translation.json");

  try {
    const content = fs.readFileSync(filePath, "utf8");
    const data = JSON.parse(content) as TranslationData;
    return { data, paths: getAllKeyPaths(data, reference) };
  } catch (error) {
    console.error(colorize(`✗ Error loading ${lang}/translation.json:`, "red"));
    console.error(`  ${(error as Error).message}`);
    return null;
  }
}

function reportKeys(label: string, paths: string[][]) {
  if (!paths.length) return;
  console.log(colorize(`  ${label}:`, "yellow"));
  const limit = 10;
  for (const path of paths.slice(0, limit)) {
    console.log(`    - ${path.join(".")}`);
  }
  if (paths.length > limit) {
    console.log(colorize(`    ... and ${paths.length - limit} more`, "yellow"));
  }
}

function validateTranslations(): void {
  console.log(colorize("\n🌍 Translation Consistency Check\n", "blue"));

  console.log(`Loading reference language: ${REFERENCE_LANG}`);
  const referenceData = loadTranslationFile(REFERENCE_LANG);

  if (!referenceData) {
    console.error(
      colorize(`\n✗ Failed to load reference file (${REFERENCE_LANG})`, "red"),
    );
    process.exit(1);
  }

  const referenceKeyPaths = referenceData.paths;
  console.log(`Reference has ${referenceKeyPaths.length} keys\n`);

  // Missing entries are safe because the app falls back to English. Broken
  // files still fail because the app cannot load them at all.
  let hasFileErrors = false;
  let completeCount = 0;
  const languages = getLanguages();
  console.log(colorize("Results:", "blue"));
  console.log("─".repeat(60));

  for (const lang of languages) {
    const langData = loadTranslationFile(lang, referenceData.data);

    if (!langData) {
      hasFileErrors = true;
      console.log(
        colorize(`✗ ${lang.toUpperCase()}: Translation file is broken`, "red"),
      );
      console.log("");
      continue;
    }

    const missing = referenceKeyPaths.filter(
      (keyPath) => !hasKeyPath(langData.data, keyPath),
    );

    const extra = langData.paths.filter(
      (keyPath) => !hasTranslation(referenceData.data, keyPath),
    );

    if (!missing.length && !extra.length) {
      completeCount++;
      console.log(
        colorize(`✓ ${lang.toUpperCase()}: All keys present`, "green"),
      );
    } else {
      console.log(
        colorize(
          `⚠ ${lang.toUpperCase()}: Translation is incomplete`,
          "yellow",
        ),
      );

      reportKeys(`Missing ${missing.length} keys`, missing);
      reportKeys(`Extra ${extra.length} keys (not in reference)`, extra);
      console.log("");
    }
  }

  console.log("─".repeat(60));
  const totalCount = languages.length;
  if (hasFileErrors) {
    console.log(
      colorize(
        "\n✗ Validation failed: one or more translation files are invalid",
        "red",
      ),
    );
    process.exit(1);
  } else if (completeCount < totalCount) {
    console.log(
      colorize(
        `\n⚠ Check passed with warnings: ${completeCount}/${totalCount} languages are complete`,
        "yellow",
      ),
    );
    console.log("  Missing translations will appear in English.");
    process.exit(0);
  } else {
    console.log(
      colorize(
        `\n✓ All ${totalCount} languages have complete translations!`,
        "green",
      ),
    );
    process.exit(0);
  }
}

if (import.meta.main) validateTranslations();
