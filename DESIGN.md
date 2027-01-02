# TalkMate Design

Follow these visual rules for TalkMate UI work. Desktop uses CSS pixels; iPhone and iPad use points and Dynamic Type. Ask Anshy before changing an approved rule.

On desktop, use the shared tokens in `src/styles/theme.css` (colours, shadows), `src/styles/typography.css` (fonts), `src/styles/tailwind-theme.css` (type styles, corners), and `src/styles/motion.css` (motion). On iOS, use `ios/AppScreens/src/theme/` for React Native and `ios/TalkMateApp/Screens/Theme.swift` for Swift, keeping them in sync. Keep raw values out of individual components.

Where this guide is silent, match the existing screens in code and check both light and dark themes (including focus and disabled states). If this guide conflicts with active code, trust the code and update this file.

## Simplicity and copy

- Reduce cognitive load. Make intention clear at a glance; if a screen works without something, leave it out.
- Do not add subtitles, helper text, warnings, or obvious privacy disclaimers by default. Show small print only where it prevents a real mistake, placed directly below the control in secondary text. Reserve tooltips for icon-only actions.
- Use sentence case for titles, menus, and buttons (except feature names). Use everyday words. A dialog or sheet title matches the button that opens it, and the sidebar matches the page title.

## Non-blocking UX

Let people start as soon as it is safe. Prepare in the background while they work. Show a wait only when the next step depends on it. If something fails, keep their work and offer recovery.

## Typography

- Use **Inter** for UI text. Desktop ships static font weights in `src/assets/fonts/`. Fallback stack: `-apple-system, system-ui, "Segoe UI", Helvetica, Arial`.
- Use `tabular-nums` for aligned numbers. Keep **Newsreader italic** on "Mate" in the wordmark, and reserve monospace for code and diagnostic logs.
- Verification codes use Inter tabular figures with `0.12em` letter spacing (28px semibold on desktop, 20pt medium on iOS).
- Use whole pixels for desktop UI text sizes.

### Desktop text styles

| Use                                        | Size / line height    | Weight          | Letter spacing |
| ------------------------------------------ | --------------------- | --------------- | -------------- |
| Page and banner headings                   | 26 / 32px             | 600             | −0.015em       |
| Section headings (including Settings)      | 22 / 28px             | 600             | −0.012em       |
| Pairing Code beside QR / on its own        | 20 / 26px · 38 / 48px | 600             | 0.1em          |
| Dialog and card headings                   | 17 / 24px             | 500             | −0.008em       |
| Feature titles                             | 15 / 22px             | 600             | 0              |
| Body text and dictations                   | 15 / 22px             | 400             | 0              |
| Regular buttons                            | 15 / 22px             | 500             | 0              |
| Menus and setting names                    | 14 / 20px             | 400             | 0              |
| Navigation and compact buttons             | 14 / 20px             | 500             | 0              |
| Supporting copy (when needed)              | 13 / 18px             | 400             | 0              |
| Small text / times & counts / group labels | 12 / 16px             | 400 / 500 / 600 | 0              |

Large Home word counts use 32px semibold tabular figures with −0.015em spacing.

### iOS custom text sizes (scale with Dynamic Type)

| Use                                        | Size | Weight |
| ------------------------------------------ | ---- | ------ |
| Usage total                                | 34pt | 500    |
| Home banner heading and word counts        | 28pt | 600    |
| Page titles                                | 26pt | 600    |
| Delete dialog heading                      | 24pt | 500    |
| Promo banner headings                      | 22pt | 600    |
| Streak and Usage section headings          | 20pt | 500    |
| Field labels (secondary text above fields) | 14pt | 500    |

## Corners

Pick from this scale only—never values in between. Give nested inner surfaces a smaller radius than their container.

| Token          | Size  | Use                                                                          |
| -------------- | ----- | ---------------------------------------------------------------------------- |
| `rounded-xs`   | 4px   | Key caps, tags, checkboxes, graph bars, streak cells                         |
| `rounded-sm`   | 5px   | Sidebar rows, menu rows, list rows                                           |
| `rounded-md`   | 8px   | Buttons, text fields, search boxes, dropdowns, menus, icon buttons, tooltips |
| `rounded-lg`   | 12px  | Cards, lists, grouped settings, toasts                                       |
| `rounded-xl`   | 16px  | Dialogs, banners, desktop main panel                                         |
| `rounded-full` | round | Toggles, badges, status dots, progress bars, theme switch, floating capsules |

## Buttons, fields, and settings rows

