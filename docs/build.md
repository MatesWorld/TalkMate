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

## Run the app

Quit any installed TalkMate first. Your build uses the same settings, history and models as the installed app. To protect them, back up the [data folder](privacy.md#what-is-stored-and-for-how-long) or use a separate computer or user account.

```sh
bun run tauri dev
```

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

The desktop Rust tests compile the full app and ServeMate. GitHub runs them on Windows for every pull request and on a Mac after a merge. On Windows the test programs need the app manifest before they start; the `rust-tests-windows` job in `.github/workflows/test.yml` shows how.

```sh
cargo test --manifest-path src-tauri/Cargo.toml
```

To test ServeMate alone, follow its [build guide](https://github.com/MatesWorld/ServeMate/blob/main/docs/build.md).

## Build for iPhone and iPad

You need a Mac with Xcode 26 or later, an iOS 26 or later simulator, stable Rust, CMake, Bun, Node.js 22 or later and [CocoaPods](https://cocoapods.org). This command builds the app and keyboard without signing, then runs their tests:

```sh
ios/Scripts/prepare-llama.sh
ios/Scripts/check.sh
```

To run TalkMate on your own iPhone or iPad, copy `ios/Configuration/Local.xcconfig.example` to `ios/Configuration/Local.xcconfig`. Fill in your own Apple team, bundle ID and app group. Then open `ios/TalkMate.xcodeproj` in Xcode and run the **TalkMate** scheme. `Local.xcconfig` stays out of Git.
