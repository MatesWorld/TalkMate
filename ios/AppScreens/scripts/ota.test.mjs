// Publishing screen updates, with folders in place of the bucket and throwaway keys.
import { afterAll, expect, test } from 'bun:test';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import {
  checkRelease,
  folderStore,
  isSignedBy,
  latestScreens,
  MANIFEST_URL,
  openKey,
  promote,
  publish,
  PublishError,
  register,
  rollback,
  sealKey,
  status,
} from './ota.mjs';
import { createPrivateKey, X509Certificate } from 'node:crypto';
import appConfig from '../app.config.js';

const RUNTIME = 'a'.repeat(40);
const work = mkdtempSync(join(tmpdir(), 'ota-test-'));
afterAll(() => rmSync(work, { recursive: true, force: true }));
const ota = join(import.meta.dir, 'ota.mjs');
const publishScreens = join(import.meta.dir, '..', '..', 'Scripts', 'publish-screens.sh');

/** A throwaway signing pair. */
function pair(name) {
  const at = join(work, name);
  mkdirSync(at);
  execFileSync(
    'openssl',
    // prettier-ignore
    ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-subj', `/CN=${name}`,
      '-keyout', join(at, 'key.pem'), '-out', join(at, 'certificate.pem')],
    { stdio: 'ignore' },
  );
  return {
    key: readFileSync(join(at, 'key.pem')),
    keyPath: join(at, 'key.pem'),
    certificate: join(at, 'certificate.pem'),
  };
}
const ours = pair('ours');
const theirs = pair('theirs');
const publicKey = new X509Certificate(readFileSync(ours.certificate)).publicKey;

let exports = 0;
/** An export as `expo export --platform ios` lays it out. */
function exported(label) {
  const at = join(work, `export-${exports++}`);
  mkdirSync(join(at, 'assets'), { recursive: true });
  mkdirSync(join(at, '_expo'));
  writeFileSync(join(at, '_expo', 'main.hbc'), `bundle ${label}`);
  writeFileSync(join(at, 'assets', '0f3a'), 'a picture');
  writeFileSync(
    join(at, 'metadata.json'),
    JSON.stringify({
      fileMetadata: { ios: { bundle: '_expo/main.hbc', assets: [{ path: 'assets/0f3a', ext: 'png' }] } },
    }),
  );
  return at;
}

let stores = 0;
/** A fresh store that notes the order of what is written, with one released app in it. */
function store({ released = true } = {}) {
  const folder = join(work, `store-${stores++}`);
  const inner = folderStore(folder);
  const written = [];
  const recording = { ...inner, put: (key, ...rest) => (written.push(key), inner.put(key, ...rest)) };
  if (released) register(inner, { runtime: RUNTIME, version: '1.31', build: '45', commit: 'c0ffee' });
  const read = (key) => JSON.parse(readFileSync(join(folder, key), 'utf8'));
  return {
    folder,
    store: recording,
    written,
    read,
    pointer: (channel) => read(`screens/pointers/${channel}/ios/${RUNTIME}.json`),
  };
}
const send = (to, label = 'one', signer = ours) =>
  publish(to, {
    exported: exported(label),
    runtime: RUNTIME,
    commit: 'c0ffee',
    key: signer.key,
    certificate: ours.certificate,
  });
const yes = async () => {};
const no = async () => {
  throw new PublishError('Not confirmed.');
};

