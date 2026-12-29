import fs from "fs";
import path from "path";
import { fileURLToPath } from "url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));

// Configuration
const LOCALES_DIR = path.join(__dirname, "..", "src", "i18n", "locales");
const REFERENCE_LANG = "en";

type TranslationData = Record<string, unknown>;

interface ValidationResult {
  loaded: boolean;
  complete: boolean;
  missing: string[][];
  extra: string[][];
}

function getLanguages(): string[] {
  const entries = fs.readdirSync(LOCALES_DIR, { withFileTypes: true });
  return entries
    .filter((entry) => entry.isDirectory() && entry.name !== REFERENCE_LANG)
    .map((entry) => entry.name)
    .sort();
}

const LANGUAGES = getLanguages();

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

function validateTranslations(): void {
  console.log(colorize("\n🌍 Translation Consistency Check\n", "blue"));

  // Load reference file
  console.log(`Loading reference language: ${REFERENCE_LANG}`);
  const referenceData = loadTranslationFile(REFERENCE_LANG);

  if (!referenceData) {
    console.error(
      colorize(`\n✗ Failed to load reference file (${REFERENCE_LANG})`, "red"),
    );
    process.exit(1);
  }

  // Get all key paths from reference
  const referenceKeyPaths = referenceData.paths;
  console.log(`Reference has ${referenceKeyPaths.length} keys\n`);

  // Missing entries are safe because the app falls back to English. Broken
  // files still fail because the app cannot load them at all.
  let hasFileErrors = false;
  let hasIncompleteTranslations = false;
  const results: Record<string, ValidationResult> = {};

  // Validate each language
  for (const lang of LANGUAGES) {
    const langData = loadTranslationFile(lang, referenceData.data);

    if (!langData) {
      hasFileErrors = true;
      results[lang] = {
        loaded: false,
        complete: false,
        missing: [],
        extra: [],
      };
      continue;
    }

    // Find missing keys
    const missing = referenceKeyPaths.filter(
      (keyPath) => !hasKeyPath(langData.data, keyPath),
    );

    // Find extra keys (keys in language but not in reference)
    const extra = langData.paths.filter(
      (keyPath) => !hasTranslation(referenceData.data, keyPath),
    );

    results[lang] = {
      loaded: true,
      complete: missing.length === 0 && extra.length === 0,
      missing,
      extra,
    };

    if (missing.length > 0 || extra.length > 0) {
      hasIncompleteTranslations = true;
    }
  }

  // Print results
  console.log(colorize("Results:", "blue"));
  console.log("─".repeat(60));

  for (const lang of LANGUAGES) {
    const result = results[lang];

    if (!result.loaded) {
      console.log(
        colorize(`✗ ${lang.toUpperCase()}: Translation file is broken`, "red"),
      );
      console.log("");
    } else if (result.complete) {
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

      if (result.missing.length > 0) {
        console.log(
          colorize(`  Missing ${result.missing.length} keys:`, "yellow"),
        );
        result.missing.slice(0, 10).forEach((keyPath) => {
          console.log(`    - ${keyPath.join(".")}`);
        });
        if (result.missing.length > 10) {
          console.log(
            colorize(
              `    ... and ${result.missing.length - 10} more`,
              "yellow",
            ),
          );
        }
      }

      if (result.extra.length > 0) {
        console.log(
          colorize(
            `  Extra ${result.extra.length} keys (not in reference):`,
            "yellow",
          ),
        );
        result.extra.slice(0, 10).forEach((keyPath) => {
          console.log(`    - ${keyPath.join(".")}`);
        });
        if (result.extra.length > 10) {
          console.log(
            colorize(`    ... and ${result.extra.length - 10} more`, "yellow"),
          );
        }
      }

      console.log("");
    }
  }

  console.log("─".repeat(60));

  // Summary
  const completeCount = Object.values(results).filter(
    (result) => result.complete,
  ).length;
  const totalCount = LANGUAGES.length;

  if (hasFileErrors) {
    console.log(
      colorize(
        "\n✗ Validation failed: one or more translation files are invalid",
        "red",
      ),
    );
    process.exit(1);
  } else if (hasIncompleteTranslations) {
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

// Run validation
if (import.meta.main) validateTranslations();
