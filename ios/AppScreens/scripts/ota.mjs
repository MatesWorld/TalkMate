#!/usr/bin/env node
// Publishes screen updates: the files the website's /updates/screens routes serve to phones
// (Expo Updates protocol, version 1). ios/Scripts/publish-screens.sh runs it on Anshy's Mac.
//
//   ota.mjs publish   --export <expo export dir> --runtime <version> --commit <sha> --certificate <pem> KEY STORE
//   ota.mjs promote   --runtime <version> --certificate <pem> STORE
//   ota.mjs rollback  --runtime <version> --certificate <pem> KEY STORE
//   ota.mjs status    STORE
//   ota.mjs check-store STORE  check access to the runtime index before a TestFlight build
//   ota.mjs released  --runtime <version> STORE     which released app this is, or a refusal
//   ota.mjs register  --runtime <version> --version <1.2> --build <34> --commit <sha> [--embedded-at <ISO date>] STORE
//   ota.mjs check-release --certificate <pem> --enabled <true|false> [--url <address>]
//                     [--built-certificate <pem text>] [--channel <name>]
//                                                   whether a built app's update settings may be released
//   ota.mjs seal-key  --key <private-key.pem> --out <file>
//
//   STORE  --bucket <R2 bucket>   the real thing, through wrangler
//          --store <folder>       a local folder laid out like the bucket, for tests
//   KEY    --sealed-key <file>    the signing key, locked with a passphrase typed each time
//          --key <pem>            an unlocked key; accepted with --store only, for tests
//
// What is stored (the website's functions/_screens.ts reads the same layout):
//   screens/assets/<sha256>                         one file of an update; never changes
//   screens/public-assets/<sha256>                  marks a file that production has offered
//   screens/updates/<id>.json                       { manifest, signature }; never changes
//   screens/pointers/<channel>/ios/<runtime>.json   what a channel offers, and its last 20 changes
//   screens/runtimes/ios/<runtime>.json             a released app: { version, build, commit, embeddedAt, registeredAt }
//   screens/runtimes/ios/index.json                 the released runtimes, newest first
//
// A phone trusts only the signature. Whoever can write to the bucket but has no key can at
// most offer something already signed.
//
// What is published is on preview first, and preview is for testers. The website offers it, and
// any file without a mark, only to a request that carries a code it knows as a screen tester's.
// `promote` marks an update's files before production offers it, so everyone can fetch what
// they are offered. A tester's phone sends its code wherever a manifest's files are, so what is
// published for phones only ever names our own address.
import { execFileSync } from 'node:child_process';
import {
  createCipheriv,
  createDecipheriv,
  createHash,
  createPrivateKey,
  createPublicKey,
  createSign,
  createVerify,
  randomBytes,
  randomUUID,
  scryptSync,
  X509Certificate,
} from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { createInterface } from 'node:readline';
import { pathToFileURL } from 'node:url';

export const ASSETS_URL = 'https://gettalkmate.com/updates/screens';
/** Where a released app asks for updates. */
export const MANIFEST_URL = `${ASSETS_URL}/manifest`;
const RUNTIME = /^[0-9a-f]{40}$/;
const CHANNELS = ['production', 'preview'];
const HISTORY = 20;
/** The word to type before anything reaches every phone. */
const CONFIRM = 'production';

/** A mistake the person running this can act on: shown without a stack trace. */
export class PublishError extends Error {}
const refuse = (message) => {
  throw new PublishError(message);
};

const sha256 = (data) => createHash('sha256').update(data).digest('base64url');
const pointerKey = (channel, runtime) => `screens/pointers/${channel}/ios/${runtime}.json`;
const runtimeKey = (runtime) => `screens/runtimes/ios/${runtime}.json`;
const publicAssetKey = (hash) => `screens/public-assets/${hash}`;
const RUNTIMES_INDEX = 'screens/runtimes/ios/index.json';
// One version, so publishing never runs a release nobody here has tried.
const WRANGLER = 'wrangler@4.127.0';
const contentTypes = {
  gif: 'image/gif',
  jpeg: 'image/jpeg',
  jpg: 'image/jpeg',
  json: 'application/json',
  otf: 'font/otf',
  png: 'image/png',
  svg: 'image/svg+xml',
  ttf: 'font/ttf',
  webp: 'image/webp',
};

