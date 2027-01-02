# TalkMate for iOS

For iOS names, `ios/GLOSSARY.md` takes precedence over `GLOSSARY.md`.

## Build and test

- PRs run the screen checks on Linux. For typing changes, run `scripts/mac-check.sh ios/Scripts/check.sh --keyboard` on a Mac. For other native changes, run focused tests locally. Full suite: `scripts/mac-check.sh ios/Scripts/check.sh`.
- For screen changes, run `bun run typecheck` and `bun test` in `ios/AppScreens/`.
- For direct Xcode builds, run `bash ios/Scripts/prepare-lingoboard.sh` on a fresh checkout or after updating Xcode or the keyboard model.
- Before building directly in Xcode, run `ios/Scripts/build-bridge.sh` after changes to `core/` or `ios/Bridge/` and `ios/Scripts/build-screens.sh` after changes to `ios/AppScreens/` (run both on a fresh checkout).
- Add new Swift files for the app or keyboard to `ios/TalkMate.xcodeproj/project.pbxproj` by hand.

## Screens in React Native

- Keep `TalkMateScreens` out of the keyboard. Route all Swift ↔ React Native interaction through `ios/TalkMateApp/ScreenHost/`.
- Changes to `ios/TalkMateApp/ScreenHost/`, `ios/AppScreens/contract/bridge.ts`, or `ios/Packages/TalkMateScreenContract/` change the runtime version; only new builds can receive the resulting JavaScript updates.
- To preserve delayed loading, reference `TalkMateScreens` types only inside function bodies, store results as UIKit types, and give each new screens framework its own `-delay_framework` flag in `SCREENS_LDFLAGS`.
- Add each new page to `ios/Scripts/screens-proof/routes.txt`.
- Update `ios/Resources/Notices/Screens-LICENSES.txt` when adding or removing a package shipped with the screens.

## Releases

- Keep app and keyboard versions and build numbers in sync. A version bump does not authorize a release.
- Never start a TestFlight preview, App Store release, or screen update without Anshy's explicit request. When asked, follow `.agents/skills/ios-release/SKILL.md`.
