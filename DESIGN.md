# TalkMate Design

Follow these rules for all TalkMate UI work. Use the shared rules by
default. The setup and iOS sections take precedence for those screens.
Desktop measurements are in CSS pixels. On iPhone and iPad, use points
for layout and the iOS text styles for type. Ask Anshy before changing
an approved rule.

On desktop, use the shared tokens in `src/styles/theme.css` for colours
and shadows, `src/styles/typography.css` for fonts,
`src/styles/tailwind-theme.css` for type styles and corners, and
`src/styles/motion.css` for motion. Keep these values out of individual
components.

For new and updated UI, follow this guide wherever the current app differs.
If a style is missing, define it in the shared theme for that platform.
Where the guide is silent, preserve the app's layout, control sizes, content,
artwork, interactions, accessibility and responsive behaviour. Check new
and changed controls in both themes, including focus and disabled states.

## Keep it simple

Our aim is to reduce the end user's cognitive load. When designing UI, make
the intention clear at a glance. Show only what people need, nothing extra.
If a screen works without something, leave it out.

## Non-blocking UX and latency hiding

Let people start as soon as it’s safe. Prepare in the background while
they work. Show a wait only when the next step depends on it. If something
fails, keep their work and give them a way to recover.

## Typography

- Use **Inter** for the interface, including banner headings. The desktop
  app ships a static file per weight in `src/assets/fonts/` for consistent
  rendering on macOS, Windows and Linux.
- Fallback stack: `-apple-system, system-ui, "Segoe UI", Helvetica, Arial`.
- Numbers that line up in columns use `tabular-nums`.
- Keep Newsreader italic on “Mate” in the wordmark. Setup has its own
  typography below.
- Sign-in verification codes use Inter with tabular figures and 0.12em
  letter spacing on both platforms. Use 28px semibold on desktop and
  20pt medium on iPhone and iPad, scaling with Dynamic Type.
- Reserve monospace for code and diagnostic logs.

### Desktop text styles

| Use                                   | Size / line height | Weight | Letter spacing |
| ------------------------------------- | ------------------ | ------ | -------------- |
| Page and banner headings              | 26 / 32px          | 600    | −0.015em       |
| Section headings, including Settings  | 22 / 28px          | 600    | −0.012em       |
| A Pairing Code beside its QR code     | 20 / 26px          | 600    | 0.1em          |
| A Pairing Code on its own             | 38 / 48px          | 600    | 0.1em          |
| Dialog and card headings              | 17 / 24px          | 500    | −0.008em       |
| Feature titles                        | 15 / 22px          | 600    | 0              |
| Body text and dictations              | 15 / 22px          | 400    | 0              |
| Regular buttons                       | 15 / 22px          | 500    | 0              |
| Menus and setting names               | 14 / 20px          | 400    | 0              |
| Navigation and compact buttons        | 14 / 20px          | 500    | 0              |
| Setting explanations, supporting copy | 13 / 18px          | 400    | 0              |
| Small text                            | 12 / 16px          | 400    | 0              |
| Times and counts in small text        | 12 / 16px          | 500    | 0              |
| Small group labels                    | 12 / 16px          | 600    | 0              |

On desktop, use 32px semibold tabular figures with −0.015em spacing for
the large word counts on Home. Keep the existing columns and control heights.

Choose the style by purpose. Use 13px regular for supporting text and
14px medium for compact controls. Use 12px regular for short labels and
legends where space is tight. Keep 12px semibold for group labels.
Use whole pixels for UI text sizes. Preserve the 11px graph labels,
setup typography, key caps and formatting inside notes.

## Names and wording

- Use sentence case for titles, menus and buttons, except feature names. A
  dialog's or sheet's title matches the button that opens it, and the sidebar
  uses the page's name.
- Say Vocabulary, Shortcuts, and Hotkeys for keyboard shortcuts. Messages use
  everyday words.

## Settings rows

Show small print only where it prevents a mistake. Keep it visible directly
below the setting name, in secondary text, and let the line heights provide
the gap. Reserve tooltips for separate actions such as icon buttons.

Give rows with explanations 12px of padding above and below the text.
Keep 20px between the text and the trailing control. Centre the control
vertically and let the text wrap. Keep the existing compact height for
plain rows. In a group, inset the rows and dividers by 16px on each side.
Dropdowns and fields in a column share one width, so they start and end on
the same lines: 172px, or 188px for the hotkey fields. Buttons on device rows
fit their label. A section's Add button sits beside its heading.