// --- Where things are stored ---------------------------------------------------------------

/** A folder laid out like the bucket. */
export function folderStore(folder) {
  return {
    name: folder,
    real: false,
    get(key) {
      const path = join(folder, key);
      return existsSync(path) ? readFileSync(path) : null;
    },
    put(key, data) {
      const path = join(folder, key);
      mkdirSync(dirname(path), { recursive: true });
      // Written whole or not at all.
      writeFileSync(`${path}.part`, data);
      renameSync(`${path}.part`, path);
    },
  };
}

/** The R2 bucket, through the wrangler login on this Mac. */
export function bucketStore(bucket) {
  const wrangler = (...args) =>
    execFileSync('bunx', [WRANGLER, 'r2', 'object', ...args, '--remote'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    });
  const scratch = (use) => {
    const folder = mkdtempSync(join(tmpdir(), 'talkmate-screens-'));
    try {
      return use(join(folder, 'object'));
    } finally {
      rmSync(folder, { recursive: true, force: true });
    }
  };
  return {
    name: bucket,
    real: true,
    get: (key) =>
      scratch((file) => {
        try {
          wrangler('get', `${bucket}/${key}`, '--file', file);
        } catch (error) {
          // Only "not there" may read as nothing: a network failure must stop the run.
          if (/specified key does not exist/i.test(`${error.stderr}${error.stdout}`)) return null;
          refuse(`Could not read ${key} from ${bucket}:\n${error.stderr || error.message}`);
        }
        return readFileSync(file);
      }),
    put: (key, data, contentType) =>
      scratch((file) => {
        writeFileSync(file, data);
        try {
          wrangler('put', `${bucket}/${key}`, '--file', file, '--content-type', contentType);
        } catch (error) {
          refuse(`Could not write ${key} to ${bucket}:\n${error.stderr || error.message}`);
        }
      }),
  };
}

const getJson = (store, key) => {
  const data = store.get(key);
  return data ? JSON.parse(data.toString('utf8')) : null;
};
const putJson = (store, key, value) => store.put(key, JSON.stringify(value), 'application/json');

// --- The signing key ------------------------------------------------------------------------

const SCRYPT = { N: 2 ** 17, r: 8, p: 1, maxmem: 2 ** 28 };

/** Locks a private key with a passphrase. The result is safe to keep in a file and to back up. */
export function sealKey(pem, passphrase) {
  createPrivateKey(pem); // Refuses anything that is not a private key.
  const salt = randomBytes(16);
  const iv = randomBytes(12);
  const cipher = createCipheriv('aes-256-gcm', scryptSync(passphrase, salt, 32, SCRYPT), iv);
  const data = Buffer.concat([cipher.update(pem), cipher.final()]);
  const text = (bytes) => bytes.toString('base64');
  return JSON.stringify({
    talkmateSealedKey: 1,
    kdf: 'scrypt',
    N: SCRYPT.N,
    r: SCRYPT.r,
    p: SCRYPT.p,
    salt: text(salt),
    iv: text(iv),
    tag: text(cipher.getAuthTag()),
    data: text(data),
  });
}

/** The private key inside a sealed file. It exists only in this process's memory. */
export function openKey(sealed, passphrase) {
  let file;
  try {
    file = JSON.parse(sealed);
  } catch {
    file = null;
  }
  const whole = ['salt', 'iv', 'tag', 'data'].every((part) => typeof file?.[part] === 'string');
  if (file?.talkmateSealedKey !== 1 || file.kdf !== 'scrypt' || !whole)
    refuse('That is not a sealed signing key (see ios/AppScreens/keys/README.md).');
  const bytes = (text) => Buffer.from(text, 'base64');
  const key = scryptSync(passphrase, bytes(file.salt), 32, { ...SCRYPT, N: file.N, r: file.r, p: file.p });
  const decipher = createDecipheriv('aes-256-gcm', key, bytes(file.iv));
  decipher.setAuthTag(bytes(file.tag));
  try {
    return createPrivateKey(Buffer.concat([decipher.update(bytes(file.data)), decipher.final()]));
  } catch {
    return refuse('Wrong passphrase.');
  }
}