test('the status follows preview, promotion, a newer build sharing the runtime, and rollback', async () => {
  const { store: to } = store({ released: false });
  expect(() => latestScreens(to)).toThrow('No TestFlight build');
  const build = (commit, embeddedAt) => register(to, { runtime: RUNTIME, version: '1.30', build: '35', commit, embeddedAt });
  const options = { runtime: RUNTIME, key: ours.key, certificate: ours.certificate, confirm: yes };
  const cached = new Date(Date.now() - 60_000).toISOString();
  build('first', cached);
  expect(latestScreens(to)).toMatchObject({ commit: 'first', preview: null, production: null });
  send(to);
  expect(latestScreens(to)).toMatchObject({ preview: 'c0ffee', production: null });
  await promote(to, options);
  expect(latestScreens(to)).toMatchObject({ preview: 'c0ffee', production: 'c0ffee' });
  // A later upload can still contain the original cached framework.
  build('reused', cached);
  expect(latestScreens(to)).toMatchObject({ commit: 'reused', preview: 'c0ffee', production: 'c0ffee' });
  build('next', new Date().toISOString());
  expect(latestScreens(to)).toMatchObject({ commit: 'next', preview: null, production: null });
  build('legacy');
  expect(latestScreens(to)).toMatchObject({ commit: 'legacy', preview: null, production: null });
  build('reused', cached);
  send(to, 'second');
  expect(latestScreens(to).preview).toBe('c0ffee');
  await rollback(to, options);
  expect(latestScreens(to)).toMatchObject({ preview: null, production: null });
});

test('a missing preview record cannot be reported as up to date', () => {
  const { store: to, folder } = store();
  const { id } = send(to);
  rmSync(join(folder, 'screens/updates', id + '.json'));
  expect(() => latestScreens(to)).toThrow('Missing preview screen update record');
});

test('a sealed key opens only with its passphrase', () => {
  const sealed = sealKey(ours.key, 'correct horse battery');
  expect(sealed).not.toContain('PRIVATE KEY');
  expect(openKey(sealed, 'correct horse battery').export({ type: 'pkcs8', format: 'pem' })).toBe(
    createPrivateKey(ours.key).export({ type: 'pkcs8', format: 'pem' }),
  );
  expect(() => openKey(sealed, 'correct horse batterx')).toThrow('Wrong passphrase');
  expect(() => openKey(ours.key.toString(), 'x')).toThrow('not a sealed signing key');
  expect(() => openKey('{"talkmateSealedKey":1,"kdf":"scrypt"}', 'x')).toThrow('not a sealed signing key');
  expect(() => sealKey('not a key', 'correct horse battery')).toThrow();
});

test('publish refuses a runtime no released app has, and says which releases exist', () => {
  const { store: to, written } = store();
  written.length = 0;
  const attempt = () =>
    publish(to, {
      exported: exported('x'),
      runtime: 'b'.repeat(40),
      commit: 'c0ffee',
      key: ours.key,
      certificate: ours.certificate,
    });
  expect(attempt).toThrow(`1.31 (45) is commit c0ffee, runtime ${RUNTIME}`);
  expect(() =>
    publish(to, {
      exported: exported('x'),
      runtime: '../x',
      commit: 'c',
      key: ours.key,
      certificate: ours.certificate,
    }),
  ).toThrow('Not a runtime version');
  expect(written).toEqual([]);
  expect(() => send(store({ released: false }).store)).toThrow('No release is registered yet');
});

test('what phones are sent names our own address only, where a tester\'s code may go', () => {
  const { store: to, written } = store();
  written.length = 0;
  const update = { exported: exported('x'), runtime: RUNTIME, commit: 'c', key: ours.key };
  expect(() =>
    publish({ ...to, real: true }, { ...update, certificate: ours.certificate, url: 'https://example.com/screens' }),
  ).toThrow('Another address is for tests');
  expect(written).toEqual([]);
});

test('publish refuses a key that does not belong to the certificate', () => {
  const { store: to, written } = store();
  written.length = 0;
  expect(() => send(to, 'one', theirs)).toThrow('does not belong');
  expect(written).toEqual([]);
});

