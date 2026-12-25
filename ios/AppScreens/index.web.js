// The web render: the same screens in a browser, answered by the mock bridge from the
// contract's examples. It exists for screenshots on Linux (`bun run screenshots`), which prove
// layout, wording and tokens. It never ships.
//
//   ?surface=gallery   which surface to show (default: the component gallery)
//   ?text=accessibility5   the text size, one of `textCategories`
//   ?route=dictation   the page to open over the first, as the app's `route`
//   ?first=…           the first values, as the app's `first` (one JSON text)
import { AppRegistry } from 'react-native';

import { Gallery } from './src/gallery/Gallery';
import { surfaces } from './src/surfaces';
import { setWebTextCategory } from './src/theme/environment';

const query = new URLSearchParams(window.location.search);
const text = query.get('text');
if (text) setWebTextCategory(text);

const all = { ...surfaces, gallery: Gallery };
for (const [name, component] of Object.entries(all)) AppRegistry.registerComponent(name, () => component);

const name = query.get('surface') ?? 'gallery';
AppRegistry.runApplication(name in all ? name : 'gallery', {
  rootTag: document.getElementById('root'),
  initialProps: { route: query.get('route') ?? '', first: query.get('first') ?? '' },
});
