# Releasing and in-app updates

WhatsApp Work updates itself from the
[latest GitHub release](https://github.com/ralfiannor/whatsapp-work/releases).
Builds are ad-hoc signed, which proves nothing about who built them, so
every release is also signed with the maintainer's **Ed25519 release
key**. The app ships the public half and installs nothing that fails to
verify against it.

## How the app updates

1. **Check.** 10 s after launch and every 12 h (Release builds only), or
   from **WhatsApp Work ▸ Check for Updates…**, the app asks GitHub for
   `releases/latest` (`WWUpdateFeedURL` in `Info.plist`).
2. **Download.** This only happens if the release is newer than the
   running version. The release must carry a `.dmg` and a matching
   `.dmg.sig`. An unsigned newer release is refused; an unsigned older or
   equal one just reads as "up to date".
3. **Verify, then stage.** These steps run in this order:
   - The DMG bytes must verify against `WWUpdatePublicKey`. Nothing is
     unpacked before this check passes.
   - The DMG is mounted read-only and its app is copied out.
   - The copied app must have the same bundle identifier and exactly the
     release's version, which rules out replaying an older signed image
     under a newer tag.
   - Its `LSMinimumSystemVersion` must not be newer than this Mac's macOS.
   - It must pass `codesign --verify --deep --strict`.
4. **Install.** The sidebar shows *“WhatsApp Work X is ready”* with
   **Restart**. The swap happens when the app quits, after the core has
   stopped:
   - The staged and installed bundles are exchanged atomically
     (`renamex_np(RENAME_SWAP)`), so there is never a moment without an
     app at the install path.
   - **Restart** reopens the app after the swap. A plain quit installs
     without reopening.

The staged app is validated once more right before the swap. If that or the
swap fails, the installed app stays as it was.

A copy that cannot replace itself (read-only location, App Translocation)
shows **Download**, which opens the release page instead. So does a copy
whose last install of that version failed; **Check for Updates…** tries
again.

## Cutting a release

```bash
# 1. In apps/macos/project.yml raise MARKETING_VERSION (e.g. "0.2.0") and
#    CURRENT_PROJECT_VERSION. In CHANGELOG.md turn [Unreleased] into
#    [0.2.0] with the date and update the compare links at the bottom.
#    Merge that to main and wait for CI on the merge commit.
# 2. On that commit, build, package and sign:
./scripts/release.sh
# 3. Publish BOTH files (the script prints this command). --target ties the
#    tag to the commit that was built:
gh release create v0.2.0 dist/WhatsAppWork-0.2.0-universal.dmg \
  dist/WhatsAppWork-0.2.0-universal.dmg.sig --target <commit> \
  --title "WhatsApp Work 0.2.0" --notes-file notes.md
# 4. Update one installed copy of the previous release with Check for
#    Updates… and Restart before announcing it.
```

The notes say what changed and repeat the steps of
[Install](../README.md#install): the first launch needs them, and someone
who downloads the DMG reads the release page, not the README.

Xcode is optional for this. When `xcodebuild` is not available,
`release.sh` builds the app with `scripts/build-app-clt.sh`, which needs
only the Command Line Tools (16.2, macOS 15.2 SDK, to match Xcode 16.2).
That build has no dSYM, and it stops if the app gains a resource only
Xcode can process. The Swift unit tests need Xcode either way, so check
that CI passed on the commit you release.

`release.sh` refuses to start unless the working tree is clean, the commit
is on `origin/main`, the version has no tag yet and has a section in
`CHANGELOG.md`, and `CURRENT_PROJECT_VERSION` is above the last release's.
It refuses to sign unless all of these hold:

- the built app has the expected version;
- the bundled core reports the same version (`build-core.sh` stamps it
  from `project.yml`);
- the app's embedded `WWUpdatePublicKey` matches the key in your
  Keychain.

## The release key

The key is managed with `swift scripts/release-key.swift`:

- **`generate`** creates the key once and prints the public key. That
  value goes into `WWUpdatePublicKey` in
  `apps/macos/WhatsAppWork/Info.plist`. The command refuses to replace an
  existing key.
- **`public`** prints the public key again.
- **`sign <file>`** prints a base64 signature. `release.sh` uses this.

The private key lives only in the login Keychain, under the service
`dev.whatsappwork.release-signing`. It never goes into the repository,
CI logs or chat.

- **Back it up.** Store the output of
  `security find-generic-password -s dev.whatsappwork.release-signing -w`
  in a password manager.
- **If it is lost or leaked:**
  1. Generate a new key and ship it in a release.
  2. Installed copies still trust only the old key, so they cannot
     auto-update to that release. Users install it once by hand.
  3. A leaked key must be rotated immediately. Until then, whoever holds
     it can ship an update that installed copies will accept.

## Forks

A fork that publishes its own releases must point `WWUpdateFeedURL` at its
own repository and generate its own key. A build without a valid
`WWUpdatePublicKey` simply has the updater switched off.

## Testing the updater locally

For a local end-to-end test, `WW_UPDATE_FEED_URL` (an environment
variable, for example `open -n --env WW_UPDATE_FEED_URL=…`) points one
launch at a local feed that serves a `releases/latest`-shaped JSON file.
The signature check still applies.
