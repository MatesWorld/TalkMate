// Repo rules a machine can check. Each one used to be a sentence in AGENTS.md.
// Run with `bun run check:rules`; code quality CI runs it on every PR.
import fs from "fs";
import path from "path";
import { fileURLToPath } from "url";

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), "..");
const read = (file: string) => fs.readFileSync(path.join(root, file), "utf8");
const exists = (file: string) => fs.existsSync(path.join(root, file));

const failures: string[] = [];
const fail = (rule: string, detail: string) =>
  failures.push(`${rule}: ${detail}`);

/** Every release is a plain version, never `-beta` or similar. */
function checkDesktopVersion() {
  const versions = {
    "package.json": JSON.parse(read("package.json")).version as string,
    "src-tauri/tauri.conf.json": JSON.parse(read("src-tauri/tauri.conf.json"))
      .version as string,
    "src-tauri/Cargo.toml": read("src-tauri/Cargo.toml").match(
      /^version\s*=\s*"([^"]+)"/m,
    )?.[1],
  };
  for (const [file, version] of Object.entries(versions)) {
    if (!version || !/^\d+\.\d+\.\d+$/.test(version))
      fail("plain-version", `${file} has "${version}", want X.Y.Z`);
  }
  if (new Set(Object.values(versions)).size > 1)
    fail("one-version", `desktop versions differ: ${JSON.stringify(versions)}`);
}

/** The iOS app and its keyboard carry the same plain version and build. */
function checkIosVersion() {
  const plistValue = (file: string, key: string) =>
    read(file).match(
      new RegExp(`<key>${key}</key>\\s*<string>([^<]*)</string>`),
    )?.[1];
  const files = [
    "ios/Configuration/App-Info.plist",
    "ios/Configuration/Keyboard-Info.plist",
  ];
  const pairs = files.map((file) => ({
    version: plistValue(file, "CFBundleShortVersionString"),
    build: plistValue(file, "CFBundleVersion"),
  }));
  for (const [index, { version, build }] of pairs.entries()) {
    if (!version || !/^\d+\.\d+(\.\d+)?$/.test(version))
      fail("ios-plain-version", `${files[index]} has version "${version}"`);
    if (!build || !/^\d+$/.test(build))
      fail("ios-plain-version", `${files[index]} has build "${build}"`);
  }
  if (
    pairs[0].version !== pairs[1].version ||
    pairs[0].build !== pairs[1].build
  )
    fail(
      "ios-one-version",
      `the app and keyboard differ: ${JSON.stringify(pairs)}`,
    );
}

/** The UI SDK is in beta, so its version is pinned exactly. */
function checkUiSdkPinned() {
  const { dependencies } = JSON.parse(read("package.json")) as {
    dependencies: Record<string, string>;
  };
  for (const [name, version] of Object.entries(dependencies)) {
    if (
      name.startsWith("@ui-sdk/") &&
      !/^\d+\.\d+\.\d+(-[\w.-]+)?(\+[\w.-]+)?$/.test(version)
    )
      fail("ui-sdk-pinned", `${name} is "${version}", want an exact version`);
  }
}

/** A release shows the setup modal or a What's New tour, never both: the two
 * modals would stack. */
