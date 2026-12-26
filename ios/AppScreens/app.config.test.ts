import { afterEach, expect, test } from 'bun:test';
import { existsSync } from 'node:fs';
import { join } from 'node:path';

import { createChannelSwitch } from './src/updates/policy';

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
  const ours = {
    enabled: true,
    url: 'https://gettalkmate.com/updates/screens/manifest',
    codeSigningCertificate: './keys/certificate.pem',
  };
  expect(config.updatesFor(official, true)).toMatchObject(ours);
  // It asks no other address, whatever else is set.
  expect(
    config.updatesFor({ ...official, TALKMATE_SCREENS_UPDATES_URL: 'http://localhost:8123/manifest' }, true),
  ).toMatchObject(ours);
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

test("only TalkMate's own release names the header for a tester's code, and no build carries a code", () => {
  /** expo-updates in this build: it refuses a header the build does not name. */
  const canFollowPreview = (updates: Updates) => {
    const named = Object.keys(updates.requestHeaders as Record<string, string>);
    return createChannelSwitch((headers) => {
      if (headers && !Object.keys(headers).every((name) => named.includes(name))) throw new Error('refused');
    }, 'production').canFollowPreview();
  };
  const ours = config.updatesFor({ TALKMATE_SCREENS_UPDATES: 'official' }, true);
  expect(ours.requestHeaders).toEqual({ 'expo-channel-name': 'production', 'x-talkmate-preview-code': '' });
  expect(canFollowPreview(ours)).toBe(true);

  // The local rehearsal and another builder's service: on production, and no code can be sent.
  const own = { TALKMATE_SCREENS_CERTIFICATE: join(import.meta.dir, 'keys', 'test.pem') };
  for (const env of [own, { ...own, TALKMATE_SCREENS_UPDATES_URL: 'http://localhost:8123/manifest' }]) {
    for (const mixed of [env, { ...env, TALKMATE_SCREENS_UPDATES: 'official' }]) {
      const updates = config.updatesFor(mixed, true);
      expect(updates.requestHeaders).toEqual({ 'expo-channel-name': 'production' });
      expect(canFollowPreview(updates)).toBe(false);
    }
  }
});
