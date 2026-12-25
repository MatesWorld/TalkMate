// Picks the simulators the checks make, so that every Mac pictures and tests the same ones: an
// iPhone 17 and a 13-inch iPad Pro, on the newest iOS that the selected Xcode builds for. A Mac
// can also hold newer versions of iOS, for another Xcode, which this one may not be able to drive.
//
//   xcrun simctl list -j | node pick-simulator.mjs "$(xcrun --sdk iphonesimulator --show-sdk-version)"
//
// Prints "<runtime> <iPhone> <iPad> <iOS version>", and fails when this Mac lacks one of them.
import { readFileSync } from 'node:fs';

const version = (text) => text.split('.').map(Number);
const compare = (a, b, parts) => {
  for (let i = 0; i < parts; i++) if ((a[i] || 0) !== (b[i] || 0)) return (a[i] || 0) - (b[i] || 0);
  return 0;
};

const sdk = version(process.argv[2]);
const all = JSON.parse(readFileSync(0, 'utf8'));
// 27.0.1 runs under the 27.0 SDK, so only the first two numbers are held against it.
const runtime = all.runtimes
  .filter((each) => each.isAvailable && each.platform === 'iOS' && compare(version(each.version), sdk, 2) <= 0)
  .sort((a, b) => compare(version(b.version), version(a.version), 3))[0];
const types = runtime?.supportedDeviceTypes?.length ? runtime.supportedDeviceTypes : all.devicetypes;
const pick = (family, name) => {
  const some = types.filter((each) => each.productFamily === family);
  return some.find((each) => each.name === name) ?? some.at(-1);
};
const phone = runtime && pick('iPhone', 'iPhone 17');
const pad = runtime && pick('iPad', 'iPad Pro 13-inch (M5)');
if (!phone || !pad) {
  console.error(`No iOS ${process.argv[2]} simulator with an iPhone and an iPad. Add one in Xcode: Settings, Components.`);
  process.exit(1);
}
console.log(runtime.identifier, phone.identifier, pad.identifier, runtime.version);
