// Lint for the screens. Its one job today is the bridge's rule that screens never talk to the
// network themselves: everything goes through the app (`src/bridge`).
// Babel reads the TypeScript, with the same preset Metro uses.
import babelParser from '@babel/eslint-parser';

const banned = ['fetch', 'XMLHttpRequest', 'WebSocket', 'EventSource'];
const why = 'Screens make no network requests. Ask the app through the bridge (src/bridge).';

export default [
  { ignores: ['node_modules/', 'dist/', 'artifacts/', 'ios/', '.expo/', 'src/theme/icons.generated.ts'] },
  {
    files: ['src/**/*.{ts,tsx}', 'index.js', 'index.web.js'],
    languageOptions: {
      parser: babelParser,
      parserOptions: { requireConfigFile: false, babelOptions: { presets: ['babel-preset-expo'] } },
    },
    rules: {
      'no-restricted-globals': ['error', ...banned.map((name) => ({ name, message: why }))],
      'no-restricted-properties': [
        'error',
        ...['globalThis', 'window', 'global', 'self'].flatMap((object) =>
          banned.map((property) => ({ object, property, message: why })),
        ),
        { object: 'navigator', property: 'sendBeacon', message: why },
      ],
      'no-restricted-imports': [
        'error',
        {
          paths: [
            { name: '@expo/ui/swift-ui', message: 'Use Menu from src/ui: it is the only file that imports @expo/ui.' },
          ],
        },
      ],
    },
  },
  // The menu and the proof page are the two places that draw SwiftUI.
  { files: ['src/ui/Menu.tsx', 'src/proof/**'], rules: { 'no-restricted-imports': 'off' } },
];