test('publish refuses a file without an extension, which would close the app at every launch', () => {
  const { store: to, written } = store();
  const at = exported('x');
  writeFileSync(
    join(at, 'metadata.json'),
    JSON.stringify({ fileMetadata: { ios: { bundle: '_expo/main.hbc', assets: [{ path: 'assets/0f3a', ext: '' }] } } }),
  );
  written.length = 0;
  expect(() =>
    publish(to, { exported: at, runtime: RUNTIME, commit: 'c', key: ours.key, certificate: ours.certificate }),
  ).toThrow('no file extension');
  expect(written).toEqual([]);
});

test('publish uploads the files, then the update, then the preview pointer', () => {
  const { store: to, written, read, pointer, folder } = store();
  written.length = 0;
  const { id } = send(to);
  expect(written.length).toBe(4);
  expect(written.slice(0, 2).every((key) => /^screens\/assets\/[A-Za-z0-9_-]{43}$/.test(key))).toBe(true);
  expect(written.slice(2)).toEqual([`screens/updates/${id}.json`, `screens/pointers/preview/ios/${RUNTIME}.json`]);

  const update = read(`screens/updates/${id}.json`);
  expect(Object.keys(update)).toEqual(['manifest', 'signature']);
  expect(isSignedBy(publicKey, update.manifest, update.signature)).toBe(true);
  expect(isSignedBy(publicKey, `${update.manifest} `, update.signature)).toBe(false);
  const manifest = JSON.parse(update.manifest);
  expect(Object.keys(manifest)).toEqual([
    'id',
    'createdAt',
    'runtimeVersion',
    'launchAsset',
    'assets',
    'metadata',
    'extra',
  ]);
  expect(manifest.launchAsset.key).toBe(manifest.launchAsset.hash);
  expect(manifest.launchAsset.url).toBe(`https://gettalkmate.com/updates/screens/assets/${manifest.launchAsset.hash}`);
  expect(manifest.assets[0]).toMatchObject({ key: '0f3a', fileExtension: '.png', contentType: 'image/png' });
  expect(pointer('preview')).toMatchObject({ update: id, history: [{ by: 'publish', commit: 'c0ffee', update: id }] });
  expect(existsSync(join(folder, `screens/pointers/production/ios/${RUNTIME}.json`))).toBe(false);
});

test('different JavaScript gets a different bundle key, and the pointer keeps its last 20 changes', () => {
  const { store: to, read, pointer } = store();
  const bundleKey = (id) => JSON.parse(read(`screens/updates/${id}.json`).manifest).launchAsset.key;
  const first = send(to, 'one');
  const second = send(to, 'two');
  expect(bundleKey(first.id)).not.toBe(bundleKey(second.id));
  for (let i = 0; i < 21; i++) send(to, `more ${i}`);
  expect(pointer('preview').history.length).toBe(20);
});

test('promote offers on production exactly what was shown, and only once confirmed', async () => {
  const { store: to, pointer, folder } = store();
  await expect(promote(to, { runtime: RUNTIME, certificate: ours.certificate, confirm: yes })).rejects.toThrow(
    'Publish first',
  );
  const first = send(to, 'one');

  await expect(promote(to, { runtime: RUNTIME, certificate: ours.certificate, confirm: no })).rejects.toThrow(
    'Not confirmed',
  );
  expect(existsSync(join(folder, `screens/pointers/production/ios/${RUNTIME}.json`))).toBe(false);

  // Preview moves on while the question is on screen: production still gets what was shown.
  let shown = '';
  let second;
  await promote(to, {
    runtime: RUNTIME,
    certificate: ours.certificate,
    confirm: async (what) => {
      shown = what;
      second = send(to, 'two');
    },
  });
  expect(shown).toContain(`update ${first.id}`);
  expect(shown).toContain('1.31 (45)');
  expect(pointer('production')).toMatchObject({ update: first.id, history: [{ by: 'promote', update: first.id }] });
  expect(pointer('preview').update).toBe(second.id);

  await promote(to, { runtime: RUNTIME, certificate: ours.certificate, confirm: yes });
  expect(pointer('production').update).toBe(second.id);
  const again = await promote(to, { runtime: RUNTIME, certificate: ours.certificate, confirm: no });
  expect(again.unchanged).toBe(true);
});

