// The simulators the iOS checks make (ios/Scripts/pick-simulator.mjs), from made-up lists.
import { expect, test } from 'bun:test';
import path from 'node:path';

const script = path.join(import.meta.dir, '../../Scripts/pick-simulator.mjs');
const type = (productFamily, name) => ({ productFamily, name, identifier: name.replaceAll(/\W+/g, '-') });
const usual = [type('iPhone', 'iPhone 17'), type('iPhone', 'iPhone Air'), type('iPad', 'iPad Pro 13-inch (M5)'), type('iPad', 'iPad mini')];
const ios = (version, supportedDeviceTypes = usual, isAvailable = true) =>
  ({ platform: 'iOS', version, isAvailable, supportedDeviceTypes, identifier: `iOS-${version}` });

const pick = (sdk, runtimes) => {
  const run = Bun.spawnSync(['node', script, sdk], { stdin: Buffer.from(JSON.stringify({ runtimes, devicetypes: usual })) });
  return run.exitCode === 0 ? run.stdout.toString().trim() : null;
};

test('the newest iOS the selected Xcode builds for, not the newest on the Mac', () => {
  const duo = ios('27.2', [type('iPhone', 'iPhone Duo')]);
  expect(pick('27.0', [ios('26.5'), ios('27.0'), ios('27.2'), duo])).toBe('iOS-27.0 iPhone-17 iPad-Pro-13-inch-M5- 27.0');
  expect(pick('26.4', [ios('26.10'), ios('26.4.1'), ios('26.2')])).toBe('iOS-26.4.1 iPhone-17 iPad-Pro-13-inch-M5- 26.4.1');
});

test('other devices when the usual ones are gone, and other platforms never', () => {
  const later = ios('28.0', [type('iPhone', 'iPhone 19'), type('iPad', 'iPad Pro (M7)')]);
  expect(pick('28.0', [later, { ...ios('28.0'), platform: 'tvOS' }])).toBe('iOS-28.0 iPhone-19 iPad-Pro-M7- 28.0');
});

test('fails when nothing fits', () => {
  expect(pick('27.0', [ios('27.2'), ios('27.0', usual, false)])).toBeNull();
  expect(pick('27.1', [ios('27.1', [type('iPhone', 'iPhone Duo')])])).toBeNull();
});
