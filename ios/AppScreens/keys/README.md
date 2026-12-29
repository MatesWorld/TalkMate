# Signing key for screen updates

A phone accepts new screens only when they are signed by the key whose public certificate was
built into the app. Two files:

- `keys/certificate.pem`, here, public, committed. Until it exists, builds have updates off and
  run the screens they shipped with. The official TestFlight script requires this certificate.
  Community builds still have updates off after the certificate is added.
- A passphrase-protected private key on the authorised signing Mac. Keep it out of the
  repository, CI, logs and the website.

## Why the key is sealed

The sealed file requires the passphrase (scrypt and AES-256-GCM),
and the passphrase is typed at a terminal each time: `publish-screens.sh` refuses to read it
from anything else. The opened key exists only in the memory of that one command.

Choose a long passphrase that is used nowhere else and is not stored on this Mac outside the
password manager. Its strength is what protects a copied file.

Protect the Wrangler login separately. It can change which signed update a device receives.

## Make the key (once, by Anshy)

Run this in Terminal while no CI job is running, because the key is unlocked on disk for a moment:

    ios/Scripts/publish-screens.sh make-key

It makes the key, asks for a passphrase twice, seals the key, then asks once more to prove that
the saved file opens. If a step fails or you stop it, it leaves nothing behind and can be run
again. If the Mac itself goes down in the middle, look for `private-key.pem` in `$TMPDIR` and
delete it. Then:

1. Save the passphrase and a copy of `~/.config/talkmate/screens-signing-key.sealed` in the
   password manager.
2. Commit `ios/AppScreens/keys/certificate.pem` and merge it. It is public.
3. Sign in to Cloudflare once on this Mac, so the release can be registered: `bunx wrangler login`.
4. Check the key and run `ios/Scripts/testflight.sh --check-only <commit>` with the approved
   merge commit on main. Release the app from that commit. That release has updates on. Apps released
   before it never ask for updates.

`publish-screens.sh check-key` says at any time whether the key and passphrase work. Run it
before the release in step 4, since a released app trusts that certificate only.

Once the certificate is committed, `testflight.sh` stops before it uploads anything if the
release would have updates off, or would follow another address or certificate.

## Use it

Check [iOS Screen Updates](https://github.com/MatesWorld/TalkMate/actions/workflows/ios-screens.yml)
after merging iOS or shared code. Open the latest run for its recommendation. It compares main with the latest
registered TestFlight build and newer screen updates for that build. It does not describe
older builds or decide when to publish.

- **Up to date** means the build or its production update already includes these screens.
- **Screen update available** means you can preview a screen fix now or let it ship with the
  next build. If the preview matches main, test it before promoting it.
- **New build required** means native inputs changed. Ship the full build through TestFlight.

The signing Mac refreshes the report after registration, preview, promotion and rollback.
Only build identifiers and content hashes go into the GitHub variable `IOS_SCREEN_RELEASE`.
If refresh fails, run `ios/Scripts/publish-screens.sh sync` from a checkout with the release
commits and a GitHub login allowed to set repository variables and run workflows.
This reads the release records again without publishing. The Mac checks the actual Expo
runtime before every preview. Merge screen fixes back into main before the next build.

Releasing with `testflight.sh` registers each release, so its screens can be updated.

    ios/Scripts/publish-screens.sh publish     asks for the passphrase
    ios/Scripts/publish-screens.sh promote     asks for the word "production"; needs no key
    ios/Scripts/publish-screens.sh rollback    asks for both

- What `publish` sends is on preview, which is for testers. The website gives it, and its files,
  only to a phone that sends a tester's code. Use `scripts/preview-tester.sh --screens add <name>`
  to issue a code and `--screens remove <name>` to revoke it. Desktop preview codes are separate.
  `promote` makes the files public and offers the update to everyone.
- TestFlight starts on production too. To try a preview, go to Settings → About in TalkMate,
  tap the version seven times quickly, and enter the screen tester code. Seven more taps
  return to production. Only compatible builds with the same native runtime get the update.
- TalkMate checks when it starts and when it returns after at least 15 minutes in the background.
  The download appears on the next fresh start. To test, open TalkMate online, allow the download
  to finish, then fully close and reopen it. Neither a desktop release nor a TestFlight upload
  publishes new screens to existing installations.
- `rollback` returns phones to the screens their app shipped with. To return to an earlier
  update instead, publish again from its commit.

## If it is lost or exposed

- Lost (file or passphrase, with no copy): no update can be signed. Released apps keep the
  screens they have. Make a new pair, commit the new certificate and release the app.
- Exposed (the sealed file and its passphrase): release the app with a new certificate as soon
  as possible. Until every phone has it, whoever holds the key and can write to the bucket
  could send screens to the older apps.