test('rollback signs a directive for production and preview, and only once confirmed', async () => {
  const { store: to, pointer } = store();
  const { id } = send(to);
  await promote(to, { runtime: RUNTIME, certificate: ours.certificate, confirm: yes });
  const options = { runtime: RUNTIME, certificate: ours.certificate };
  await expect(rollback(to, { ...options, key: ours.key, confirm: no })).rejects.toThrow('Not confirmed');
  await expect(rollback(to, { ...options, key: theirs.key, confirm: yes })).rejects.toThrow('does not belong');
  expect(pointer('production').update).toBe(id);

  await rollback(to, { ...options, key: ours.key, confirm: yes });
  for (const channel of ['production', 'preview']) {
    const { rollback: offered, update, history } = pointer(channel);
    expect(update).toBeUndefined();
    expect(isSignedBy(publicKey, offered.directive, offered.signature)).toBe(true);
    expect(JSON.parse(offered.directive).type).toBe('rollBackToEmbedded');
    expect(history[0]).toMatchObject({ by: 'rollback', rollback: true });
    expect(history[1].update).toBe(id);
  }
  expect(status(to)[0]).toMatchObject({
    runtime: RUNTIME,
    version: '1.31',
    build: '45',
    channels: { production: { by: 'rollback' }, preview: { by: 'rollback' } },
  });
});

test('what is on preview reaches testers only, until it is promoted', async () => {
  const { store: to, written, read, folder } = store();
  const { id } = send(to);
  const manifest = JSON.parse(read(`screens/updates/${id}.json`).manifest);
  const hashes = [manifest.launchAsset, ...manifest.assets].map((file) => file.hash);
  expect(hashes.length).toBe(2);

  // Not confirmed: nothing becomes public.
  await expect(promote(to, { runtime: RUNTIME, certificate: ours.certificate, confirm: no })).rejects.toThrow();
  expect(existsSync(join(folder, 'screens/public-assets'))).toBe(false);

  // The files are made public before production offers them, never after.
  written.length = 0;
  await promote(to, { runtime: RUNTIME, certificate: ours.certificate, confirm: yes });
  expect(written).toEqual([
    ...hashes.map((hash) => `screens/public-assets/${hash}`),
    `screens/pointers/production/ios/${RUNTIME}.json`,
  ]);

  // The next one is for testers again, while everyone keeps the promoted one.
  const next = send(to, 'two');
  const bundle = JSON.parse(read(`screens/updates/${next.id}.json`).manifest).launchAsset.hash;
  expect(existsSync(join(folder, `screens/public-assets/${bundle}`))).toBe(false);
});

