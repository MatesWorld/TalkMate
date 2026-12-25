// Builds the note editor into one self-contained page the app bundles: Resources/NoteEditor/index.html.
const built = await Bun.build({ entrypoints: [`${import.meta.dir}/editor.js`], minify: true, target: "browser" });
if (!built.success) throw new AggregateError(built.logs, "The note editor did not build.");
// "</script" inside the code would end the page's script early.
const script = (await built.outputs[0].text()).replaceAll("</script", "<\\/script");
const style = await Bun.file(`${import.meta.dir}/editor.css`).text();
await Bun.write(
  `${import.meta.dir}/../Resources/NoteEditor/index.html`,
  `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
<style>
${style}</style>
</head>
<body>
<div id="note"></div>
<script>${script}</script>
</body>
</html>
`,
);

// The licenses of everything built into the page, for the app's Acknowledgements. Packages that
// share a license text are listed together.
import { readdirSync, existsSync } from "node:fs";
const modules = `${import.meta.dir}/node_modules`;
const packages = readdirSync(modules)
  .filter((name) => !name.startsWith("."))
  .flatMap((name) => (name.startsWith("@") ? readdirSync(`${modules}/${name}`).map((child) => `${name}/${child}`) : [name]));
const byLicense = new Map();
for (const name of packages.sort()) {
  const file = ["LICENSE", "LICENSE.md", "LICENSE.txt"].map((file) => `${modules}/${name}/${file}`).find(existsSync);
  if (!file) throw new Error(`${name} has no license file.`);
  const text = (await Bun.file(file).text()).trim();
  byLicense.set(text, [...(byLicense.get(text) ?? []), name]);
}
await Bun.write(
  `${import.meta.dir}/../Resources/Notices/NoteEditor-LICENSES.txt`,
  [...byLicense].map(([text, names]) => `${names.join(", ")}\n\n${text}\n`).join("\n----------\n\n"),
);
