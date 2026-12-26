// The screens project. Its only output is the TalkMateScreens framework and the JavaScript
// inside it; the Expo app this file describes is never shipped.
//
// Updates are off unless the build asks for them. A build of this repository by anyone runs the
// screens it shipped with, needs no key and never asks an update service:
//
//   TALKMATE_SCREENS_UPDATES=official
//       TalkMate's own releases; Scripts/testflight.sh sets it. The app follows gettalkmate.com
//       and trusts keys/certificate.pem, the public half of the signing key (made by Anshy with
//       `Scripts/publish-screens.sh make-key`). Until that file exists these have updates off too.
//       Only these can follow preview: see the header below.
//   TALKMATE_SCREENS_CERTIFICATE, with TALKMATE_SCREENS_UPDATES_URL
//       Another certificate and address: Scripts/prove-screens.sh's local server and throwaway
//       key, or another builder's own service.
//
// An update is never accepted unsigned. Each setting changes the runtime version, so a build
// only ever receives updates made for a build with the same settings.
const fs = require('node:fs');
const path = require('node:path');

/**
 * The update settings of a build made with these environment variables. `committed` says
 * whether keys/certificate.pem exists.
 */
function updatesFor(env, committed) {
  const own = env.TALKMATE_SCREENS_CERTIFICATE;
  const official = !own && env.TALKMATE_SCREENS_UPDATES === 'official' && committed;
  if (!own && !official) return { enabled: false };
  return {
    enabled: true,
    url: (!official && env.TALKMATE_SCREENS_UPDATES_URL) || 'https://gettalkmate.com/updates/screens/manifest',
    checkAutomatically: 'ON_LOAD',
    fallbackToCacheTimeout: 0,
    // A phone may later change only the headers named here (src/updates). A tester's code is
    // typed into the phone and is never part of a build. Its header is named only in a build
    // that asks gettalkmate.com, so no other build can send a code anywhere.
    requestHeaders: { 'expo-channel-name': 'production', ...(official ? { 'x-talkmate-preview-code': '' } : {}) },
    // Expo reads the certificate at a path inside this folder, so a test one is named from here.
    codeSigningCertificate: official ? './keys/certificate.pem' : path.relative(__dirname, path.resolve(own)),
    codeSigningMetadata: { keyid: 'main', alg: 'rsa-v1_5-sha256' },
  };
}

/** Read when called, so a test can ask with and without a certificate. */
module.exports = () => {
  const updates = updatesFor(process.env, fs.existsSync(path.join(__dirname, 'keys', 'certificate.pem')));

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
module.exports.updatesFor = updatesFor;