test('a release is stopped unless its screens are set up as the repository says', () => {
  const certificate = ours.certificate;
  const none = join(work, 'no-certificate.pem');
  const built = readFileSync(certificate, 'utf8');
  const on = { enabled: 'true', url: MANIFEST_URL, builtCertificate: built, channel: 'production' };

  // No certificate yet: a release has updates off, and that is as intended.
  expect(checkRelease({ enabled: 'false', certificate: none })).toEqual({ updates: false });
  expect(() => checkRelease({ ...on, certificate: none })).toThrow('there is no');

  // With the certificate, updates are on, ours and nobody else's. PlistBuddy's text has no spaces.
  expect(checkRelease({ ...on, certificate })).toEqual({ updates: true });
  expect(checkRelease({ ...on, builtCertificate: built.replace(/\s/g, ''), certificate })).toEqual({ updates: true });
  expect(() => checkRelease({ enabled: 'false', certificate })).toThrow('built with them off');
  expect(() => checkRelease({ ...on, enabled: '', certificate })).toThrow('does not say whether');
  expect(() => checkRelease({ ...on, url: 'http://localhost:8123/manifest', certificate })).toThrow('not https://');
  expect(() => checkRelease({ ...on, url: '', certificate })).toThrow('no address');
  const other = readFileSync(theirs.certificate, 'utf8');
  expect(() => checkRelease({ ...on, builtCertificate: other, certificate })).toThrow('another certificate');
  expect(() => checkRelease({ ...on, builtCertificate: '', certificate })).toThrow('another certificate');
  expect(() => checkRelease({ ...on, channel: 'preview', certificate })).toThrow('not production');
  writeFileSync(none, 'not a certificate');
  expect(() => checkRelease({ ...on, builtCertificate: 'not a certificate', certificate: none })).toThrow(
    'is not a certificate',
  );
  rmSync(none);

  // What app.config.js gives each kind of build, as the check sees it once the certificate exists.
  const asBuilt = (env) => {
    const updates = appConfig.updatesFor(env, true);
    return {
      enabled: String(updates.enabled),
      url: updates.url,
      builtCertificate: updates.enabled ? built : undefined,
      channel: updates.requestHeaders?.['expo-channel-name'],
      certificate,
    };
  };
  expect(checkRelease(asBuilt({ TALKMATE_SCREENS_UPDATES: 'official' }))).toEqual({ updates: true });
  expect(() => checkRelease(asBuilt({}))).toThrow('built with them off');
  expect(() =>
    checkRelease(
      asBuilt({ TALKMATE_SCREENS_CERTIFICATE: certificate, TALKMATE_SCREENS_UPDATES_URL: 'http://localhost:1/manifest' }),
    ),
  ).toThrow('not https://');

  // As testflight.sh asks: a refusal is a failure, with nothing but the reason.
  const run = (...args) => spawnSync(process.execPath, [ota, 'check-release', ...args], { encoding: 'utf8' });
  const off = run('--certificate', none, '--enabled', 'false', '--url', '', '--built-certificate', '', '--channel', '');
  expect(off.status, off.stderr).toBe(0);
  expect(off.stdout).toContain('Screen updates are off in this release');
  const wrong = run('--certificate', certificate, '--enabled', 'false', '--url', '', '--built-certificate', '');
  expect(wrong.status).toBe(1);
  expect(wrong.stderr).toContain('built with them off');
  expect(wrong.stderr).not.toContain('    at ');
  const right = run(
    ...['--certificate', certificate, '--enabled', 'true', '--url', MANIFEST_URL],
    ...['--built-certificate', built.replace(/\s/g, ''), '--channel', 'production'],
  );
  expect(right.status, right.stderr).toBe(0);
  expect(right.stdout).toContain('Screen updates are on');
});

/** Runs ota.mjs with `bunx wrangler` replaced by a stand-in that keeps the bucket in a folder. */
function withFakeBucket(args, { input = '', fail = false, bucket = join(work, 'bucket') } = {}) {
  const bin = join(work, 'bin');
  if (!existsSync(bin)) {
    mkdirSync(bin);
    writeFileSync(
      join(bin, 'bunx'),
      `#!/usr/bin/env node
const fs = require('node:fs'), path = require('node:path');
const [tool, r2, object, verb, target, ...rest] = process.argv.slice(2);
fs.appendFileSync(process.env.FAKE_BUCKET + '.log', process.argv.slice(2).join(' ') + '\\n');
if (!tool.startsWith('wrangler@4.') || r2 !== 'r2' || object !== 'object' || !rest.includes('--remote')) process.exit(2);
if (process.env.FAKE_FAIL) { console.error('fetch failed'); process.exit(1); }
const at = path.join(process.env.FAKE_BUCKET, target), file = rest[rest.indexOf('--file') + 1];
if (verb === 'get') {
  if (!fs.existsSync(at)) { console.error('The specified key does not exist.'); process.exit(1); }
  fs.copyFileSync(at, file);
} else if (verb === 'put') {
  fs.mkdirSync(path.dirname(at), { recursive: true });
  fs.copyFileSync(file, at);
} else process.exit(2);
`,
    );
    chmodSync(join(bin, 'bunx'), 0o755);
  }
  const result = spawnSync(process.execPath, [ota, ...args, '--bucket', 'talkmate-releases'], {
    input,
    encoding: 'utf8',
    env: {
      ...process.env,
      PATH: `${bin}:${process.env.PATH}`,
      FAKE_BUCKET: bucket,
      ...(fail ? { FAKE_FAIL: '1' } : {}),
    },
  });
  const log = existsSync(`${bucket}.log`) ? readFileSync(`${bucket}.log`, 'utf8').trim().split('\n') : [];
  return { ...result, log, bucket: join(bucket, 'talkmate-releases') };
}