/** The certificate apps were built with; a key that does not belong to it signs nothing. */
function trusted(certificatePath, key) {
  const certificate = new X509Certificate(readFileSync(certificatePath));
  const same = (a, b) => a.export({ type: 'spki', format: 'der' }).equals(b.export({ type: 'spki', format: 'der' }));
  if (key && !same(createPublicKey(key), certificate.publicKey))
    refuse(`This signing key does not belong to ${certificatePath}. Phones would refuse what it signs.`);
  return certificate.publicKey;
}

/** Says whether the sealed key opens and belongs to the certificate the app is built with. */
export function checkKey({ sealed, passphrase, certificate }) {
  trusted(certificate, openKey(sealed, passphrase));
}

/** The `expo-signature` value for these exact bytes. */
const signature = (text, key) =>
  `sig="${createSign('RSA-SHA256').update(text).sign(key, 'base64')}", keyid="main", alg="rsa-v1_5-sha256"`;

/** Whether a phone holding the certificate would accept these bytes. */
export function isSignedBy(publicKey, text, signed) {
  const sig = /^sig="([A-Za-z0-9+/=]+)", keyid="main", alg="rsa-v1_5-sha256"$/.exec(signed ?? '')?.[1];
  return !!sig && typeof text === 'string' && createVerify('RSA-SHA256').update(text).verify(publicKey, sig, 'base64');
}

// --- Commands ---------------------------------------------------------------------------------

const checkRuntime = (runtime) =>
  RUNTIME.test(runtime ?? '') ? runtime : refuse(`Not a runtime version: ${runtime ?? '(none)'}`);

const released = (store) => (getJson(store, RUNTIMES_INDEX)?.runtimes ?? []).filter((each) => RUNTIME.test(each));

/** The released app this runtime belongs to. Updates are only ever published for one. */
function releasedApp(store, runtime) {
  const app = getJson(store, runtimeKey(runtime));
  if (app) return app;
  const known = released(store)
    .map((each) => ({ runtime: each, ...getJson(store, runtimeKey(each)) }))
    .map((each) => `  ${each.version} (${each.build}) is commit ${each.commit}, runtime ${each.runtime}`);
  return refuse(
    [
      `No released app has runtime ${runtime}, so no phone would ever ask for this update.`,
      'The native side of this checkout differs from every release. To fix the screens of a released',
      'app, check out its commit on a release branch, cherry-pick the fix and publish from there.',
      known.length ? `Released:\n${known.join('\n')}` : 'No release is registered yet (testflight.sh does that).',
    ].join('\n'),
  );
}

/** What a pointer offers, without its history. */
const target = (pointer) =>
  pointer?.rollback ? { rollback: pointer.rollback } : pointer?.update ? { update: pointer.update } : null;
const sameTarget = (a, b) => JSON.stringify(target(a)) === JSON.stringify(target(b));

function point(store, channel, runtime, offer, note) {
  const key = pointerKey(channel, runtime);
  const entry = {
    at: new Date().toISOString(),
    ...note,
    ...(offer.update ? { update: offer.update } : { rollback: true }),
  };
  const history = [entry, ...(getJson(store, key)?.history ?? [])].slice(0, HISTORY);
  putJson(store, key, { ...offer, history });
}

/** Registers a released app's runtime. No key is needed: this only says what may be published for. */
export function register(store, { runtime, version, build, commit, embeddedAt }) {
  checkRuntime(runtime);
  if (!version || !build || !commit) refuse('register needs --version, --build and --commit.');
  if (embeddedAt !== undefined && !Number.isFinite(Date.parse(embeddedAt))) refuse('Invalid embedded screen date.');
  putJson(store, runtimeKey(runtime), { version, build, commit, embeddedAt, registeredAt: new Date().toISOString() });
  putJson(store, RUNTIMES_INDEX, { runtimes: [runtime, ...released(store).filter((each) => each !== runtime)] });
  return { runtime, version, build };
}

