// The screens project. Its only output is the TalkMateScreens framework and the JavaScript
// inside it; the Expo app this file describes is never shipped.
//
// Updates are on only when the public signing certificate is present (keys/certificate.pem,
// made by Anshy with `Scripts/publish-screens.sh make-key`). Without it the build has
// updates off and always runs the screens it shipped with. An update is never accepted unsigned.
//
// TALKMATE_SCREENS_UPDATES_URL and TALKMATE_SCREENS_CERTIFICATE exist for Scripts/prove-screens.sh,
// which builds a test framework that follows a local server with a throwaway key. Both change
// the runtime version, so a test build can never receive a real update or the other way round.
const fs = require('node:fs');
const path = require('node:path');

/** Read when called, so a test can ask with and without a certificate. */
module.exports = () => {
  // Expo reads the certificate at a path inside this folder, so a test one is named from here.
  const certificate = process.env.TALKMATE_SCREENS_CERTIFICATE
    ? path.relative(__dirname, path.resolve(process.env.TALKMATE_SCREENS_CERTIFICATE))
    : fs.existsSync(path.join(__dirname, 'keys', 'certificate.pem'))
      ? './keys/certificate.pem'
      : null;
  const url = process.env.TALKMATE_SCREENS_UPDATES_URL || 'https://gettalkmate.com/updates/screens/manifest';

  const updates = certificate
    ? {
        enabled: true,
        url,
        checkAutomatically: 'ON_LOAD',
        fallbackToCacheTimeout: 0,
        requestHeaders: { 'expo-channel-name': 'production' },
        codeSigningCertificate: certificate,
        codeSigningMetadata: { keyid: 'main', alg: 'rsa-v1_5-sha256' },
      }
    : { enabled: false };

  return {
    expo: {
      // Not `TalkMateScreens`: that is the framework's name, and the generated project needs its own.
      name: 'TalkMateScreensShell',
      slug: 'talkmate-screens',
      version: '1.0.0',
      platforms: ['ios'],
      newArchEnabled: true,
      jsEngine: 'hermes',
      ios: { bundleIdentifier: 'local.talkmate.prototype.screens' },
      runtimeVersion: { policy: 'fingerprint' },
      updates,
      plugins: [
        ['expo-build-properties', { ios: { deploymentTarget: '26.0', usePrecompiledModules: true } }],
        ['expo-brownfield', { ios: { targetName: 'TalkMateScreens' } }],
        'expo-updates',
      ],
    },
  };
};