test('with the real bucket: no unlocked key, no production change without a terminal, no guessing on errors', () => {
  const first = withFakeBucket(['check-store']);
  expect(first.status).toBe(0);
  expect(first.log.at(-1)).toContain('object get talkmate-releases/screens/runtimes/ios/index.json');
  expect(withFakeBucket(['check-store'], { fail: true }).status).toBe(1);
  const registered = withFakeBucket([
    'register',
    '--runtime',
    RUNTIME,
    '--version',
    '1.31',
    '--build',
    '45',
    '--commit',
    'c0ffee',
  ]);
  expect(registered.status).toBe(0);
  expect(existsSync(join(registered.bucket, `screens/runtimes/ios/${RUNTIME}.json`))).toBe(true);
  expect(registered.log.at(-1)).toMatch(
    /^wrangler@\S+ r2 object put talkmate-releases\/screens\/runtimes\/ios\/index\.json --file \S+ --content-type application\/json --remote$/,
  );
  expect(withFakeBucket(['status']).stdout).toContain(`1.31 (45), commit c0ffee, runtime ${RUNTIME}`);

  const unlocked = withFakeBucket([
    'publish',
    '--export',
    exported('x'),
    '--runtime',
    RUNTIME,
    '--commit',
    'c',
    '--certificate',
    ours.certificate,
    '--key',
    ours.keyPath,
  ]);
  expect(unlocked.status).toBe(1);
  expect(unlocked.stderr).toContain('An unlocked key is for tests');

  // A sealed key needs its passphrase typed at a terminal; piped input is not one.
  const sealed = join(work, 'sealed.json');
  writeFileSync(sealed, sealKey(ours.key, 'correct horse battery'));
  const piped = withFakeBucket(
    [
      'publish',
      '--export',
      exported('x'),
      '--runtime',
      RUNTIME,
      '--commit',
      'c',
      '--certificate',
      ours.certificate,
      '--sealed-key',
      sealed,
    ],
    { input: 'correct horse battery\n' },
  );
  expect(piped.status).toBe(1);
  expect(piped.stderr).toContain('typed in a terminal');

  for (const command of ['promote', 'rollback']) {
    const result = withFakeBucket(
      [command, '--runtime', RUNTIME, '--certificate', ours.certificate, '--sealed-key', sealed],
      {
        input: 'production\n',
      },
    );
    expect(result.status).toBe(1);
    expect(result.stderr).toContain('confirmed in a terminal');
  }
  expect(existsSync(join(registered.bucket, 'screens/pointers'))).toBe(false);
  expect(existsSync(join(registered.bucket, 'screens/assets'))).toBe(false);

  // A failed read is an error, never "nothing is there".
  const offline = withFakeBucket(['status'], { fail: true });
  expect(offline.status).toBe(1);
  expect(offline.stderr).toContain('Could not read screens/runtimes/ios/index.json');
});