/** Signs an exported set of screens and offers it on the preview channel. */
export function publish(store, { exported, runtime, commit, key, certificate, url = ASSETS_URL }) {
  checkRuntime(runtime);
  if (store.real && url !== ASSETS_URL)
    refuse(`Phones only fetch files from ${ASSETS_URL}. Another address is for tests.`);
  const app = releasedApp(store, runtime);
  const publicKey = trusted(certificate, key);
  const files = JSON.parse(readFileSync(join(exported, 'metadata.json'), 'utf8')).fileMetadata?.ios;
  if (!files?.bundle) refuse(`${exported} is not an iOS export.`);

  const base = url.replace(/\/$/, '');
  const uploads = new Map();
  const asset = (path, name, extension, contentType) => {
    const data = readFileSync(join(exported, path));
    // Without its extension a phone cannot read the update, and the app would close at every launch.
    if (name && !extension) refuse(`${path} has no file extension. Nothing was uploaded.`);
    const hash = sha256(data);
    uploads.set(hash, { data, contentType });
    return {
      hash,
      key: name ?? hash,
      contentType,
      ...(extension ? { fileExtension: `.${extension}` } : {}),
      url: `${base}/assets/${hash}`,
    };
  };
  const manifest = {
    id: randomUUID(),
    createdAt: new Date().toISOString(),
    runtimeVersion: runtime,
    // A phone reuses any file whose key it already has, without comparing contents. The
    // bundle's key is therefore its own hash, or a second update would run the first one's code.
    launchAsset: asset(files.bundle, null, null, 'application/javascript'),
    // Expo names a picture or font by its contents, and the JavaScript looks it up by that name.
    assets: (files.assets ?? []).map((file) =>
      asset(file.path, file.path.split('/').pop(), file.ext, contentTypes[file.ext] ?? 'application/octet-stream'),
    ),
    metadata: {},
    extra: {},
  };
  const text = JSON.stringify(manifest);
  const signed = signature(text, key);
  if (!isSignedBy(publicKey, text, signed)) refuse('The signature did not verify. Nothing was uploaded.');

  // Files first, then the update, then the pointer: a phone never gets a manifest whose files are missing.
  for (const [hash, file] of uploads) store.put(`screens/assets/${hash}`, file.data, file.contentType);
  putJson(store, `screens/updates/${manifest.id}.json`, { manifest: text, signature: signed });
  point(store, 'preview', runtime, { update: manifest.id }, { by: 'publish', commit });
  return { id: manifest.id, runtime, app, files: uploads.size };
}

/**
 * Checks, as a phone would, the update a pointer offers: the signature, that it is for this
 * runtime, and every file against its hash. Returns a line describing it, and its files' hashes.
 */
function inspect(store, runtime, pointer, publicKey) {
  if (pointer.rollback) {
    if (!isSignedBy(publicKey, pointer.rollback.directive, pointer.rollback.signature))
      refuse('The rollback on preview is not signed by our key.');
    const signed = JSON.parse(pointer.rollback.directive).parameters.commitTime;
    return { what: `back to the screens the app shipped with (signed ${signed})`, hashes: [] };
  }
  const update = getJson(store, `screens/updates/${pointer.update}.json`);
  if (!update) refuse(`Update ${pointer.update} is missing from the store.`);
  if (!isSignedBy(publicKey, update.manifest, update.signature))
    refuse(`Update ${pointer.update} is not signed by our key.`);
  const manifest = JSON.parse(update.manifest);
  if (manifest.id !== pointer.update || manifest.runtimeVersion !== runtime)
    refuse(`Update ${pointer.update} is not what its name says.`);
  const files = [manifest.launchAsset, ...manifest.assets];
  for (const file of files) {
    const data = store.get(`screens/assets/${file.hash}`);
    if (!data || sha256(data) !== file.hash)
      refuse(`A file of update ${pointer.update} is missing or changed: ${file.key}`);
  }
  const commit = pointer.history?.find((each) => each.update === pointer.update && each.commit)?.commit;
  return {
    commit,
    what: `update ${manifest.id}, made ${manifest.createdAt}${commit ? ` from commit ${commit}` : ''}, ${files.length} files`,
    hashes: files.map((file) => file.hash),
  };
}

