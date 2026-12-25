// Every surface the app can show, by the name Swift asks for (`AppTab` in RootView.swift). The
// app's entry (`index.js`) and the web render (`index.web.js`) both register this set.
import type { ComponentType } from 'react';

import { ProofPage } from './proof/ProofPage';
import { HomeSurface } from './screens/home';
import { Notes } from './screens/notes';
import { Settings } from './screens/settings';
import { Shortcuts } from './screens/shortcuts';
import { Vocabulary } from './screens/vocabulary';

export const surfaces: Record<string, ComponentType<any>> = {
  home: HomeSurface,
  notes: Notes,
  vocabulary: Vocabulary,
  shortcuts: Shortcuts,
  settings: Settings,
  proof: ProofPage,
};