/** Types into a command running on a terminal of its own, a line each time it shows a prompt. */
function atTerminal(command, env, answers) {
  return new Promise((resolve) => {
    const child = spawn('script', ['-qec', command, '/dev/null'], { env: { ...process.env, ...env } });
    let output = '';
    const waiting = [...answers];
    child.stdout.on('data', (chunk) => {
      output += chunk;
      if (waiting.length && output.includes(waiting[0][0])) child.stdin.write(`${waiting.shift()[1]}\r`);
    });
    child.on('close', (status) => resolve({ status, output }));
  });
}

// `script` takes other arguments on a Mac, where the real thing is used by hand anyway.
test.skipIf(process.platform !== 'linux')(
  'at a terminal: publish with the sealed key, promote and roll back by typing the word',
  async () => {
    const root = join(work, 'terminal-bucket');
    const bucket = join(root, 'talkmate-releases');
    register(folderStore(bucket), { runtime: RUNTIME, version: '1.31', build: '45', commit: 'c0ffee' });
    const env = { PATH: `${join(work, 'bin')}:${process.env.PATH}`, FAKE_BUCKET: root };
    const { log } = withFakeBucket(['status'], { bucket: root });
    const sealed = join(work, 'terminal-sealed.json');
    writeFileSync(sealed, sealKey(ours.key, 'correct horse battery'));
    const common = `--runtime ${RUNTIME} --certificate ${ours.certificate} --bucket talkmate-releases`;
    const pointer = (channel) =>
      JSON.parse(readFileSync(join(bucket, `screens/pointers/${channel}/ios/${RUNTIME}.json`), 'utf8'));

    const wrong = await atTerminal(
      `node ${ota} publish --export ${exported('x')} --commit c0ffee --sealed-key ${sealed} ${common}`,
      env,
      [['passphrase: ', 'not the passphrase']],
    );
    expect(wrong.output).toContain('Wrong passphrase.');
    expect(wrong.output).not.toContain('not the passphrase');
    expect(existsSync(join(bucket, 'screens/assets'))).toBe(false);

    const published = await atTerminal(
      `node ${ota} publish --export ${exported('x')} --commit c0ffee --sealed-key ${sealed} ${common}`,
      env,
      [['passphrase: ', 'correct horse battery']],
    );
    expect(published.output).toContain('to preview for 1.31 (45)');
    expect(published.output).not.toContain('correct horse battery');
    const { update } = pointer('preview');
    // In the bucket too: files, then the update, then the pointer.
    const puts = withFakeBucket(['status'], { bucket: root })
      .log.slice(log.length)
      .filter((line) => line.includes(' put '))
      .map((line) => line.split(' ')[4].replace('talkmate-releases/screens/', '').split('/')[0]);
    expect(puts).toEqual(['assets', 'assets', 'updates', 'pointers']);

    const refused = await atTerminal(`node ${ota} promote ${common}`, env, [['go ahead: ', 'yes']]);
    expect(refused.output).toContain('Not confirmed. Nothing was changed.');
    expect(existsSync(join(bucket, `screens/pointers/production/ios/${RUNTIME}.json`))).toBe(false);

    const promoted = await atTerminal(`node ${ota} promote ${common}`, env, [['go ahead: ', 'production']]);
    expect(promoted.output).toContain(`Production for 1.31 (45) now offers update ${update}`);
    expect(pointer('production').update).toBe(update);

    const back = await atTerminal(`node ${ota} rollback --sealed-key ${sealed} ${common}`, env, [
      ['passphrase: ', 'correct horse battery'],
      ['go ahead: ', 'production'],
    ]);
    expect(back.output).toContain('go back to the screens they shipped with');
    expect(
      isSignedBy(publicKey, pointer('production').rollback.directive, pointer('production').rollback.signature),
    ).toBe(true);
  },
  60_000,
);

