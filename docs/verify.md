# Verify a TalkMate download

Use these checks for the Mac and Windows downloads. Apple signs and delivers the iPhone and iPad app through the App Store.

## 1. Get the file

Download TalkMate from [gettalkmate.com](https://gettalkmate.com/download). Leave it unopened until you finish the checks below. The examples use version 1.0.58.

Version 1.0.58 was built before this public repository existed. Its checksums come from the original release. It has no public source tag or build attestation. The current source includes later changes.

## 2. Compare the checksum

On Mac:

```sh
shasum -a 256 ~/Downloads/TalkMate_1.0.58_aarch64.dmg
```

On Windows, in PowerShell:

```powershell
Get-FileHash "$HOME\Downloads\TalkMate_1.0.58_x64-setup.exe"
```

For version 1.0.58, compare the entire result with the matching SHA-256 below. Letter case doesn't matter.

```
55326bc977db7ea6452c0e43740aa89c15e0d5300c679060c2130064efd4c3f6  TalkMate_1.0.58_aarch64.dmg
73993cbe8f65ca1e36389febf8c959d5622a4121bb3b3c6e37fbc7c1d68a78b8  TalkMate_1.0.58_x64-setup.exe
```

For later versions published on [GitHub Releases](https://github.com/MatesWorld/TalkMate/releases), use the `SHA256SUMS` attached to the matching version. A checksum confirms that the files match. The next steps check who signed the file and which build produced it.

## 3. Check who signed it

### Mac

Open the disk image, but don't start the app. In Terminal, run:

```sh
xcrun stapler validate ~/Downloads/TalkMate_1.0.58_aarch64.dmg
codesign --verify --deep --strict --verbose=2 /Volumes/TalkMate/TalkMate.app
codesign --display --verbose=2 /Volumes/TalkMate/TalkMate.app
spctl --assess --type execute --verbose=2 /Volumes/TalkMate/TalkMate.app
```

`stapler` needs Xcode or its command line tools. Expect these results:

- `stapler` says the validation worked.
- `codesign --verify` reports no errors.
- The first `Authority` is `Developer ID Application: ANSHUMAN MANDER (8G499CP4AF)`.
- `spctl` says `accepted` and `Notarized Developer ID`.

Notarization means Apple scanned the app for known malware. It isn't a review of the code.

### Windows

The installer has no Authenticode publisher signature. This command should say `NotSigned`:

```powershell
(Get-AuthenticodeSignature "$HOME\Downloads\TalkMate_1.0.58_x64-setup.exe").Status
```

Windows may show an unknown publisher or a SmartScreen warning. The warning alone can't tell you whether the file is genuine, so check the checksum and update signature first. If the file names a publisher, don't run it. Compare it with this page's latest version and [contact us](../SECURITY.md#if-a-download-looks-wrong).

## 4. Check the update signature

TalkMate signs its updates with a [minisign](https://jedisct1.github.io/minisign/) key. The public key is in [`tauri.conf.json`](../src-tauri/tauri.conf.json). The app checks every update against it before installing.

On Windows, the installer and the update are the same file, so you can check it yourself. Install minisign with `winget install jedisct1.minisign`, open a new PowerShell window in a TalkMate checkout and run:

```powershell
$config = Get-Content src-tauri\tauri.conf.json -Raw | ConvertFrom-Json
$update = Invoke-RestMethod https://gettalkmate.com/updates/windows/x86_64/0.0.0
function ConvertFrom-Base64($text) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($text)) }
ConvertFrom-Base64 $config.plugins.updater.pubkey | Set-Content -Encoding ascii "$env:TEMP\talkmate.pub"
ConvertFrom-Base64 $update.signature | Set-Content -Encoding ascii "$env:TEMP\talkmate.minisig"
minisign -Vm "$HOME\Downloads\TalkMate_$($update.version)_x64-setup.exe" -p "$env:TEMP\talkmate.pub" -x "$env:TEMP\talkmate.minisig"
```

Expect `Signature and comment signature verified`, with the file name and version below it. The website offers the signature for the latest stable version only.

On Mac, this signature covers the in-app update (`TalkMate.app.tar.gz`), not the disk image. Use the Apple checks above for the disk image.

## 5. Find the source for a release

[Desktop Preview](../.github/workflows/release.yml) builds the files for testers. [Desktop Release](../.github/workflows/promote.yml) publishes those same files for everyone. Compare the build commit in the release notes with its version tag. From a checkout, replace `TAG` with the published tag and run these commands.

```sh
git fetch --tags
git rev-parse "TAG^{commit}"
git ls-tree TAG server
```

To verify the build record, use the [GitHub CLI](https://cli.github.com/). Replace `FILE` with the downloaded file path and `COMMIT` with the full commit ID above.

```sh
gh attestation verify "FILE" --repo MatesWorld/TalkMate --signer-workflow MatesWorld/TalkMate/.github/workflows/release.yml --source-ref refs/heads/main --source-digest COMMIT --deny-self-hosted-runners
```

A successful check links that file to a specific run of Desktop Preview. It doesn't guarantee the code is safe or that rebuilding it locally will produce an identical file. You can [build the source yourself](build.md).

## Models and iPhone screens

Some things can change between app releases.

- **Models.** Built-in downloads have a fixed address and SHA-256 checksum in the source, and TalkMate checks each file against it. See [ServeMate's list](https://github.com/MatesWorld/ServeMate/blob/main/src/catalogue.json) and the [iPhone and iPad list](../ios/Resources/model-manifest.json).
- **Model list.** TalkMate downloads a newer list from `gettalkmate.com`. It can add models and update cleanup instructions, online model names and the iPhone keyboard's look. TalkMate uses it only if it is signed with the update key. It can't replace the app's code.
- **iPhone and iPad screens.** Community builds use the screens they ship with. Official releases can receive signed updates to their JavaScript screens when built with the public certificate at `ios/AppScreens/keys/certificate.pem`. The app rejects updates without a matching signature. Screen previews require a separate tester code. An app version tag doesn’t identify later screen updates.
