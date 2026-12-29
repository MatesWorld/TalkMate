// Compare committed sources, including reversions and deletions, without giving GitHub
// access to the release bucket or requiring a Mac to check every merge.
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { appendFileSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';

import { bucketStore, latestScreens } from './ota.mjs';

const root = fileURLToPath(new URL('../../../', import.meta.url));
const repo = 'MatesWorld/TalkMate';
const screens = 'ios/AppScreens/';

// Only the JavaScript bundle and its assets can travel over the air.
// Treat unknown iOS inputs conservatively. The Mac still checks the Expo runtime.
export function delivery(path) {
  if (path.startsWith(screens)) {
    const name = path.slice(screens.length);
    if (/\.(test|spec|web)\.[cm]?[jt]sx?$|\.fixtures\.json$/.test(name)) return;
    if (
      name.startsWith('scripts/') ||
      ['keys/README.md', 'eslint.config.mjs', '.prettierrc.json', 'contract/examples.json'].includes(name)
    )
      return;
    if (name.startsWith('src/') && name.endsWith('.md')) return;
    if (/^(src\/|assets\/|index\.js$|babel\.config\.js$|metro\.config\.js$)/.test(name)) return 'screens';
    return 'native';
  }
  if (/^ios\/Scripts\/(build-|prepare-)/.test(path)) return 'native';
  if (/^ios\/(Scripts\/|TalkMateKeyboardTests\/|[^/]+\.md$|\.gitignore$)/.test(path)) return;
  if (/^ios\/Packages\/[^/]+\/Tests\/|^core\/src\/.*_tests\.rs$/.test(path)) return;
  if (/^(ios\/|core\/(src\/|Cargo\.)|\.cargo\/)/.test(path)) return 'native';
}

export function sources(commit) {
  if (!/^[a-f0-9]{40}$/.test(commit)) throw new Error('Missing or invalid release commit.');
  const git = (...args) => execFileSync('git', args, { cwd: root, encoding: 'utf8' });
  const hashes = { native: createHash('sha256'), screens: createHash('sha256') };
  // Tree entries include the name, file mode and blob ID, independent of local line endings.
  const entries = git('ls-tree', '-rz', commit, '--', 'ios', 'core', '.cargo');
  for (const entry of entries.split('\0')) {
    const kind = delivery(entry.slice(entry.indexOf('\t') + 1));
    if (kind) hashes[kind].update(entry).update('\0');
  }
  // The Swift bridge reads only the model signing key from the desktop configuration.
  const config = JSON.parse(git('show', commit + ':src-tauri/tauri.conf.json'));
  hashes.native.update(config.plugins.updater.pubkey);
  return { native: hashes.native.digest('hex'), screens: hashes.screens.digest('hex') };
}

// Share only build identifiers and content hashes. A release branch need not be public.
export function snapshot({ version, build, commit, preview, production }, read = sources) {
  const bundled = read(commit);
  return {
    version,
    build,
    commit,
    native: bundled.native,
    preview: preview ? read(preview).screens : null,
    production: production ? read(production).screens : bundled.screens,
  };
}

function validate(release) {
  const hash = (value) => typeof value === 'string' && /^[0-9a-f]{64}$/.test(value);
  if (
    !release ||
    !/^\d+\.\d+(\.\d+)?$/.test(release.version) ||
    !/^\d+$/.test(release.build) ||
    !/^[0-9a-f]{40}$/.test(release.commit) ||
    !hash(release.native) ||
    !hash(release.production) ||
    (release.preview !== null && !hash(release.preview))
  )
    throw new Error('Release data is missing or invalid. Run ios/Scripts/publish-screens.sh sync on the signing Mac.');
}

export function recommendation(release, current) {
  validate(release);
  if (release.native !== current.native)
    return ['🔵 New build required', 'Prepare a TestFlight build. It includes the current screens.'];
  if (current.screens === release.production)
    return [
      '🟢 Up to date',
      !release.preview || release.preview === current.screens
        ? 'No screen update needed.'
        : 'Production matches main. The preview differs. Do not promote it.',
    ];
  if (current.screens === release.preview)
    return [
      '🟡 Screen update available',
      'The preview matches main. Test it, then run `ios/Scripts/publish-screens.sh promote` on the signing Mac.',
    ];
  return [
    '🟡 Screen update available',
    'For a screen fix before the next build, run `ios/Scripts/publish-screens.sh publish` on the signing Mac. Otherwise wait for TestFlight.',
  ];
}

function sync() {
  const release = snapshot(latestScreens(bucketStore('talkmate-releases')));
  validate(release);
  const gh = (...args) => execFileSync('gh', [...args, '--repo', repo], { stdio: 'inherit' });
  gh('variable', 'set', 'IOS_SCREEN_RELEASE', '--body', JSON.stringify(release));
  gh('workflow', 'run', 'ios-screens.yml', '--ref', 'main');
}

function report() {
  let release;
  try {
    release = JSON.parse(process.env.IOS_SCREEN_RELEASE || 'null');
  } catch {
    release = null;
  }
  const current = sources(process.env.GITHUB_SHA);
  const [title, action] = recommendation(release, current);
  const summary = [
    '# ' + title,
    '',
    action,
    '',
    `Compared main (${process.env.GITHUB_SHA.slice(0, 7)}) with TestFlight ${release.version} (${release.build}) and its screen updates.`,
    'This check never publishes. The signing Mac verifies compatibility before sending a preview.',
  ].join('\n');
  console.log(summary);
  if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, summary + '\n');
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (process.argv[2] === 'sync') sync();
  else report();
}
