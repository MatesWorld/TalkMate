# TalkMate for iOS

The root `AGENTS.md` applies here too. For iOS terminology, `ios/GLOSSARY.md` takes precedence over the shared glossary.

## Build and test

- Run the affected tests while editing. For example, use `scripts/mac-check.sh swift test --jobs 4 --package-path ios/Packages/TalkMateStorage --scratch-path ios/.build-support/storage-tests --filter <test>` when its dependencies are ready.
- Leave the full iPhone build, simulator app and keyboard tests to the `ios` workflow, which runs on GitHub's Macs after a merge to `main`. A PR runs only the screens' typecheck and tests, on Linux. When a PR changes Swift, the bridge or the screens' native side, add the `ios` label to it so the Mac check runs before it merges. To reproduce locally on a Mac with an iOS 26 or newer simulator runtime, run `scripts/mac-check.sh ios/Scripts/prepare-llama.sh` on a fresh checkout, then `scripts/mac-check.sh ios/Scripts/check.sh` from the repo root.
- `ios/Scripts/install-on-iphone.sh` builds this checkout as it would ship and installs it on the iPhone connected to the Mac, over the TalkMate that is there.
- Before building directly in Xcode, run `ios/Scripts/build-bridge.sh` on a fresh checkout or after changing `core/`, and `ios/Scripts/build-screens.sh` on a fresh checkout or after changing `ios/AppScreens/`.
- `build-screens.sh` needs Node 22 or later, bun and CocoaPods on the Mac. It installs none of them.

## Screens in React Native

- `ios/AppScreens/` is an Expo project that builds into the `TalkMateScreens` package. Only the app links it; the keyboard never does, and `check.sh` fails if it does.
- Swift reaches it only from `ios/TalkMateApp/ScreenHost/`. Everything JavaScript can call natively lives there. `RootView` shows one surface per tab, by the tab's name.
- `ScreenHost.replacesTabs` is the one switch, and it is on. The Swift screens behind it are removed once the new ones have proven themselves.
- `ios/AppScreens/contract/bridge.ts`, `ScreenHost/` and `ios/Packages/TalkMateScreenContract/` are part of the screens' runtime version: changing any of them means JavaScript updates reach only builds made after the change.
- The app links the screens' frameworks delayed, so launch does not load them. Outside a function body, never name a type from `TalkMateScreens`: not in a stored property, a superclass, a conformance or a generic argument. Call its functions and hold the results as UIKit types. A new framework in the package needs its own `-delay_framework` flag in `SCREENS_LDFLAGS`.
- A new Swift file is added to `TalkMate.xcodeproj/project.pbxproj` by hand.
- In `ios/AppScreens/`, run `bun run typecheck` and `bun test`. They run on Linux too, and so does `swift test` in `ios/Packages/TalkMateScreenContract/`.
- `ios/Scripts/prove-screens.sh` opens the proof page in a simulator, pictures every screen and rehearses updates against a local server with a throwaway key.
- `ios/Scripts/shoot-screens.sh` pictures the screens in `Scripts/screens-proof/routes.txt` on an iPhone and an iPad, Swift and React Native side by side. Add a page's route there when it is built.
- DEBUG launch arguments: `-swiftScreens` shows the Swift screens, `-openScreen settings/dictation` starts on that tab and page, and `-screenFixtures` answers the screens from `contract/examples.json`.
- Third-party parts of the screens are listed in `ios/Resources/Notices/Screens-LICENSES.txt`. Update it when a package that ships is added or removed.

## Releases

- Keep the app and keyboard versions and build numbers in sync. A version bump does not authorize a release.
- Only when Anshy explicitly requests a preview, publish through TestFlight using `ios/Scripts/testflight.sh` on clean `main` after the release PR merges.
- Only when Anshy explicitly requests an App Store release, release the latest version unless a specific version is requested.
- If the latest version on remote `main` differs from the latest TestFlight preview, confirm which one to release before proceeding.
