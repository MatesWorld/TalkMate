import { afterEach, expect, test } from 'bun:test';
import { existsSync } from 'node:fs';
import { join } from 'node:path';

import { previewHeaders } from './src/updates/policy';

type Updates = Record<string, unknown>;
const config = require('./app.config.js') as {
  (): { expo: { updates: Updates } };
  updatesFor(env: Record<string, string>, committed: boolean): Updates;
};

afterEach(() => {
  delete process.env.TALKMATE_SCREENS_UPDATES;
  delete process.env.TALKMATE_SCREENS_CERTIFICATE;
  delete process.env.TALKMATE_SCREENS_UPDATES_URL;
});

test('a build that asks for nothing has updates off, with or without the certificate', () => {
  expect(config.updatesFor({}, false)).toEqual({ enabled: false });
  expect(config.updatesFor({}, true)).toEqual({ enabled: false });
  // Only the one word turns them on, and an address alone trusts nobody.
  expect(config.updatesFor({ TALKMATE_SCREENS_UPDATES: 'true' }, true)).toEqual({ enabled: false });
  expect(config.updatesFor({ TALKMATE_SCREENS_UPDATES_URL: 'http://localhost:8123/manifest' }, true)).toEqual({
    enabled: false,
  });
  if (!existsSync(join(import.meta.dir, 'keys', 'certificate.pem')))
    expect(config().expo.updates).toEqual({ enabled: false });
});

test("TalkMate's own release follows gettalkmate.com once the certificate exists, and not before", () => {
  const official = { TALKMATE_SCREENS_UPDATES: 'official' };
  expect(config.updatesFor(official, false)).toEqual({ enabled: false });
  expect(config.updatesFor(official, true)).toMatchObject({
    enabled: true,
    url: 'https://gettalkmate.com/updates/screens/manifest',
    codeSigningCertificate: './keys/certificate.pem',
  });
});

test('with a certificate of its own a build has updates on, signed, and never holds up a launch', () => {
  process.env.TALKMATE_SCREENS_CERTIFICATE = join(import.meta.dir, 'keys', 'test.pem');
  const updates = config().expo.updates;
  expect(updates.enabled).toBe(true);
  expect(updates.codeSigningCertificate).toBe(join('keys', 'test.pem'));
  expect(updates.codeSigningMetadata).toEqual({ keyid: 'main', alg: 'rsa-v1_5-sha256' });
  expect(updates.fallbackToCacheTimeout).toBe(0);
  expect(updates.url).toBe('https://gettalkmate.com/updates/screens/manifest');

  process.env.TALKMATE_SCREENS_UPDATES_URL = 'http://localhost:8123/manifest';
  expect(config().expo.updates.url).toBe('http://localhost:8123/manifest');
});

test('a build is on production, carries no code, and names every header a tester later sends', () => {
  process.env.TALKMATE_SCREENS_CERTIFICATE = join(import.meta.dir, 'keys', 'test.pem');
  const built = config().expo.updates.requestHeaders as Record<string, string>;
  expect(built).toEqual({ 'expo-channel-name': 'production', 'x-talkmate-preview-code': '' });
  // expo-updates refuses a change to a header the build does not name.
  expect(Object.keys(previewHeaders('sam-7f3k')!).sort()).toEqual(Object.keys(built).sort());
});