function checkSetupModalOrTour() {
  const source = read("src/components/update-setup/UpdateSetupGate.tsx");
  const list = source.match(
    /UPDATE_SETUP_VERSIONS: readonly string\[\] = \[([^\]]*)\]/,
  );
  const tours = read("src/components/whats-new/tours.tsx").match(
    /export const TOURS: Tours = \{([\s\S]*?)\n\};/,
  );
  if (!list || !tours) {
    fail("setup-or-tour", "cannot find UPDATE_SETUP_VERSIONS or TOURS");
    return;
  }
  const toured = new Set(
    [...tours[1].matchAll(/^\s*["']?(\d+\.\d+\.\d+)["']?\s*:/gm)].map(
      (match) => match[1],
    ),
  );
  for (const match of list[1].matchAll(/["']([^"']+)["']/g)) {
    if (toured.has(match[1]))
      fail("setup-or-tour", `${match[1]} has both the setup modal and a tour`);
  }
}

/** What the user reads never uses a name the glossary lists under _Avoid_. */
function checkGlossaryNames() {
  const parseAvoid = (content: string) =>
    [...content.matchAll(/^_Avoid_: (.*)$/gm)]
      .flatMap((match) => match[1].split(","))
      .map((term) => term.replace(/\(.*?\)/g, "").trim())
      .filter(Boolean);

  if (exists("GLOSSARY.md")) {
    const rootGlossary = read("GLOSSARY.md");
    const desktopAvoided = parseAvoid(rootGlossary);
    const visit = (value: unknown, key: string) => {
      if (typeof value === "string") {
        for (const term of desktopAvoided) {
          if (new RegExp(`\\b${term}\\b`, "i").test(value))
            fail("glossary-name", `"${term}" in ${key}: ${value}`);
        }
      } else if (value && typeof value === "object") {
        for (const [child, inner] of Object.entries(value))
          visit(inner, `${key}.${child}`);
      }
    };
    visit(JSON.parse(read("src/i18n/locales/en/translation.json")), "en");

    // Check user-facing iOS screen literals against shared + iOS _Avoid_ terms,
    // respecting terms explicitly approved as headings in ios/GLOSSARY.md.
    if (exists("ios/GLOSSARY.md") && exists("ios/AppScreens/src/screens")) {
      const iosGlossary = read("ios/GLOSSARY.md");
      const sharedSection = rootGlossary.split(/^## Desktop\b/m)[0] ?? "";
      const iosApproved = new Set(
        [...iosGlossary.matchAll(/^\*\*([^*]+)\*\*:/gm)].map((m) =>
          m[1].toLowerCase(),
        ),
      );
      const iosUserAvoided = [
        ...parseAvoid(sharedSection),
        ...parseAvoid(iosGlossary.split(/^## Internal terms\b/m)[0] ?? ""),
      ].filter(
        (term) =>
          !iosApproved.has(term.toLowerCase()) &&
          // Single generic English words appear legitimately in code/sentences
          // (e.g. "host", "server", "More"); only enforce multi-word or exact
          // rejected product terms in raw TSX/TS literals.
          (term.includes(" ") ||
            term.includes("-") ||
            /^[A-Z]{2,}$/.test(term)),
      );
      const walkIos = (dir: string) => {
        for (const entry of fs.readdirSync(path.join(root, dir), {
          withFileTypes: true,
        })) {
          const file = `${dir}/${entry.name}`;
          if (entry.isDirectory()) walkIos(file);
          else if (
            /\.(ts|tsx)$/.test(file) &&
            !/\.test\.(ts|tsx)$/.test(file)
          ) {
            const source = read(file);
            for (const lit of source.matchAll(
              /(?:'([^'\\\n]{3,})'|"([^"\\\n]{3,})")/g,
            )) {
              const text = lit[1] ?? lit[2] ?? "";
              for (const term of iosUserAvoided) {
                // Skip exact lowercase kebab-case wire IDs (e.g. 'semi-casual').
                if (term.includes("-") && text === term.toLowerCase()) continue;
                if (new RegExp(`\\b${term}\\b`, "i").test(text))
                  fail("ios-glossary-name", `"${term}" in ${file}: "${text}"`);
              }
            }
          }
        }
      };
      walkIos("ios/AppScreens/src/screens");
    }
  }
}

/** A path named in an agent doc exists, so the docs cannot go stale. */
function checkDocPaths() {
  const docs = [
    "AGENTS.md",
    "ios/AGENTS.md",
    "DESIGN.md",
    "GLOSSARY.md",
    "ios/GLOSSARY.md",
  ].filter(exists);
  if (exists(".agents/skills")) {
    for (const entry of fs.readdirSync(path.join(root, ".agents/skills"), {
      withFileTypes: true,
    })) {
      const skill = `.agents/skills/${entry.name}/SKILL.md`;
      if (entry.isDirectory() && exists(skill)) docs.push(skill);
    }
  }
  const tops = fs.readdirSync(root);
  for (const doc of docs) {
    for (const match of read(doc).matchAll(/`([^`\s]+)`/g)) {
      const cited = match[1];
      const top = cited.split("/")[0];
      if (!cited.includes("/") && !/\.(md|sh|ts|json)$/.test(cited)) continue;
      if (!tops.includes(top)) continue;
      if (!exists(cited))
        fail("doc-path", `${doc} names ${cited}, which is gone`);
    }
  }
}

/** No new hard-coded text sizes: use a text style from src/styles/tailwind-theme.css.
 * The count only goes down, as old ones are replaced. */
function checkTextSizes() {
  const allowed = 24;
  let found = 0;
  const walk = (dir: string) => {
    for (const entry of fs.readdirSync(path.join(root, dir), {
      withFileTypes: true,
    })) {
      const file = `${dir}/${entry.name}`;
      if (entry.isDirectory()) walk(file);
      else if (file.endsWith(".tsx"))
        found += read(file).match(/\btext-\[[0-9.]+px\]/g)?.length ?? 0;
    }
  };
  walk("src");
  if (found > allowed)
    fail(
      "text-size",
      `${found} hard-coded text sizes (text-[Npx]) in src, at most ${allowed}. Use a text style such as text-caption.`,
    );
  if (found < allowed)
    fail("text-size", `only ${found} left: lower \`allowed\` to ${found}`);
}

checkDesktopVersion();
checkIosVersion();
checkUiSdkPinned();
checkSetupModalOrTour();
checkGlossaryNames();
checkDocPaths();
checkTextSizes();

if (failures.length > 0) {
  console.error(failures.map((line) => `✗ ${line}`).join("\n"));
  process.exit(1);
}
console.log("Repo rules hold.");
