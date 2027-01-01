# Build and test TalkMate

You need no account, signing key, licence key or access to private services. The first build downloads public dependencies and compiles the speech and text engines, so it can take a while. Models download later, from inside the app.

The [licence](../LICENSE) covers copies you build. You can use and change them privately, but not redistribute them.

## Get the source

```sh
git clone https://github.com/MatesWorld/TalkMate.git
cd TalkMate
git submodule update --init server
bun install --frozen-lockfile
```

`server/` is [ServeMate](https://github.com/MatesWorld/ServeMate), at the exact commit this version of TalkMate uses. The TalkMate build compiles it for you. Run the submodule command again after you switch to another version.

For a release with a public source tag, run `git switch --detach TAG` before the submodule command. Replace `TAG` with the tag on its GitHub release. Earlier downloads, including 1.0.58, predate this repository.

## Install the tools

Every desktop build needs [Git](https://git-scm.com/downloads), [Bun](https://bun.sh), [Node.js LTS](https://nodejs.org) and [stable Rust](https://rustup.rs).

### Windows

You need a 64-bit Intel or AMD PC, PowerShell 7 and:

- [Visual Studio 2022 Build Tools](https://visualstudio.microsoft.com/downloads/) with **Desktop development with C++**, the Windows SDK, **C++ CMake tools for Windows** and **C++ Clang tools for Windows**
- the [WebView2 runtime](https://developer.microsoft.com/microsoft-edge/webview2), which most PCs already have

Check your setup:

```powershell
pwsh -NoProfile -File scripts/check-windows-dev.ps1
```

It lists anything missing.

The Windows launcher configures the build tools and downloads the Vulkan SDK if needed. Leave one of U:, V: or W: free for a temporary build drive.

### macOS

You need Apple silicon, macOS 14 or later, [CMake](https://cmake.org/download/) and Xcode 26 or later. Open Xcode once to finish its setup. If `xcrun -sdk macosx metal --version` fails, install the Metal compiler.

```sh
xcodebuild -downloadComponent MetalToolchain
```

### Linux

There are no official Linux downloads, and Linux builds are tested less. These packages are for Ubuntu 22.04 or 24.04.

```sh
sudo apt update
sudo apt install build-essential cmake clang curl pkg-config libssl-dev \
  libwebkit2gtk-4.1-dev libappindicator3-dev librsvg2-dev patchelf \
  libasound2-dev libx11-dev libxtst-dev libxrandr-dev \
  libgtk-layer-shell0 libgtk-layer-shell-dev mesa-vulkan-drivers xdg-utils
```

Also install the [Vulkan SDK](https://vulkan.lunarg.com/sdk/home#linux) and check that `glslc --version` works.

## Preview a worktree

Keep your everyday TalkMate open. In T3 Code, choose **Preview desktop** in the thread you want to try. It prepares that worktree, waits for any dictation in the previous preview to finish, then closes the old preview and its server. Run it again to bring the same window forward. If the actions are missing, import [t3.json](../t3.json) in **Settings → Projects → Actions**. Creating a worktree never starts a preview.

The same action works from the checkout in a terminal.

```sh
bun run dev:desktop
```

To compare two desktop features, open the second thread and choose **Open side by side** (`bun run dev:compare`). Choose **Preview desktop** in the thread you want to keep to return to one window.

The first time you preview a new checkout, it takes a private copy of your dictations, recordings, screenshots, notes, Vocabulary, Shortcuts and everyday preferences, including your settings for apps and websites. Changes and deletions stay in that checkout. Opening it again keeps your test edits. Existing previews keep their data. Without an installed TalkMate, a preview starts empty.

Each preview runs its own speech service. The launcher checks downloaded and imported models, including speech models from a newer signed list, and keeps a separate development copy for previews to reuse. Preview starts with local models, even if you normally dictate online. If a copied setup has no usable speech model, Setup Assistant downloads one on first launch.

Connect online providers separately in Settings. Each checkout has its own Claude Code login. Sign-ins, API keys, paired devices and the Clipboard list stay out of the copy.

Select the preview you want to test, click a text field in any app, then hold **Ctrl+Shift+F9** to dictate. Your everyday TalkMate keeps its hotkeys. Typed Shortcuts and the TalkMate Bar start off in Preview so the two apps can run together. Switching previews releases the first one's microphone and models after any current dictation. Close the window or press Ctrl+C to stop.

The first build can take several minutes. Later previews reuse matching builds and packages. Interface edits refresh live. Native edits rebuild the affected code. You can choose models in Settings or open Setup Assistant from Help.

`bun run tauri dev` uses this launcher too. Pass Tauri options, such as `bun run tauri dev --no-watch`, to use the standard CLI with its fixed port and regenerate `src/bindings.ts`. Local previews never install official updates.

## Build an installer

```sh
bun run tauri build
```

Source builds use local ad hoc signing on macOS and do not generate signed updater files. On Windows the launcher saves the installers under `src-tauri/target/native-U/release/bundle` (or `native-V` or `native-W`). On macOS and Linux, look under `src-tauri/target/release/bundle`.

Your installer won't match the official one byte for byte. See [what can be verified](verify.md#5-find-the-source-for-a-release).

An installed build contacts `gettalkmate.com` like the official app, including for the [daily count](privacy.md#network-connections). Turn off **Automatic updates** in Settings, or an official update can replace your build. Development builds from `tauri dev` aren't counted.

## Run the tests

From the repository root:

```sh
bun run check:rules
bun run check:translations
bun run lint
cargo test --manifest-path core/Cargo.toml
```

The desktop interface tests use a browser and simulate the rest of the app.

```sh
bun x playwright install chromium webkit
bun run test:playwright --workers=2
```

The desktop Rust tests compile the full app and ServeMate. Drafts keep the lightweight checks. GitHub runs the Windows suite, browser tests and installer checks for relevant changes when a pull request is ready for review. The full desktop suite runs on Windows and macOS after relevant merges. On Windows the test programs need the app manifest before they start. The `rust-tests-windows` job in `.github/workflows/test.yml` shows how.

```sh
cargo test --manifest-path src-tauri/Cargo.toml
```

To test ServeMate alone, follow its [build guide](https://github.com/MatesWorld/ServeMate/blob/main/docs/build.md).

## Build for iPhone and iPad

You need a Mac with Xcode 26 or later, an iOS 26 or later simulator, stable Rust, CMake, Bun, Node.js 22 or later and [CocoaPods](https://cocoapods.org). This command builds the app and keyboard without signing, then runs their tests:

```sh
scripts/mac-check.sh ios/Scripts/check.sh
```

For typing changes, run `scripts/mac-check.sh ios/Scripts/check.sh --keyboard` to replay the autocorrect benchmark in the simulator.

The **ios** workflow runs the screen checks on Linux for pull requests and manual runs. The TestFlight script runs the full suite on the signing Mac before archiving the approved commit on `main`. Its `--check-only` option checks release prerequisites without compiling, testing or uploading.

### Preview on a Mac

Choose **Preview iPhone** or **Preview iPad** in T3 Code, or run `bun run dev:ios` or `bun run dev:ipad`. TalkMate reuses one simulator per device type. Choosing a new worktree for the iPhone switches its screens and leaves the iPad alone. The test data stays on that simulator. Screens refresh live, and the old screen server stops when neither simulator needs it. Run the action again after a change to Swift, the keyboard, shared dictation rules or native packages. Matching builds are reused. Press Ctrl+C to stop the screen server.

### Install on your own iPhone or iPad

In the main checkout, copy `ios/Configuration/Local.xcconfig.example` to `ios/Configuration/Local.xcconfig`. Fill in your Apple team, bundle ID and App Group. The file stays out of Git. Xcode needs permission to sign the app and keyboard and use their shared development App Group.

Connect one device to the Mac. Choose **Install standalone build** or run `bun run dev:device`. You get one **TalkMate Dev** app with its own keyboard. Enable the test keyboard once in iOS Settings. Both preview modes replace the same development app and keep its test data as you switch worktrees. The installer checks the app and keyboard identities before installation and leaves the App Store or TestFlight copy alone.

For live screen edits, put the Mac and the unlocked device on the same **trusted Wi-Fi**. Choose **Preview physical device** or run `bun run dev:device:live`. The Mac installs the live build each time, reusing a matching build when available, and serves the screens over the local network. Other devices on that network can reach the development server. Press Ctrl+C to stop sharing. Choose **Install standalone build** again to use TalkMate Dev away from the Mac. Neither option publishes an update.

To install away from the Mac, choose **Create private install link** on the Mac or run `bun run dev:device:link`. Open the link in Safari and tap **Install app and keyboard** on each device. The same link works on registered iPhones and iPads. It replaces TalkMate Dev, including the Swift keyboard, dictation code and bundled screens. It leaves the regular app alone.

- Once per Mac, install [cloudflared](https://developers.cloudflare.com/tunnel/get-started/quick-tunnels/) with `brew install cloudflared`. Sign in to Xcode with an Apple Developer Program team that can sign for Ad Hoc distribution. Register each device with that team once. No device needs to be connected when you create a link.
- Keep the Mac awake and the command running until both installations finish. The link expires after 30 minutes. Press Ctrl+C to close it sooner. Anyone with the full link can download the signed build through Cloudflare during that time. Only devices included in the signing profiles can install it.
- Run `bun run dev:device:link --check-only` to build and verify the signed package without sharing it. Neither command publishes a screen update or sends a build to TestFlight.

Running the standard **TalkMate** scheme directly in Xcode uses the signing IDs in your local configuration. If you use the production IDs there, it can replace the installed app.