- **Buttons:** Flat, 8px corners (`rounded-md`), weight 500, subtle press scale (`active:scale-[0.97]`). Desktop regular: `text-button`, 36px min-height, 20px side padding; compact: `text-caption`, 30px min-height, 12px side padding. At most one primary button per screen or dialog. Primary uses the action colour; secondary uses raised fill + strong hairline; danger uses red.
- **Text fields & dropdowns:** 8px corners (`rounded-md`), 1px inset hairline (`border-strong`), labels placed above in secondary text. Desktop uses shared `fieldChrome` (keep keyboard outline in high contrast mode) and 34px dropdown height with 12px side inset.
- **Settings rows:** Grouped rows and dividers inset 16px on each side. Rows with supporting text get 12px top/bottom padding and 20px gap to the trailing control. Align column controls to shared widths (desktop: 172px, or 188px for hotkey fields).
- **Desktop page layout:** 44px side margins (24px in narrow windows). Sidebar selection uses a neutral grey tile with primary text/icon and no marker bar.

## Depth and motion

- Cards and grouped settings are flat with a 1px hairline. Dialog backdrops use black at 50% opacity (light) and 70% (dark).
- Floating surfaces have a 0.5px edge at 12%. Shadows use `#1c1c1c` (light) and black (dark), with zero horizontal offset:

| Surface                 | Y offset / blur / spread (px) | Light opacity | Dark opacity |
| ----------------------- | ----------------------------- | ------------- | ------------ |
| Dialog                  | 20 / 32 / −5 and 8 / 12 / −6  | 10%, 10%      | 56%, 36%     |
| Menu, tooltip, or toast | 2 / 6 / 0 and 10 / 24 / 0     | 10%, 10%      | 32%, 36%     |
| Switch thumb            | 1 / 2 / 0                     | 12%           | 32%          |

Desktop dialogs rise 6px from 97% scale over 220ms (backdrop 180ms) and leave in 150ms. Always respect reduced motion.

## Colour

- Light mode uses neutral greys and white (ink `#1c1c1c`); dark mode uses warm near-black surfaces and cream text (`#fdfcfc`).
- Primary actions use ink (light) and cream (dark). Use green for success, amber for warnings, red for errors/destructive actions.
- **Layers:** On desktop, the sidebar/window frame is tinted, the main panel is lightest (light) or darkest (dark), cards step toward the sidebar shade, and lists (`RowCard`) stay untinted with a hairline border. On iOS, pages are `#f5f5f5` / `#171414` and cards are `#ffffff` / `#201d1d` (no faint text on tinted iOS pages).
- **Dark banners** stay near-black in both modes with cream text over a dark scrim.
- **Voice Ring** colours—citron (`217, 232, 90`), mint (`127, 227, 180`), teal (`42, 167, 161`)—belong strictly to voice indicators, never buttons or UI structure.

### Status and graph colours

| Role                        | Light            | Dark                  |
| --------------------------- | ---------------- | --------------------- |
| Success                     | `#1a8f34`        | `#4cc764`             |
| Warning                     | `#dd5b00`        | `#ff9a4d`             |
| Error                       | `#d4332f`        | `#ff7369`             |
| Graph, strong               | `#10ab61`        | `#4cc764`             |
| Graph, soft                 | `#14c16f` at 14% | `#2b6e3a`             |
| Inactive bar / empty streak | 8% / 5% ink      | `#3a3535` / `#2f2b2b` |

### Desktop colours

| Role                                      | Light                                       | Dark                                          |
| ----------------------------------------- | ------------------------------------------- | --------------------------------------------- |
| Canvas (sidebar, window)                  | `#f5f5f5`                                   | `#201d1d`                                     |
| Surface (main panel)                      | `#ffffff`                                   | `#171414`                                     |
| Raised cards                              | 6% ink over white                           | `#201d1d`                                     |
| Dialogs                                   | `#ffffff`                                   | `#201d1d`                                     |
| Text fields / in dialogs                  | `#ffffff` / `#ffffff`                       | `#110e0e` / `#171414`                         |
| Hover / sidebar selection                 | 5% / 8% ink                                 | `#282424` / `#322e2e`                         |
| Text: primary / secondary / muted / faint | `#1c1c1c` / 68% ink / `#6b6b6b` / `#808080` | `#fdfcfc` / `#d4d0d0` / `#a8a5a5` / `#868282` |
| Hairline / strong outline                 | 12% / 24% ink                               | 10% / 22% white                               |
| Primary action / text on primary          | `#1c1c1c` / `#ffffff`                       | `#fdfcfc` / `#201d1d`                         |
| Switch on / thumb / off                   | `#201d1d` / `#fdfcfc` / 12% ink             | `#fdfcfc` / `#201d1d` / `#4a4545`             |

## iPhone and iPad conventions

- Preserve Apple conventions: Dynamic Type, native navigation/tab bars, system gestures, and 44pt minimum tap targets.
- Carets and text selections use TalkMate's accent, never system blue. On iPad, centre a single column of rows.
- The TalkMate keyboard matches the native iOS keyboard's keys, font, and backdrop. Use Apple's SF Symbols for keyboard controls and waveform bars (not the Voice Ring) on the Dictation Screen.