/** Offers on production exactly what preview offers now. */
export async function promote(store, { runtime, certificate, confirm }) {
  checkRuntime(runtime);
  const app = releasedApp(store, runtime);
  const preview = getJson(store, pointerKey('preview', runtime));
  if (!target(preview)) refuse(`Nothing is on preview for runtime ${runtime}. Publish first.`);
  if (sameTarget(preview, getJson(store, pointerKey('production', runtime)))) return { unchanged: true, runtime, app };
  const { what, hashes, commit } = inspect(store, runtime, preview, trusted(certificate));
  await confirm(`Every phone on ${app.version} (${app.build}), or a release with the same native code, will get: ${what}.`);
  // The marks first, then the pointer: a phone is never offered a file the website keeps for testers.
  for (const hash of hashes) store.put(publicAssetKey(hash), 'public', 'text/plain');
  // What was just checked and shown is what is written, even if preview has moved since.
  point(store, 'production', runtime, target(preview), { by: 'promote', commit });
  return { runtime, app, what };
}

/** Sends every phone on this runtime back to the screens it shipped with. */
export async function rollback(store, { runtime, key, certificate, confirm }) {
  checkRuntime(runtime);
  const app = releasedApp(store, runtime);
  trusted(certificate, key);
  await confirm(`Every phone on ${app.version} (${app.build}), or a release with the same native code, will go back to the screens it shipped with.`);
  const directive = JSON.stringify({
    type: 'rollBackToEmbedded',
    parameters: { commitTime: new Date().toISOString() },
  });
  const offer = { rollback: { directive, signature: signature(directive, key) } };
  // Production first: that is where the harm is.
  for (const channel of CHANNELS) point(store, channel, runtime, offer, { by: 'rollback' });
  return { runtime, app };
}

/** The latest TestFlight build and any screens newer than its bundled copy.
 * A second build may reuse a runtime. Promotion time is not publication time. */
export function latestScreens(store) {
  const [runtime] = released(store);
  if (!runtime) refuse('No TestFlight build is registered yet.');
  const app = releasedApp(store, runtime);
  // Older releases only recorded the time the upload finished.
  const embedded = Date.parse(app.embeddedAt ?? app.registeredAt);
  if (!Number.isFinite(embedded)) refuse('Missing TestFlight screen date.');
  const offered = (channel) => {
    const pointer = getJson(store, pointerKey(channel, runtime));
    if (!pointer || pointer.rollback) return null;
    const update = pointer.update && getJson(store, `screens/updates/${pointer.update}.json`);
    if (!update?.manifest) refuse(`Missing ${channel} screen update record.`);
    const manifest = JSON.parse(update.manifest);
    const published = Date.parse(manifest.createdAt);
    if (manifest.id !== pointer.update || manifest.runtimeVersion !== runtime || !Number.isFinite(published))
      refuse(`Invalid ${channel} screen update record.`);
    if (published <= embedded) return null;
    const commit = pointer.history?.find((entry) => entry.update === pointer.update && entry.commit)?.commit;
    return commit || refuse(`Missing source commit for the ${channel} screens.`);
  };
  return { ...app, preview: offered('preview'), production: offered('production') };
}

/** What each released runtime's channels offer. */
export function status(store) {
  return released(store).map((runtime) => ({
    runtime,
    ...getJson(store, runtimeKey(runtime)),
    channels: Object.fromEntries(
      CHANNELS.map((channel) => {
        const pointer = getJson(store, pointerKey(channel, runtime));
        return [channel, pointer ? { ...target(pointer), ...pointer.history?.[0] } : null];
      }),
    ),
  }));
}

/**
 * Whether a built screens framework may be released as TalkMate, from the update settings it
 * carries (its Expo.plist) and the certificate in the repository. Said before anything is
 * uploaded: a released app keeps these settings for good.
 *
 * Updates are on exactly when the repository has the certificate. Then the app asks our own
 * address, on production, and trusts that certificate only.
 */
