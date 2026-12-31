# TalkMate for iOS

For iOS terminology, `ios/GLOSSARY.md` takes precedence over the shared glossary.

## Build and test

- PRs run the screen checks on Linux. For typing changes, run `scripts/mac-check.sh ios/Scripts/check.sh --keyboard` on a Mac to check autocorrect accuracy and clean words. For other native changes, run focused tests locally. The full `ios` workflow is available on demand.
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
- Check App Store Connect for the current version and latest build number before preparing a release PR. A version or build number change on `main` starts the full `ios` workflow. If the approved commit has no full check, run that workflow on `main` first.
- After the release PR merges, use the full approved merge commit on clean `main` on the signing Mac. Run `ios/Scripts/testflight.sh --check-only <commit>` to check readiness without building or uploading.
- Only when Anshy explicitly requests a preview, run `ios/Scripts/testflight.sh <commit>`. Confirm Apple finished processing the build and made it available to the internal testers.
- Only when Anshy explicitly requests an App Store release, select the tested TestFlight build in App Store Connect for review. Use manual release after approval and phased automatic updates for version updates.
- If the latest version on remote `main` differs from the latest TestFlight preview, confirm which one to release before proceeding.
- Screen updates are separate from desktop and TestFlight releases. Anshy signs and publishes them from the Mac. See `AppScreens/keys/README.md`.
