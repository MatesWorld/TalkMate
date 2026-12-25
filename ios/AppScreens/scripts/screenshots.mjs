// Screenshots of the web render, for a look at layout, wording and tokens on Linux.
// Run `bun run screenshots` (it exports the web render first). Pictures go to
// artifacts/screenshots, or to the folder given as the first argument.
//
// This is a browser, not an iPhone: it does not prove native stacks, sheets, menus, fonts'
// metrics as iOS draws them, or VoiceOver.
import { readFileSync, existsSync, mkdirSync, readdirSync } from 'node:fs';
import { createServer } from 'node:http';
import { createRequire } from 'node:module';
import { dirname, extname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const site = join(here, '../artifacts/web');
const fontFolder = join(here, '../../Resources/Fonts');
const out = resolve(process.argv[2] ?? join(here, '../artifacts/screenshots'));
// Playwright comes with the repository's own tests; nothing is installed for this.
const { chromium } = createRequire(import.meta.url)('playwright');

if (!existsSync(join(site, 'index.html'))) throw new Error('Run `bun run export:web` first.');

/** What to capture: a surface and, with `route`, the page or sheet opened over its first. */
const views = [
  { name: 'gallery', query: 'surface=gallery', whole: true },
  { name: 'gallery-page', query: 'surface=gallery&route=page' },
  { name: 'gallery-editor', query: 'surface=gallery&route=editor' },
  { name: 'gallery-sheet', query: 'surface=gallery&route=sheet' },
  { name: 'home', query: 'surface=home', whole: true },
  { name: 'home-keyboard-setup', query: 'surface=home&route=keyboardSetup' },
  { name: 'notes', query: 'surface=notes', whole: true },
  { name: 'vocabulary', query: 'surface=vocabulary', whole: true },
  { name: 'vocabulary-editor', query: 'surface=vocabulary&route=editor' },
  { name: 'shortcuts', query: 'surface=shortcuts', whole: true },
  { name: 'shortcuts-editor', query: 'surface=shortcuts&route=editor' },
  { name: 'settings', query: 'surface=settings', whole: true },
  { name: 'settings-setup', query: 'surface=settings&route=setup' },
  { name: 'settings-dictation', query: 'surface=settings&route=dictation' },
  { name: 'settings-cleanup', query: 'surface=settings&route=cleanup', whole: true },
  { name: 'settings-keyboard', query: 'surface=settings&route=keyboard', whole: true },
  { name: 'settings-keyboard-setup', query: 'surface=settings&route=keyboardSetup' },
  { name: 'settings-speech-model', query: 'surface=settings&route=dictation/speechModel', whole: true },
  { name: 'settings-cleanup-model', query: 'surface=settings&route=cleanup/cleanupModel', whole: true },
  { name: 'settings-about', query: 'surface=settings&route=about' },
  { name: 'settings-notices', query: 'surface=settings&route=about/notices' },
  { name: 'settings-api-keys', query: 'surface=settings&route=apiKeys' },
  { name: 'settings-cost', query: 'surface=settings&route=apiKeys/cost' },
  { name: 'settings-devices', query: 'surface=settings&route=devices' },
  { name: 'settings-computer', query: 'surface=settings&route=computer', whole: true },
  { name: 'settings-computer-models', query: 'surface=settings&route=computer/models' },
  { name: 'settings-usage', query: 'surface=settings&route=usage', whole: true },
];
const devices = [
  { name: 'iphone', width: 393, height: 852 },
  { name: 'ipad', width: 820, height: 1180 },
];
const texts = [
  { name: 'default', query: '' },
  { name: 'largest', query: '&text=accessibility5' },
];

const types = {
  '.html': 'text/html',
  '.js': 'text/javascript',
  '.json': 'application/json',
  '.jpg': 'image/jpeg',
  '.png': 'image/png',
};
const server = createServer((request, response) => {
  const path = decodeURIComponent(new URL(request.url, 'http://localhost').pathname);
  const file = join(site, path);
  const found = file.startsWith(site) && existsSync(file) && extname(file) ? file : join(site, 'index.html');
  response.writeHead(200, { 'content-type': types[extname(found)] ?? 'application/octet-stream' });
  response.end(readFileSync(found));
});
await new Promise((done) => server.listen(0, '127.0.0.1', done));
const origin = `http://127.0.0.1:${server.address().port}`;

// The app registers its fonts itself; the browser gets the same files under the same names.
const fonts = readdirSync(fontFolder)
  .filter((file) => file.endsWith('.ttf'))
  .map(
    (file) =>
      `@font-face{font-family:"${file.replace('.ttf', '')}";src:url(data:font/ttf;base64,${readFileSync(join(fontFolder, file)).toString('base64')})}`,
  )
  .join('');

mkdirSync(out, { recursive: true });
// CHROMIUM_PATH names a Chromium to use where Playwright's own download is not installed.
const browser = await chromium.launch(process.env.CHROMIUM_PATH ? { executablePath: process.env.CHROMIUM_PATH } : {});
let count = 0;
try {
  for (const device of devices) {
    for (const scheme of ['light', 'dark']) {
      for (const text of texts) {
        const context = await browser.newContext({
          viewport: { width: device.width, height: device.height },
          deviceScaleFactor: 2,
          colorScheme: scheme,
          reducedMotion: 'reduce',
        });
        for (const view of views) {
          const page = await context.newPage();
          const problems = [];
          page.on('pageerror', (error) => problems.push(String(error)));
          await page.goto(`${origin}/?${view.query}${text.query}`);
          await page.addStyleTag({ content: fonts });
          await page.waitForSelector('[role="heading"], [role="button"]');
          await page.evaluate(() => document.fonts.ready);
          await page.waitForTimeout(400);
          if (view.whole) {
            // The page scrolls inside the window, so the window is made as tall as the page.
            const height = await page.evaluate(() =>
              Math.max(...[...document.querySelectorAll('div')].map((element) => element.scrollHeight)),
            );
            await page.setViewportSize({ width: device.width, height: Math.min(height + 120, 12000) });
            await page.waitForTimeout(200);
          }
          // A screen that threw shows the failure message; its error is what the mock bridge was told.
          const failures = await page.evaluate(() =>
            globalThis.talkmateMock.requests.filter((request) => request.m === 'app.jsError'),
          );
          problems.push(...failures.map((failure) => failure.p.message));
          if (problems.length > 0) throw new Error(`${view.name}: ${problems.join('; ')}`);
          await page.screenshot({ path: join(out, `${view.name}-${device.name}-${scheme}-${text.name}.png`) });
          await page.close();
          count++;
        }
        await context.close();
      }
    }
  }
} finally {
  await browser.close();
  server.close();
}
console.log(`${count} screenshots in ${out}`);