export function checkRelease({ enabled, url, builtCertificate, channel, certificate }) {
  const compact = (text) => (text ?? '').replace(/\s/g, '');
  const committed = existsSync(certificate) ? readFileSync(certificate, 'utf8') : null;
  if (enabled !== 'true' && enabled !== 'false')
    refuse('The screens framework does not say whether screen updates are on. Not releasing it.');
  if (enabled === 'false') {
    if (committed)
      refuse(
        [
          `${certificate} is here, so this release should have screen updates on, but the screens`,
          'framework was built with them off. It could never be given new screens. Not releasing it.',
          'Build the screens with TALKMATE_SCREENS_UPDATES=official, as testflight.sh does.',
        ].join('\n'),
      );
    return { updates: false };
  }
  if (!committed) refuse(`The screens framework has screen updates on, but there is no ${certificate}. Not releasing it.`);
  try {
    new X509Certificate(committed);
  } catch {
    refuse(`${certificate} is not a certificate. Not releasing it.`);
  }
  if (url !== MANIFEST_URL)
    refuse(`The screens framework asks ${url || 'no address'} for updates, not ${MANIFEST_URL}. Not releasing it.`);
  if (compact(builtCertificate) !== compact(committed))
    refuse(`The screens framework trusts another certificate than ${certificate}. Not releasing it.`);
  if (channel !== 'production')
    refuse(`The screens framework follows "${channel ?? ''}", not production. Not releasing it.`);
  return { updates: true };
}

// --- Command line -----------------------------------------------------------------------------