In the narrow desktop Cleanup model menu, stack the Speed label and
explanation above the Normal and Fast choices. Explain what Fast is billed
to when that's apart from the plan, and the reason when it's disabled. Fast
that's part of a plan needs no explanation. Associate an explanation with
the control for screen readers. These menu choices use 12px medium to fit
the available width.

## Corners

Use the table to pick the radius. For nested surfaces without a listed
size, give the inner surface a smaller radius than its container.

| Token          | Size  | Use                                                                                          |
| -------------- | ----- | -------------------------------------------------------------------------------------------- |
| `rounded-xs`   | 4px   | Key caps, tags, checkboxes, graph bars, streak cells                                         |
| `rounded-sm`   | 5px   | Sidebar rows, menu rows, list rows                                                           |
| `rounded-md`   | 8px   | Buttons, text fields, search boxes, dropdowns, shortcut boxes, menus, icon buttons, tooltips |
| `rounded-lg`   | 12px  | Cards, lists, grouped settings, toast notifications                                          |
| `rounded-xl`   | 16px  | Dialogs, banners, the main panel                                                             |
| `rounded-full` | round | Toggles, badges, status dots, progress bars                                                  |

- Do not use sizes between these steps.
- Also round: the light and dark switch in Settings, and the floating
  dictation capsule and TalkMate Bar with the round buttons inside them.

## Buttons

- Standalone buttons are flat with **8px corners** (`rounded-md`) and
  weight 500 labels. Reserve round buttons for the exceptions listed
  under Corners and in the platform sections. Clickable rows and menu
  items keep their row shape.
- On desktop, regular buttons use `text-button`, a 36px minimum height
  and 20px side padding. Compact buttons use `text-caption`, a 30px
  minimum height and 12px side padding.
- Primary buttons use the action colour. Outlined secondary buttons use
  the raised fill and a strong hairline. Danger buttons use red.
  Use at most one primary button per screen or dialog.
- The lists in Notes, Vocabulary and Shortcuts have no
  primary button. Their "New note", "New word" and "New shortcut" buttons
  are secondary, with a plus icon. In the desktop note editor, Copy is
  the primary action.
- On desktop Home, the hero says TalkMate is paused and holds Resume.
  Every other desktop screen shows the pause banner, with a compact
  outlined secondary button for Resume. Use the same button for toast
  actions such as Undo and Try again.
- In What's New, Next or Got it is always the primary button, bottom right.
  A new model's Download is secondary, beside its name.
- On press, scale a standard button down slightly (`active:scale-[0.97]`).

## Desktop collection pages

Every page, Home included, has the same side margins: 44px, or 24px in a
narrow window.

Put the tool row above the list and below any promo banner. Show the count
on the left and quiet 32px icon buttons on the right for search and sort.
The search icon opens a search box in the row. Hide the whole row until the
page has an item, but keep it when a search finds nothing. Home shows its
search and heading the same way, once there's history.

Lead a row with the word or the phrase you say. Shortcuts keep their
arrow on desktop and in the iOS app. Everywhere else, the keyboard and Bar
Menu included, the rest goes on a second, muted line.

When a one-line preview holds several lines, join a note's lines with a
middle dot. Mark the line breaks in a Shortcut's text with ↵, because
they are part of what it types. The phone does the same.

## Text fields

- Text fields, search boxes and dropdown triggers have **8px corners**
  (`rounded-md`), the same as the buttons.
- Dropdowns in settings rows are 34px high, with their text 12px from the
  edge.
- At rest, use the field fill with a 1px inset hairline (`border-strong`).
- On desktop, use the shared `fieldChrome` style. On focus it draws a 1px
  inset accent line and a soft 3px glow. Keep the keyboard outline in
  high contrast mode where the glow may disappear.
- Desktop Home search uses the same 32px height as collection search. Wrap
  the icon and input together in `fieldChrome`. Keep the 15px text and the
  current input width.
- Place field labels above the field in secondary text. On desktop, use
  `text-caption` at weight 500.
- The word and shortcut editors start with the plain fields and share one
  misspellings switch below them. When it's on, misspellings stack on the left
  with an arrow to the word or phrase on the right, which stays put while
  boxes come and go. The list scrolls after four; on iPhone, a new
  word shows two at a time to leave room for the keyboard.
- In the shortcut editor, a muted keyboard icon at the end of the phrase opens
  the "When I type" field. Show it only once the phrase has text.

## Depth and motion

- Keep cards and grouped settings flat with a 1px hairline. Leave the
  background visible through a black overlay behind dialogs, 50% in
  light mode and 70% in dark mode.
- Give floating surfaces a half-pixel edge at 12%. The shadows below
  use `#1c1c1c` in light mode and black in dark mode. All offsets and
  lengths are in pixels, with no horizontal offset.

