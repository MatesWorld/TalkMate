import {
  copyFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { cacheRoot, digest, exclusive, id, root, run } from "./shared";

// Reuse installed packages across checkouts without linking node_modules into
// any checkout. A normal bun install or clean in one thread cannot change the others.
export async function webServer(label: string, checkModels: boolean) {
  const manifests = ["package.json", "bun.lock"];
  // Version bumps and script-only changes don't require another installation.
  const { version, scripts, ...dependencies } = JSON.parse(
    readFileSync(join(root, "package.json"), "utf8"),
  );
  const hash = digest(
    JSON.stringify(dependencies) +
      "\0" +
      readFileSync(join(root, "bun.lock"), "utf8"),
  );
  const packages = join(cacheRoot(), "web", hash);
  const ready = join(packages, "installed");
  const modules = join(packages, "node_modules");
  const vite = join(modules, "vite/dist/node/index.js");
  await exclusive(packages + ".sqlite", async () => {
    if (existsSync(ready) && existsSync(vite)) return;
    mkdirSync(packages, { recursive: true });
    for (const file of manifests)
      copyFileSync(join(root, file), join(packages, file));
    await run(
      ["bun", "install", "--frozen-lockfile", "--ignore-scripts"],
      packages,
    );
    writeFileSync(ready, hash);
  });
  const view = join(packages, id);
  mkdirSync(view, { recursive: true });
  const src = join(root, "src");
  if (!existsSync(join(view, "src")))
    symlinkSync(
      src,
      join(view, "src"),
      process.platform === "win32" ? "junction" : "dir",
    );
  mkdirSync(join(view, "src-tauri", "resources"), { recursive: true });
  for (const file of [
    "index.html",
    "vite.config.ts",
    "tsconfig.json",
    "tsconfig.node.json",
    "LICENSE",
    "src-tauri/resources/third-party-licenses.txt",
  ])
    copyFileSync(join(root, file), join(view, file));
  const { createServer }: typeof import("vite") = await import(
    pathToFileURL(vite).href
  );
  const server = await createServer({
    root: view,
    envDir: root,
    cacheDir: join(view, "node_modules", ".vite"),
    resolve: { preserveSymlinks: true },
    define: {
      "import.meta.env.VITE_TALKMATE_DEV_LABEL": JSON.stringify(
        `Dev · ${label}`,
      ),
      "import.meta.env.VITE_TALKMATE_DEV_CHECK_MODELS": checkModels,
    },
    server: {
      host: "127.0.0.1",
      port: 1420 + (parseInt(id.slice(0, 4), 16) % 8000),
      strictPort: false,
      fs: { allow: [view, src, modules] },
      warmup: { clientFiles: ["./src/main.tsx", "./src/App.tsx"] },
    },
  });
  await server.listen();
  const address = server.httpServer?.address();
  if (!address || typeof address === "string")
    throw new Error("No local development server.");
  return {
    port: address.port,
    close: () => Promise.race([server.close(), Bun.sleep(1500)]),
  };
}