test.skipIf(process.platform !== 'linux')(
  'at a terminal: make-key proves the sealed key opens, leaves nothing half done, and never replaces a key',
  async () => {
    const home = join(work, 'home');
    mkdirSync(home);
    const certificate = join(home, 'certificate.pem');
    const sealed = join(home, '.config/talkmate/screens-signing-key.sealed');
    const env = { HOME: home, TALKMATE_SCREENS_TEST_STORE: home, TALKMATE_SCREENS_CERTIFICATE: certificate };
    const make = (last) =>
      atTerminal(`${publishScreens} make-key`, env, [
        ['more): ', 'correct horse battery'],
        ['Again: ', 'correct horse battery'],
        ['key passphrase: ', last],
      ]);

    const mistyped = await make('correct horse batterx');
    expect(mistyped.output).toContain('Wrong passphrase.');
    expect(existsSync(sealed) || existsSync(certificate)).toBe(false);

    const made = await make('correct horse battery');
    expect(made.output).toContain('The key opens, and it belongs to the certificate.');
    expect(made.output).not.toContain('correct horse');
    const before = readFileSync(sealed, 'utf8');
    expect(() => openKey(before, 'correct horse battery')).not.toThrow();
    expect(readFileSync(certificate, 'utf8')).toContain('BEGIN CERTIFICATE');

    const again = await make('correct horse battery');
    expect(again.output).toContain('already exists');
    expect(readFileSync(sealed, 'utf8')).toBe(before);

    const checked = await atTerminal(`${publishScreens} check-key`, env, [['passphrase: ', 'correct horse battery']]);
    expect(checked.output).toContain('The key opens');
  },
  60_000,
);

// The whole of publish-screens.sh, with a real export of this checkout's screens.
test('publish-screens.sh: refused until released, then publish, promote, rollback and status', () => {
  const folder = join(work, 'script-store');
  const run = (args, input = '') =>
    spawnSync(publishScreens, args, {
      input,
      encoding: 'utf8',
      env: {
        ...process.env,
        TALKMATE_SCREENS_TEST_STORE: folder,
        TALKMATE_SCREENS_TEST_KEY: ours.keyPath,
        TALKMATE_SCREENS_CERTIFICATE: ours.certificate,
      },
    });
  const refused = run(['publish']);
  expect(refused.status).toBe(1);
  expect(refused.stderr).toContain('No released app has runtime');
  expect(existsSync(join(folder, 'screens/assets'))).toBe(false);
  const runtime = /runtime ([0-9a-f]{40})/.exec(refused.stderr)[1];
  register(folderStore(folder), { runtime, version: '1.31', build: '45', commit: 'c0ffee' });
  const pointer = (channel) =>
    JSON.parse(readFileSync(join(folder, `screens/pointers/${channel}/ios/${runtime}.json`), 'utf8'));

  const published = run(['publish']);
  // Not `stderr` alone: some npm versions print notices there.
  expect(published.status, published.stderr).toBe(0);
  expect(published.stdout).toContain('to preview for 1.31 (45)');
  const { update } = pointer('preview');
  const manifest = JSON.parse(
    JSON.parse(readFileSync(join(folder, `screens/updates/${update}.json`), 'utf8')).manifest,
  );
  expect(manifest.runtimeVersion).toBe(runtime);
  // Hermes bytecode, as the app runs it.
  const bundle = readFileSync(join(folder, 'screens/assets', manifest.launchAsset.hash));
  expect(bundle.subarray(0, 4).toString('hex')).toBe('c61fbc03');

  expect(run(['promote'], 'no\n').status).toBe(1);
  expect(existsSync(join(folder, `screens/pointers/production/ios/${runtime}.json`))).toBe(false);
  expect(run(['promote'], 'production\n').status).toBe(0);
  expect(pointer('production').update).toBe(update);
  expect(run(['status']).stdout).toContain(`production update ${update}`);

  expect(run(['rollback', runtime], 'production\n').status).toBe(0);
  expect(pointer('production').rollback).toBeDefined();
  expect(pointer('preview').rollback).toBeDefined();
  expect(run(['status']).stdout).toContain('production back to the shipped screens');
  expect(run([]).status).toBe(1);
}, 180_000);
