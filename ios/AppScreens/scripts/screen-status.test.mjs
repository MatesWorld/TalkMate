import { expect, test } from 'bun:test';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { delivery, recommendation, snapshot } from './screen-status.mjs';

test('the screen bundle can be sent separately from native iOS changes', () => {
  for (const name of ['index.js', 'assets/image.png', 'src/settings/About.tsx', 'src/updates/policy.ts']) {
    expect(delivery('ios/AppScreens/' + name)).toBe('screens');
  }
  for (const name of [
    'ios/AppScreens/contract/bridge.ts',
    'ios/AppScreens/.gitignore',
    'ios/AppScreens/keys/certificate.pem',
    'ios/AppScreens/app.config.js',
    'ios/AppScreens/package.json',
    'ios/AppScreens/bun.lock',
    'ios/TalkMateApp/ScreenHost/Host.swift',
    'ios/Packages/TalkMateScreenContract/Sources/Contract.swift',
    'ios/TalkMateKeyboard/KeyboardViewController.swift',
    'ios/NoteEditor/editor.js',
    'ios/Resources/Notices/Inter-LICENSE.md',
    'ios/Bridge/src/lib.rs',
    'core/src/formatter.rs',
  ])
    expect(delivery(name)).toBe('native');
});

test('desktop, tooling, documentation, web and test changes need no phone update', () => {
  for (const path of [
    'src/App.tsx',
    'src-tauri/src/main.rs',
    'ios/AGENTS.md',
    'ios/Scripts/publish-screens.sh',
    'ios/AppScreens/scripts/ota.mjs',
    'ios/AppScreens/src/nav/Stack.web.tsx',
    'ios/AppScreens/src/ui/README.md',
    'ios/AppScreens/src/updates/policy.test.ts',
    'ios/Packages/TalkMateCore/Tests/Example.swift',
    'ios/TalkMateKeyboardTests/Example.swift',
  ])
    expect(delivery(path)).toBeUndefined();
});

const commit = '1'.repeat(40);
const original = { native: 'a'.repeat(64), screens: 'b'.repeat(64) };
const change = { ...original, screens: 'c'.repeat(64) };
const more = { ...original, screens: 'd'.repeat(64) };
const release = (preview = null, production = null) =>
  snapshot({ version: '1.30', build: '35', commit, preview, production }, (sha) =>
    sha === commit ? original : change,
  );

test('use the delivered contents even after unrelated merges or a revert', () => {
  expect(recommendation(release(), original)[0]).toContain('Up to date');
  expect(recommendation(release(), change)[1]).toContain('publish-screens.sh publish');
  expect(recommendation(release('preview'), change)[1]).toContain('publish-screens.sh promote');
  expect(recommendation(release('preview'), more)[1]).toContain('publish-screens.sh publish');
  expect(recommendation(release('preview'), original)[1]).toContain('Do not promote');
  expect(recommendation(release('preview', 'production'), change)[0]).toContain('Up to date');
  expect(recommendation(release('preview', 'production'), original)[1]).toContain('publish-screens.sh publish');
  expect(recommendation(release('preview'), { ...change, native: 'e'.repeat(64) })[0]).toContain('New build required');
});

test('missing or corrupt comparison data never recommends a release', () => {
  for (const invalid of [null, {}, { ...release(), native: '' }, { ...release(), preview: 'bad' }]) {
    expect(() => recommendation(invalid, original)).toThrow('sync');
  }
});

test('GitHub compares real Git trees, writes a summary and explains how to repair invalid data', () => {
  const work = mkdtempSync(join(tmpdir(), 'screen-summary-'));
  try {
    const head = execFileSync('git', ['rev-parse', 'HEAD'], { encoding: 'utf8' }).trim();
    const summary = join(work, 'summary.md');
    const run = (data) =>
      spawnSync(process.execPath, [join(import.meta.dir, 'screen-status.mjs')], {
        encoding: 'utf8',
        env: { ...process.env, GITHUB_SHA: head, IOS_SCREEN_RELEASE: data, GITHUB_STEP_SUMMARY: summary },
      });
    const baseline = snapshot({ version: '1.30', build: '35', commit: head });
    const result = run(JSON.stringify(baseline));
    expect(result.status, result.stderr).toBe(0);
    expect(readFileSync(summary, 'utf8')).toContain('Up to date');
    for (const data of ['', '{']) {
      const invalid = run(data);
      expect(invalid.status).toBe(1);
      expect(invalid.stderr).toContain('publish-screens.sh sync');
    }
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
}, 30_000);
