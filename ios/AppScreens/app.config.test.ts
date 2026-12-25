import { afterEach, expect, test } from 'bun:test';
import { existsSync } from 'node:fs';
import { join } from 'node:path';

const config = require('./app.config.js') as () => { expo: { updates: Record<string, unknown> } };

afterEach(() => {
  delete process.env.TALKMATE_SCREENS_CERTIFICATE;
  delete process.env.TALKMATE_SCREENS_UPDATES_URL;
});

test('without a certificate updates are off', () => {
  if (existsSync(join(import.meta.dir, 'keys', 'certificate.pem'))) return;
  expect(config().expo.updates).toEqual({ enabled: false });
});

test('with a certificate updates are on, signed, and never hold up a launch', () => {
  process.env.TALKMATE_SCREENS_CERTIFICATE = join(import.meta.dir, 'keys', 'test.pem');
  const updates = config().expo.updates;
  expect(updates.enabled).toBe(true);
  expect(updates.codeSigningCertificate).toBe(join('keys', 'test.pem'));
  expect(updates.codeSigningMetadata).toEqual({ keyid: 'main', alg: 'rsa-v1_5-sha256' });
  expect(updates.fallbackToCacheTimeout).toBe(0);
  expect(updates.url).toBe('https://gettalkmate.com/updates/screens/manifest');
});