| Surface                | Vertical offset / blur / spread | Light opacity | Dark opacity |
| ---------------------- | ------------------------------- | ------------- | ------------ |
| Dialog                 | 20 / 32 / −5 and 8 / 12 / −6    | 10%, 10%      | 56%, 36%     |
| Menu, tooltip or toast | 2 / 6 / 0 and 10 / 24 / 0       | 10%, 10%      | 32%, 36%     |
| Switch thumb           | 1 / 2 / 0                       | 12%           | 32%          |

Keep TalkMate's motion. A desktop dialog rises 6px from 97% scale over
220ms while its backdrop fades in over 180ms. Both leave in 150ms.
Respect reduced motion and preserve the existing press and hover feedback.

## Floating cards

- Cards with TalkMate's mark share one layout: mark and close button on top,
  with a centred title or request between them if there is one, text below,
  buttons bottom right.
- Vocabulary notices and "Something went wrong" are one-line toasts with their
  buttons and the time left. They follow light and dark mode, with no logo, ✕
  or green. A failure whose recording couldn't be saved has no countdown and
  stays.
- Once a copy or a save is done, its card or menu leaves at once and a toast in
  its place says so for two seconds: a tick and a word or two, 40px high, with
  no button and no countdown. A copy that fails gives the toast a red icon and
  Try again, and it waits. In the app's window the same toast shows at the
  bottom centre, a dialog stays open under it, and the Copy button keeps its
  icon.
- On iPhone and iPad the toast is 48px high with a green tick. It sits where
  the Undo banner does, or above that banner. In the keyboard it is a pill as
  wide as its words.
- Escape closes cards and failure toasts. Toasts that appear unasked while the
  user types, such as a learned word or misspelling or the notice that this
  computer took over, leave Escape alone and only time out.
- Floating cards grow with their text and stay clear of the window's edges.
- A request takes up to two lines; the edit button shows the rest. The Copy
  Fallback Modal shows up to six lines, then fades and scrolls.
- In both capsules ✓ uses the primary action colour and ✕ the raised shade
  with a hairline. Both are at least 28px.

## Sidebar selection

This covers the desktop and iPad sidebars.

- Show selection with a neutral grey tile and primary text and icon.
  Omit the marker bar.
- Unselected items have muted labels and icons. Keep their background
  clear at rest and preserve the hover and focus feedback.

## Colour

- Light mode uses neutral greys and white. Dark mode keeps TalkMate's warm
  near-black surfaces and cream text.
- Primary actions use ink in light mode and cream in dark mode. Desktop
  switches use the original ink and cream in reverse pairs.
- In the round theme selector in desktop Settings, use the primary action
  colours for the selected side. Use an ink fill with a white icon in light
  mode and a cream fill with a dark icon in dark mode.
- Use green for success, including the tick in a success toast in the corner
  of the app's window. The tick of a copy or save toast is ink or cream. Use
  amber for warnings and red for errors and destructive actions. The graphs
  and Voice Ring have their own colours.

| Status  | Light     | Dark      |
| ------- | --------- | --------- |
| Success | `#1a8f34` | `#4cc764` |
| Warning | `#dd5b00` | `#ff9a4d` |
| Error   | `#d4332f` | `#ff7369` |

- **Layers.** The sidebar and window frame are tinted. The main panel is
  the lightest part in light mode and the darkest part in dark mode.
  Cards sit on the panel a step toward the sidebar's shade.
- **Tinted cards** (the raised shade): the Home stat cards, grouped
  settings, menus and secondary buttons.
- **Lists are not tinted.** The Home history list and the lists on Notes,
  Shortcuts and Vocabulary use the main panel's shade with a
  hairline border, in both modes. Use the shared `RowCard` for a new list.
- **Faint details.** Reserve the desktop faint colour (`--color-text-whisper`) for
  decorative details directly on the main panel. Use muted for quiet
  labels and icons on tinted cards, sidebars and rows with a hover fill.
  This includes info icons. Keep explanatory text in the secondary colour.
- Use muted arrows in Shortcuts rows, including on hover.

Light ink is `#1c1c1c`. Percentages describe opacity over the actual
surface below. Use the shared secondary text colour on both platforms.
In light mode, apply the 68% opacity to the ink itself, including on
tinted surfaces. In dark mode, use the solid colour in the table.

### Desktop colours