/** Asks for a line. With `hidden`, on a terminal only and without showing what is typed. */
function ask(question, { hidden = false } = {}) {
  if (!hidden) {
    const lines = createInterface({ input: process.stdin, output: process.stderr });
    return new Promise((resolve) => {
      let answer = '';
      lines.question(question, (line) => {
        answer = line;
        lines.close();
      });
      lines.on('close', () => resolve(answer.trim()));
    });
  }
  if (!process.stdin.isTTY) refuse("The signing key's passphrase is typed in a terminal. This is not one.");
  // Before the question is shown, so nothing typed early is ever echoed.
  process.stdin.setRawMode(true);
  process.stdin.setEncoding('utf8');
  process.stderr.write(question);
  process.stdin.resume();
  return new Promise((resolve, reject) => {
    let typed = '';
    const done = (finish) => {
      process.stdin.setRawMode(false);
      process.stdin.pause();
      process.stdin.off('data', read);
      process.stderr.write('\n');
      finish();
    };
    const read = (chunk) => {
      // An arrow or other special key is not part of a passphrase.
      for (const char of chunk.replace(/\u001b(\[[0-9;]*[A-Za-z~]|O.)?/g, '')) {
        if (char === '\r' || char === '\n') return done(() => resolve(typed));
        if (char === '\u0003') return done(() => reject(new PublishError('Stopped.')));
        if (char === '\u007f' || char === '\b') typed = typed.slice(0, -1);
        else if (char >= ' ') typed += char;
      }
    };
    process.stdin.on('data', read);
  });
}

async function main([command, ...rest]) {
  const options = {};
  for (let i = 0; i < rest.length; i += 2) options[rest[i].replace(/^--/, '')] = rest[i + 1];
  const need = (name) => options[name] ?? refuse(`Missing --${name}`);

  if (command === 'seal-key') {
    const pem = readFileSync(need('key'));
    const out = need('out');
    if (existsSync(out)) refuse(`${out} already exists. Move it away first if you mean to replace it.`);
    const passphrase = await ask('Passphrase for the signing key (12 characters or more): ', { hidden: true });
    if (passphrase.length < 12) refuse('Too short. Nothing was written.');
    if ((await ask('Again: ', { hidden: true })) !== passphrase) refuse('They differ. Nothing was written.');
    mkdirSync(dirname(out), { recursive: true });
    writeFileSync(out, sealKey(pem, passphrase), { mode: 0o600 });
    return console.log(`Sealed key written to ${out}. Now delete ${options.key}.`);
  }

  if (command === 'check-key') {
    const sealed = readFileSync(need('sealed-key'), 'utf8');
    const passphrase = await ask('Signing key passphrase: ', { hidden: true });
    checkKey({ sealed, passphrase, certificate: need('certificate') });
    return console.log('The key opens, and it belongs to the certificate.');
  }

  if (command === 'check-release') {
    const { updates } = checkRelease({
      enabled: need('enabled'),
      url: options.url,
      builtCertificate: options['built-certificate'],
      channel: options.channel,
      certificate: need('certificate'),
    });
    return console.log(
      updates
        ? `Screen updates are on: this release asks ${MANIFEST_URL} and trusts ${options.certificate}.`
        : `Screen updates are off in this release: there is no ${options.certificate} yet.`,
    );
  }

  if (!!options.bucket === !!options.store) refuse('Give --bucket or --store.');
  const store = options.bucket ? bucketStore(options.bucket) : folderStore(options.store);
  if (store.real && options.key) refuse('An unlocked key is for tests with --store. Use --sealed-key.');
  /** Nothing reaches production without a person at a terminal. Said before any work is done. */
  if (store.real && ['promote', 'rollback'].includes(command) && !process.stdin.isTTY)
    refuse('Changes to production are confirmed in a terminal. This is not one.');

  const key = async () => {
    if (options.key) return createPrivateKey(readFileSync(options.key));
    return openKey(readFileSync(need('sealed-key'), 'utf8'), await ask('Signing key passphrase: ', { hidden: true }));
  };
  const confirm = async (what) => {
    console.error(what);
    if ((await ask(`Type "${CONFIRM}" to go ahead: `)) !== CONFIRM) refuse('Not confirmed. Nothing was changed.');
  };
  const app = (result) => `${result.app.version} (${result.app.build})`;

  if (command === 'released') {
    const found = releasedApp(store, checkRuntime(need('runtime')));
    console.log(`${found.version} (${found.build})`);
  } else if (command === 'register') {
    const result = register(store, { ...options, runtime: need('runtime'), embeddedAt: options['embedded-at'] });
    console.log(
      `Screen updates can now be published for ${result.version} (${result.build}), runtime ${result.runtime}.`,
    );
  } else if (command === 'publish') {
    // Refuse before asking for the passphrase when there is nothing to publish for.
    releasedApp(store, checkRuntime(need('runtime')));
    const result = publish(store, {
      exported: need('export'),
      runtime: need('runtime'),
      commit: need('commit'),
      certificate: need('certificate'),
      key: await key(),
      url: options.url,
    });
    console.log(`Published update ${result.id} (${result.files} files) to preview for ${app(result)}.`);
  } else if (command === 'promote') {
    const result = await promote(store, { runtime: need('runtime'), certificate: need('certificate'), confirm });
    console.log(
      result.unchanged
        ? `Production for ${app(result)} already offers what preview does.`
        : `Production for ${app(result)} now offers ${result.what}.`,
    );
  } else if (command === 'rollback') {
    releasedApp(store, checkRuntime(need('runtime')));
    const result = await rollback(store, {
      runtime: need('runtime'),
      certificate: need('certificate'),
      key: await key(),
      confirm,
    });
    console.log(`Phones on ${app(result)} go back to the screens they shipped with at their next launch.`);
  } else if (command === 'check-store') {
    // One read, including for a first release where the index does not exist yet.
    released(store);
  } else if (command === 'status') {
    const apps = status(store);
    if (!apps.length) console.log('No release is registered yet.');
    for (const each of apps) {
      console.log(`${each.version} (${each.build}), commit ${each.commit}, runtime ${each.runtime}`);
      for (const [channel, offer] of Object.entries(each.channels)) {
        const what = !offer
          ? 'nothing'
          : `${offer.rollback ? 'back to the shipped screens' : `update ${offer.update}`}, since ${offer.at} (${offer.by}${offer.commit ? `, commit ${offer.commit}` : ''})`;
        console.log(`  ${channel.padEnd(10)} ${what}`);
      }
    }
  } else refuse(`Unknown command: ${command ?? ''}`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(error instanceof PublishError || error?.code === 'ENOENT' ? error.message : error);
    process.exit(1);
  });
}
