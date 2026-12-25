// Registers one component per surface the app can show. The app names the surface it wants
// (`ScreenSurface` in ios/TalkMateApp/ScreenHost), so nothing here draws until Swift asks for it.
//
// The app gives each surface two props:
//   first   one JSON text: the answers to the requests the tab's first page begins with, by
//           method, such as {"notes.list": {…}}, so it draws without asking first
//   route   the page to open below the first, if any (DEBUG's `-openScreen settings/dictation`)
import { AppRegistry } from 'react-native';

import { surfaces } from './src/surfaces';
import { startUpdates } from './src/updates';

// Scripts/prove-screens.sh publishes one update that fails at start, to prove the app falls back.
if (process.env.EXPO_PUBLIC_PROOF_CRASH === '1') {
  throw new Error('Screens proof: this bundle fails at start on purpose.');
}

// Asks for a newer set of screens when the app comes back after a while away. Does nothing
// in a build without updates.
startUpdates();

for (const [name, component] of Object.entries(surfaces)) {
  AppRegistry.registerComponent(name, () => component);
}