| Role                            | Light             | Dark      |
| ------------------------------- | ----------------- | --------- |
| Canvas (sidebar, window)        | `#f5f5f5`         | `#201d1d` |
| Surface (main panel)            | `#ffffff`         | `#171414` |
| Raised cards                    | 6% ink over white | `#201d1d` |
| Dialogs                         | `#ffffff`         | `#201d1d` |
| Text fields                     | `#ffffff`         | `#110e0e` |
| Text fields in dialogs          | `#ffffff`         | `#171414` |
| Hover                           | 5% ink            | `#282424` |
| Sidebar selection               | 8% ink            | `#322e2e` |
| Text, primary                   | `#1c1c1c`         | `#fdfcfc` |
| Text, secondary                 | 68% ink           | `#d4d0d0` |
| Text, muted                     | `#6b6b6b`         | `#a8a5a5` |
| Faint detail                    | `#808080`         | `#868282` |
| Hairline                        | 12% ink           | 10% white |
| Strong field and button outline | 24% ink           | 22% white |
| Primary action                  | `#1c1c1c`         | `#fdfcfc` |
| Text on primary action          | `#ffffff`         | `#201d1d` |
| Desktop switch on               | `#201d1d`         | `#fdfcfc` |
| Desktop thumb on                | `#fdfcfc`         | `#201d1d` |
| Switch off                      | 12% ink           | `#4a4545` |

## Dark banners

- The Home and promo banners stay near-black in both modes. The backdrop
  photo shows through a black scrim so the text stays readable.
- Text on a dark banner is cream (`#fdfcfc`).

## Graphs

Use green for the Home week bars and streak grid. In the week bars, today is
strong green and every other day with words is soft green. Inactive is only for
days with none. Keep the existing layout, activity thresholds, the streak
grid's intensity levels and the outline on today.

In Usage, show costs with two decimals. Below one cent, show up to four.

| Role              | Light            | Dark      |
| ----------------- | ---------------- | --------- |
| Graph, strong     | `#10ab61`        | `#4cc764` |
| Graph, soft       | `#14c16f` at 14% | `#2b6e3a` |
| Inactive bar      | 8% ink           | `#3a3535` |
| Empty streak cell | 5% ink           | `#2f2b2b` |

## Voice Ring

- The Voice Ring has three thin strands in **citron** (`217, 232, 90`),
  **mint** (`127, 227, 180`) and **teal** (`42, 167, 161`).
- These three colours belong to the voice. Use them only for the ring and
  for the small voice details in the setup assistant. Never for buttons,
  text or structure.

## Update prompt

The prompt for a ready update shows the Hillside picture
(`meadow-welcome.webp`) edge to edge at the top, from the hilltops down to
the daisies. Below it, centred: "Update available" and the buttons. No
version number, list of changes or animation in the picture, and the
picture is not dimmed in dark mode.

- **Desktop.** A 440px dialog. "Not now" is a quiet text button, then the
  primary "Update & restart". No button starts focused.
- **iPhone.** A bottom sheet. "Update now" then "Not now", stacked at full
  width.
- **iPad.** A centred dialog with the two buttons side by side.

It never interrupts a dictation or setup, and never covers another dialog
or sheet. "Not now" hides it for seven days for that version, or one day
when the version is urgent. On desktop it only hides the prompt: the
update still installs when TalkMate quits, unless "Automatic updates" is
off in Settings. The other update states (checking, up to date, failed,
downloading) keep the plain dialog.

## First-run setup

Preserve the app's responsive layout, permissions, downloads, practice
steps and recovery paths.

- **Desktop.** The setup assistant and the All set dialog follow the
  app theme, including system appearance. Use the same surfaces, text
  and controls as the rest of the app. Dim the artwork in dark mode
  and keep the picnic image clear of the greeting.
  Retain the Meadow illustrations, butterfly and responsive Fraunces
  headings with italic emphasis. Keep the existing setup-specific
  corners, controls and animations. Home behind All set uses the selected
  app theme.
- **iPhone and iPad.** Setup stays dark over the existing photo. Keep
  cream accents, Inter with Newsreader italic emphasis, the hand-drawn
  underline and the distinction between spoken and cleaned-up text.
  Leave system permission prompts and keyboard demonstrations native.
  Main and glass buttons fill the layout's width. Give them a minimum
  height of 54pt, 8pt corners and 17pt medium labels. Keep the cream
  primary fill and the existing text links.

## iPhone and iPad

The iOS app uses the same font, corners, colours, banners and graphs.
Use `ios/AppScreens/src/theme/` for React Native screens and
`ios/TalkMateApp/Screens/Theme.swift` for Swift views. Keep their values
in sync.

Use these default sizes for custom iOS headings and counts. Scale them
with Dynamic Type. Keep the existing Inter styling. A navigation bar's
large title is a page title. Leave the rest of the navigation and tab bars
at their native size.

