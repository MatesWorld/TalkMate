// The runtime version is a hash of everything native that the screens' JavaScript can reach:
// every native package, the app config, and these additions: the bridge contract, the Swift
// that answers it and the Swift types it answers with. JavaScript is only ever sent to apps
// built with the same hash.
/** @type {import('@expo/fingerprint').Config} */
module.exports = {
  extraSources: [
    { type: 'file', filePath: 'contract/bridge.ts', reasons: ['bridge-contract'] },
    { type: 'dir', filePath: '../TalkMateApp/ScreenHost', reasons: ['bridge-host'] },
    { type: 'dir', filePath: '../Packages/TalkMateScreenContract/Sources', reasons: ['bridge-types'] },
  ],
};
