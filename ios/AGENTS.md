# TalkMate for iOS

For iOS terminology, `ios/GLOSSARY.md` takes precedence over the shared glossary.

## Build and test

- Add the `ios` label to PRs that change Swift, the bridge or the native side of the screens so the full app and keyboard tests run before merge.
- For screen changes, run `bun run typecheck` and `bun test` in `ios/AppScreens/`.
- For direct Xcode builds, run `bash ios/Scripts/prepare-lingoboard.sh` on a fresh checkout or after updating Xcode or the keyboard model.
- Before building directly in Xcode, run `ios/Scripts/build-bridge.sh` after changes to `core/` or `ios/Bridge/` and `ios/Scripts/build-screens.sh` after changes to `ios/AppScreens/`. Run both on a fresh checkout.
- Add new Swift files for the app or keyboard to `ios/TalkMate.xcodeproj/project.pbxproj` by hand.

## Screens in React Native

- Keep `TalkMateScreens` out of the keyboard. Route all interaction between Swift and React Native through `ios/TalkMateApp/ScreenHost/`.
- Changes to `ScreenHost`, `ios/AppScreens/contract/bridge.ts` or `ios/Packages/TalkMateScreenContract/` change the runtime version. Only new builds can receive the resulting JavaScript updates.
- To preserve delayed loading, reference `TalkMateScreens` types only inside function bodies and store results as UIKit types. Give each new screens framework its own `-delay_framework` flag in `SCREENS_LDFLAGS`.
- Add each new page to `ios/Scripts/screens-proof/routes.txt`.
- Update `ios/Resources/Notices/Screens-LICENSES.txt` when adding or removing a package shipped with the screens.

## Releases

- Keep the app and keyboard versions and build numbers in sync. A version bump does not authorize a release.
- Only when Anshy explicitly requests a preview, publish through TestFlight using `ios/Scripts/testflight.sh` on clean `main` after the release PR merges.
- Only when Anshy explicitly requests an App Store release, release the latest version unless a specific version is requested.
- If the latest version on remote `main` differs from the latest TestFlight preview, confirm which one to release before proceeding.