| Use                                 | Size | Weight |
| ----------------------------------- | ---- | ------ |
| Page titles                         | 26pt | 600    |
| Home banner heading and word counts | 28pt | 600    |
| Promo banner headings               | 22pt | 600    |
| Delete dialog heading               | 24pt | 500    |
| Streak and Usage section headings   | 20pt | 500    |
| Usage total                         | 34pt | 500    |

- **Field labels.** Use 14pt medium secondary text above fields, scaling
  with Dynamic Type. This includes "When I say" and "Insert this instead"
  in the shortcut editor. Keep group labels and error text unchanged.
- **Editors.** The app’s word and shortcut editors use the desktop layout
  and its keyboard icon.
- **Streak grid.** Use 4pt corners for the cells.
  Keep the five-week layout and today's outline, which follows the cell's
  corners. Follow the Graphs table for empty cells in both modes.
- **Layers.** Use page `#f5f5f5` with cards `#ffffff` in light mode and
  page `#171414` with cards `#201d1d` in dark mode.
  On iPad the sidebar and the page share one shade.
  There is no rounded main panel.
- **Faint text is not used.** The page is tinted, so the quietest text is the
  muted shade.
- **Page titles.** At the default text size every title fits at 26pt beside
  its button, so none is shrunk to fit.
- **Switches.** On iPhone and iPad the on colour is ink in light mode and
  cream in dark mode, as on desktop.
- **Apple's parts stay Apple's.** Preserve Dynamic Type, platform navigation,
  native control sizes and system gestures. The tab bar, switches and
  avatar stay round. Buttons keep a 44pt tap area, even when they look smaller.
- **Collection pages** (Notes, Vocabulary, Shortcuts).
  Keep the title and its "New …" button on one line. On iPhone shorten
  the button to "New" where needed. Below any promo banner, let the boxed
  search field fill the space beside the 44pt sort tile. Show the count
  as a small label above the list.
- **Search and text entry.** Every search box, the keyboard's included, has a
  magnifier, a clear button and readable prompt text. Carets and selections
  use TalkMate's accent, never system blue.
- **iPad.** A single column of rows is centred in the page.
- **The TalkMate keyboard.** It looks like the iPhone's own keyboard: the
  same key shape, Apple's font on the keys and suggestions, and the
  background iOS draws behind every keyboard. On iPhone and iPad, use
  Apple's light and dark keys on the letters, numbers and symbols pages.
  Search, Go, Send and other actions are blue with white icons when enabled.
  Standalone keyboard actions use the Cancel Button's key-coloured
  circle and high-contrast icon. Use the same 36-point circle, 24-point
  icon box and 44-point tap area for Talk, Options, Send, Close, Search
  and Filter. Keep the accent for Done and an active filter. Talk and
  Options sit 17 points from the top and sides. On a portrait iPhone,
  count the 17 points iOS sometimes draws above the keyboard toward
  that top margin. Keep the keys in place. Word suggestions start beside
  Options and emoji beside Talk. Left-handed mode mirrors the Keyboard Bar
  and the top of the Dictation Screen. Controls inside fields
  and emoji categories keep their compact icons.
  Talk uses Apple's waveform symbol. Use Apple's 17pt semibold SF Symbols
  for Options (four outlined squares, `square.grid.2x2`), Done (`checkmark`),
  Retry (`arrow.clockwise`) and Open TalkMate (`arrow.up.right.square`).
  Centre them at their native size, like Close and Cancel (`xmark`), Search
  and Filter. Replace the grid with ✕ when the Options Menu or Dictation
  Screen opens. Swap the icons without rotating them or moving the circle.
  Emoji and emoji search use the same Close Button as Recents.
  Recents and Shortcuts replace the keys. Both have ✕ at the left to
  return to typing and Search at the right. In Recents the filter sits
  beside Search. Options and Filter open matching dropdowns below their
  buttons. A checkmark identifies the selected filter. Show the source
  icon and time in the list only. Keep the hold menu and swipe to delete
  in Recents.
  In the Shortcuts list, tap the copy icon on the right to copy the full
  replacement and show “Copied”. Give it a separate 44-point tap area.
  Tap the rest of the row to insert. Add, edit and delete shortcuts in
  the app. Shortcuts have no hold menu or swipe action on the keyboard.
  Search shares the keyboard's height with the keys and a horizontal
  strip of live matches. On iPhone and iPad, swipe down between the top
  buttons on any keyboard screen to hide the keyboard. Keep the iPad's
  Hide keyboard key.
  The Dictation Screen shows the waveform bars, not the Voice Ring.
