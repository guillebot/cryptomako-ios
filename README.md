# CryptoMako for iOS / iPadOS

<p align="center">
  <img src="docs/assets/brand/icon-1024.png" alt="CryptoMako" width="160" height="160" />
</p>

[![License: AGPL v3](https://img.shields.io/badge/License-AGPL%20v3-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/platform-iOS%2017%2B-black.svg)](https://github.com/guillebot/cryptomako-ios)
[![Swift](https://img.shields.io/badge/Swift-5.10%2B-orange.svg)](https://swift.org)

CryptoMako opens a [Cryptomator](https://cryptomator.org) format-8 vault stored on any S3-compatible bucket over HTTPS. On iPhone and iPad you browse and work with the files in cleartext, while the bucket only ever holds encrypted file names and contents.

It's the iOS sibling of **[guillebot/cryptomako](https://github.com/guillebot/cryptomako)** (macOS, Windows, Linux). Same vault format, same SigV4 object store, AGPLv3. Decryption happens on the device. The S3 secret key and the vault password are kept in the **Keychain** only.

## Status

- Marketing version **1.0.0**, current build **112**. Requires iOS / iPadOS 17 or later.
- Distributed to testers through **TestFlight**. **Version 1.0 is not released on the App Store** (its App Store Connect state is "Prepare for Submission").
- TestFlight as of 2026-12-16: builds 102, 103 and 105 are in external beta testing. Build 107 is waiting for Apple's beta review. Builds 106 and 108–112 are uploaded and added to the external testers group, but haven't been submitted for beta review yet.
- Version 1.0 is being prepared for App Store submission. Nothing has been submitted to App Review yet.
- Source release: [CryptoMako iOS 1.0 (build 112)](https://github.com/guillebot/cryptomako-ios/releases/tag/v1.0-build112). It's source only, because the app is installed through TestFlight or the App Store.
- See [CHANGELOG.md](CHANGELOG.md) for what each build changed, and [docs/asc-checklist.md](docs/asc-checklist.md) for the App Store Connect history.

## Features

### Vaults

- **Multiple vaults.** The vault list shows every vault; each one is unlocked, locked and configured separately. **Add Vault** opens an existing vault or creates a new format-8 vault (**Open Existing Vault** / **Create New Vault**), or fills in the form from a shared vault with **Scan Vault QR** or **Paste** (see [Share Vault and Scan Vault QR](#share-vault-and-scan-vault-qr)). **Lock All** locks every unlocked vault.
- **S3 over HTTPS only.** The endpoint must be `https://` (App Transport Security; no cleartext HTTP). A **local folder** storage mode exists for testing in the Simulator.
- **Back Up Vault Key…** copies the vault's two key files (`masterkey.cryptomator` and `vault.cryptomator`) without decrypting them, and works while the vault is locked.
- Per-vault options: **Unlock when the app opens**, **Keep in Files after CryptoMako closes** (on by default), **Leave no traces when locked**, **Name in Files…**, **Rename…**, **Remove Vault from This Device…** (never deletes anything in the bucket).

### In-app browser

Browse folders, preview files, create folders, upload files (**Upload Files…**), import files shared to the vault, and delete. Uploads never overwrite silently: if the name is taken, the file is saved as `name 2.ext`, `name 3.ext`, … Renaming and moving files and folders is done in the Files app.

### Files app

- Each unlocked vault appears as its own location in the Files app, named **"CryptoMako - &lt;vault name&gt;"** (for example "CryptoMako - Photos"). The vault carried over from an older single-vault install is named "CryptoMako - Vault". **Name in Files…** sets a custom name per vault; existing locations are renamed in place.
- In Files you can open, download, edit, upload, create folders, rename, move and delete. Writes are fail-closed: Files only reports success after the change is saved to the bucket.
- Edits are conditional on the version you opened. If another device changed the file first, your version is kept next to it as `name (Conflict from <device> YYYY-MM-DD HHmm).ext`, so nothing is lost.
- **Spotlight.** CryptoMako doesn't send anything to Spotlight itself, but iOS indexes the names of vault files that show up in the Files app (and sometimes thumbnails). iOS gives apps no per-vault or per-file switch to stop this, so there is no "Hide from Spotlight" setting on iOS. The only controls are **Leave no traces when locked**, which removes the vault from Files when it locks (this should also clear its search entries, but that hasn't been checked on a device yet), and the device-wide switch **Settings > Siri & Search > Files > Show Content in Search**, which hides everything in the Files app from search, not just vaults.
- Locking a vault removes its Files location, and iOS deletes the downloaded copies. With **Keep in Files after CryptoMako closes** off, Files can open the vault only after you unlock it in CryptoMako since the device last restarted.

### Vault Trash

- **Delete** in the app and in the Files app moves the item into a normal encrypted folder `CryptoMako Trash` at the top of the vault, the same folder CryptoMako for Mac uses. It's created the first time something is deleted. Nothing is removed from the bucket.
- Deleting moves the item; file contents aren't touched, and a folder moves together with everything inside it.
- If the name is already taken in the trash, the item becomes `name 2.ext`, `name 3.ext`, …
- Deleting something that's already inside the trash, or the trash folder itself, is permanent. The app asks **"Delete permanently?"** first.
- To restore an item, move it out of `CryptoMako Trash` (for example in the Files app). The original location isn't recorded.
- The trash is never emptied automatically. **Empty Trash** (shown at the top of the vault once the trash exists, and inside the trash) permanently deletes everything in it after a confirmation.
- In Backup / Sync, **Sync** removes files from `Backups/<folder>/` that are gone from the device directly, not through the trash.

### Changes from other devices

While the app is in the foreground and a vault is unlocked, CryptoMako checks the bucket for changes made on other devices: every 30 seconds, stretching to 60 seconds while nothing changes; backing off up to 5 minutes when offline or on errors; back to 30 seconds after any change or when a folder is opened; right away on unlock and when the app comes to the foreground; never twice within 15 seconds. The Files app is told about added, changed, deleted and renamed items, including after the Files extension restarts. This matches CryptoMako for Mac 1.2.9.

### Leave no traces when locked

A per-vault setting, **off by default**, that can be turned on or off for an existing vault at any time.

- When the vault locks, CryptoMako erases what it left on this device: downloaded copies in the Files app, the Files app's folder listings for the vault, cached folder listings, temporary files, transfer history and files shared to the vault. Its caches are also kept out of device and iCloud backups.
- **Lock** asks **"Lock and Erase"** and lists what will be erased. It waits up to 45 seconds for changes still uploading. If they haven't finished, it offers **Keep Waiting**, **Lock Without Erasing** or **Cancel**. Changes are never dropped.
- Vaults with the setting on also lock and erase when the app leaves the foreground, and are erased when the app launches. If uploads are still pending then, the erase waits until they're saved.
- While the setting is on, **Keep in Files after CryptoMako closes** stays off.
- Nothing is deleted from the bucket. The vault's connection settings and its saved secret key and password stay on the device.
- Limits: copies already opened, shared or exported to other apps can't be reached, nor can device or iCloud backups made while files were downloaded, or swap. Files are deleted, not overwritten; iOS already encrypts the device's storage.

### Share Vault and Scan Vault QR

- **Share Vault…** (the **…** menu of an unlocked vault) asks for Face ID, Touch ID or the device passcode, then shows every connection detail as text with a copy button (vault name, endpoint, region, bucket, prefix, path-style setting, access key ID, secret access key, vault password), the vault code, and a QR code holding all of it. The secret key and password are hidden until revealed; the QR code always holds everything. A warning says that anyone who sees it gets full access to the vault and its bucket. The sheet is covered while the app is in the background and closes when the vault locks. Copies stay on this device (no Universal Clipboard) and are cleared from the clipboard after 60 seconds.
- **Add Vault** has a **Shared Vault** section with **Scan Vault QR** and **Paste**. **Scan Vault QR** reads the QR code with the camera (VisionKit, or AVFoundation on devices without it) or from a photo, and **Paste** takes the vault code from the clipboard. Either one fills in the form. Nothing is saved until you tap **Add**, and the vault unlocks with the shared password. An import always adds a new vault entry; if the name is taken it becomes "Name 2".
- The code is the shared cross-platform share string `cryptomako-vault:1:<base64url JSON>`, the same string CryptoMako for Mac 1.2.11 shows in Share vault and accepts in Import vault. Spec: [docs/vault-share-format.md](https://github.com/guillebot/cryptomako/blob/main/docs/vault-share-format.md) in the main repo. The share string is not encrypted: anyone who sees it or scans the QR code gets the vault password and the S3 secret key.

Limits on iOS:

- **HTTPS endpoints only.** A shared vault whose endpoint isn't `https://` fills in the form with a note, but iOS won't connect to it.
- **Always path-style requests.** iOS always uses path-style S3 requests. If the shared vault says `pathStyle: false` (virtual-hosted addressing), iOS shows a note; most S3 services accept both.
- **The same vault can't be added twice on one device.** The Files app location is tied to the vault, so adding a vault that's already on the device fails with "This vault is already added as …".
- **No encrypted export file.** The encrypted `.cryptomako-vault` file that Export Vault… / Import Vault… use on the Mac isn't supported on iOS. iOS only shares and imports the share string (QR code or pasted text).

### Share sheet

Share files from other apps to **CryptoMako**. If there is more than one vault, the share sheet asks **"Save to Which Vault?"**. The files are staged in the shared App Group (excluded from backups, removed if still unimported after 24 hours) and imported into that vault the next time CryptoMako is open with it unlocked, or with **Import Shared Files**.

### Backup of on-device content

In a vault's browser, **Backup / Sync** lets you add folders from the device (**Back Up a Folder…**). Files are encrypted into `Backups/<folder>/` in the vault.

- **Back Up** copies new and changed files and never deletes anything.
- **Sync** also removes files from `Backups/<folder>/` in the vault that are no longer in the folder on the device. Nothing on the device is ever deleted.
- Several folders can be backed up into one vault, and folders can go to different vaults. Overlapping folders get a warning.
- Junk is skipped by default: `node_modules`, `.git`, `__pycache__`, `.venv`, `.DS_Store`, `Thumbs.db`, `*.pyc` and similar (`BackupSyncExcludes`).
- Unchanged files are skipped on later runs. Lock cancels a running backup.

### Vault format and interoperability

- Cryptomator **format 8** (AES-SIV file names, AES-GCM contents), through [cryptolib-swift](https://github.com/cryptomator/cryptolib-swift).
- Long names are written in the padded `.c9s` form. Names written without padding by older Windows builds are still read.
- `dirid.c9r` is written encrypted, as stock Cryptomator does. Encrypted, plain-text and empty `dirid.c9r` files are all read.
- Tests open vaults written by the Linux CLI, the macOS app, this iOS app and stock Cryptomator, and read the unpadded-name fixture. The vault list format (`vaults.json`) is shared with the desktop apps.
- The vault trash folder is shared with CryptoMako for Mac.

## Open in Xcode

```bash
cd ~/dev/cryptomako-ios
xcodegen generate   # needs brew install xcodegen
open CryptoMako.xcodeproj
```

- **Bundle ID:** `net.gschimmel.cryptomako.ios`
- **File Provider:** `net.gschimmel.cryptomako.ios.FileProvider`
- **Share:** `net.gschimmel.cryptomako.ios.Share`
- **App Group:** `group.net.gschimmel.cryptomako.ios`
- **Team ID:** `H4K6YW7MQM`
- Select an iOS 17+ Simulator or device, then Run.

### Local folder unlock (Simulator, testing)

1. In **Add Vault**, set Storage to **Local folder (testing)**.
2. Vault path: absolute path of a local vault folder, e.g. `/Users/<you>/dev/cryptomako-ios/fixtures/vault`.
3. Enter the vault password and unlock. The Files app doesn't serve local-folder vaults.

## Build and tests

```bash
cd ~/dev/cryptomako-ios
swift test
scripts/coverage.sh --integration   # includes MinIO, started by scripts/minio-test.sh
xcodegen generate
xcodebuild -project CryptoMako.xcodeproj -scheme CryptoMako \
  -destination 'generic/platform=iOS Simulator' -configuration Debug build
```

See [Tests/README.md](Tests/README.md) for the test suites. The Simulator can't run the UI tests.

## Device run

1. Register App Group `group.net.gschimmel.cryptomako.ios` and the bundle IDs on the Apple Developer team `H4K6YW7MQM` (or let Xcode manage them automatically).
2. Plug in the iPhone or iPad, select your team, and Run.
3. Unlock a vault on HTTPS S3, then check Files → Browse for "CryptoMako - &lt;vault name&gt;".

## Logging

CryptoMako for iOS follows the shared cross-platform logging contract (`docs/logging.md` in [guillebot/cryptomako](https://github.com/guillebot/cryptomako)). Open **Settings** (gear icon on the Vaults screen) → **Logging**:

- **Write diagnostic logs:** on/off switch (`off` writes nothing; turning on sets `warning`).
- **Level:** `Errors`, `Warnings` (default), `Info`, or `Debug`, stored under prefs key `logLevel` (`off`, `error`, `warning`, `info`, `debug`) in `app-preferences.json` inside App Group `group.net.gschimmel.cryptomako.ios`. Both the app and the Files extension pick up changes within ~2 seconds without a restart.
- **Export Logs…:** exports the last 24 hours of unified log entries from the app (`OSLogStore`, subsystem `net.gschimmel.cryptomako.ios`, mode `0600`). Private values remain redacted.
- **Privacy:** cleartext file/folder names, paths, passwords, keys, JWTs, S3 secret keys, presigned URLs, and share strings are never logged as public text at any level.
- **Files extension & live streaming:** connect the device to a Mac, open **Console.app**, select the device, and filter by `subsystem:net.gschimmel.cryptomako.ios` (enable **Action → Include Info Messages** / **Include Debug Messages**), or capture a sysdiagnose and run `log show --predicate 'subsystem == "net.gschimmel.cryptomako.ios"'`.

## Docs

- [CHANGELOG.md](CHANGELOG.md)
- [docs/ios-milestones.md](docs/ios-milestones.md): original milestones M0–M4
- [docs/asc-checklist.md](docs/asc-checklist.md): App Store Connect / TestFlight history
- [docs/security-review-2026-12-17.md](docs/security-review-2026-12-17.md): pre-production security review (Trivy, Grype, OSV, NVD CVE audit, code review)
- [docs/security-review-2026-09-23.md](docs/security-review-2026-09-23.md): security review from the early builds

## License

**AGPL-3.0**, same as [guillebot/cryptomako](https://github.com/guillebot/cryptomako). This includes paid distribution.
