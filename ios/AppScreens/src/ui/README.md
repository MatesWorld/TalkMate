# Writing a screen

The screens are React Native inside the iPhone app. Swift keeps the tab bar and does all the
work; a screen draws what Swift sends and tells Swift what the user did.

## The rules

- **Draw with the kit.** Everything shared is in `src/ui` and takes its looks from `src/theme`.
  Use `Txt` for all text, `Icon` for icons, `Press` for anything tappable. No colour, corner
  or font is written in a screen: take `palette.…`, `corner.…`, `sans(…)` and `heading(…)`.
  `DESIGN.md` decides how things look.
- **Ask Swift for everything.** `useSnapshot('settings.get', { changed: 'settings.changed' })`
  gives a value and keeps it current. `useBridge().call('settings.set', { patch })` changes it.
  A screen never makes a network request (lint stops it) and never holds a secret.
- **Words and layout are yours; logic is Swift's.** Swift sends titles, sizes and error codes
  ready to show. If a method is missing, ask the CONTRACT owner; do not edit `contract/`.
- **One surface per tab, one file of routes.** A surface is made with `surface(name, routes,
  root)`, which handles the first values, the page the app asks to open, `app.ready` and the
  Try again message. A route is a `page(…)` (pushed, with a back swipe) or a `sheet(…)` (half
  height, drags to full). Open one with `useNav<Routes>().open('name', params)`.
- **Start a page with `Screen`** (canvas, scrolling, readable width on iPad, Undo banner). A
  sheet's body is `EditorSheet` or `Sheet`.
- **Say when something is done** that the page does not show by itself, such as a copy:
  `useToast()('Copied')`. A sheet that closes shows its toast on the page under it.
- **Until the first value arrives** return `<LoadState of={[snapshot]} />`.
- **Text size.** Type grows by itself. Where the Swift screen changes layout at accessibility
  sizes, read `useTextSize().accessibility`. Where it stops growing
  (`.dynamicTypeSize(...x)`), pass `cap="x"` to `Txt` and `Icon`.
- **VoiceOver.** Port every `accessibility…` modifier of the Swift screen: labels, headers
  (`accessibilityRole="header"`), hidden decoration, selected and disabled states.
- **A button in a column fills the column.** Give the column `alignItems` when the button
  should fit its label, or pass `wide` when it should fill.
- **Menus** come only from `Menu` (a real iOS menu). Alerts are `Alert.alert`; a delete that
  Undo cannot take back is `ui.confirmDelete`.

## An example

```tsx
import type { SettingsPatch } from '../../../contract/bridge';
import { useBridge, useSnapshot } from '../../bridge';
import { page, useNav } from '../../nav';
import type { Routes } from '../../nav';
import { AccentSwitch, LoadState, NavRow, Screen, SettingsCard, surface } from '../../ui';

type SettingsRoutes = { overview: undefined; dictation: undefined };

function Overview() {
  const nav = useNav<SettingsRoutes>();
  const settings = useSnapshot('settings.get', { changed: 'settings.changed' });
  if (!settings.data) return <LoadState of={[settings]} />;
  return (
    <Screen gap={24}>
      <SettingsCard>
        <NavRow icon="mic" title="Dictation" value={settings.data.speechTitle} onPress={() => nav.open('dictation')} />
      </SettingsCard>
    </Screen>
  );
}

function Dictation() {
  const bridge = useBridge();
  const settings = useSnapshot('settings.get', { changed: 'settings.changed' });
  if (!settings.data) return <LoadState of={[settings]} />;
  const set = (patch: SettingsPatch) => void bridge.call('settings.set', { patch });
  return (
    <Screen gap={24}>
      <SettingsCard title="Sending">
        <AccentSwitch label="Auto-send" value={settings.data.autoSend} onChange={(autoSend) => set({ autoSend })} />
      </SettingsCard>
    </Screen>
  );
}

const routes: Routes<SettingsRoutes> = { overview: page(Overview, { header: false }), dictation: page(Dictation, { title: 'Dictation' }) };
export const Settings = surface('settings', routes, 'overview');
```

Then put it in `index.js` in place of the tab's placeholder: `settings: Settings`.

## Checking your work

- `bun run typecheck`, `bun test`, `bun run lint`.
- `bun run screenshots` draws every surface in a browser with answers from
  `contract/examples.json`: add your pages to `views` in `scripts/screenshots.mjs` and your
  surface to `src/surfaces.ts`, then look at the pictures in light, dark and the largest text.
  A browser proves layout, wording and tokens only. Native stacks, sheets, menus, the fonts
  as iOS sets them and VoiceOver are checked on the Mac and on a phone.
- `src/gallery/Gallery.tsx` shows every component in use.
