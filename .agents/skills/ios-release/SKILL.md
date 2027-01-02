---
name: ios-release
description: Prepare or ship iOS TestFlight previews, App Store releases, or signed iOS screen updates. Use only when Anshy explicitly requests an iOS release, preview, or screen update.
disable-model-invocation: true
---

# iOS Releases and Screen Updates

Only run release or preview steps when Anshy explicitly asks. A version bump does not authorize a release.

## TestFlight and App Store

1. Keep the app and keyboard versions and build numbers in sync (`ios/Configuration/App-Info.plist` and `ios/Configuration/Keyboard-Info.plist`).
2. Check App Store Connect for the current version and latest build number before preparing a release PR.
3. After the release PR merges, use the full approved merge commit on clean `main` on the signing Mac. Run `ios/Scripts/testflight.sh --check-only <commit>` to check readiness without building or uploading.
4. Only when Anshy explicitly requests a preview, run `ios/Scripts/testflight.sh <commit>`. It runs the full suite on the signing Mac before archiving, so do not run a separate test pass first. Confirm Apple finished processing the build and made it available to internal testers.
5. Only when Anshy explicitly requests an App Store release, select the tested TestFlight build in App Store Connect for review. Use manual release after approval and phased automatic updates for version updates.
6. If the latest version on remote `main` differs from the latest TestFlight preview, confirm which one to release before proceeding.

## Screen updates (OTA)

- Screen updates are separate from desktop and TestFlight releases. Anshy signs and publishes them from the signing Mac.
- Follow `ios/AppScreens/keys/README.md` for signing, previewing, promoting, and rolling back screen updates.
