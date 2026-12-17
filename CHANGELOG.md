# Changelog

Source release: [CryptoMako iOS 1.0 (build 112)](https://github.com/guillebot/cryptomako-ios/releases/tag/v1.0-build112).

## Unreleased (tests, security review, docs — no new build)
- Security review (`docs/security-review-2026-12-17.md`): Trivy, Syft/Grype, OSV and NVD audit (0 dependency vulnerabilities across `Base32 0.9.0` and `cryptolib-swift 1.1.0`; all 13 NVD Cryptomator CVEs verified not applicable). Redacted S3 PUT retry log fields (`key`, `detail`) in `S3ObjectStore.swift` to `privacy: .private`.
- Added `ProductionReadinessTests` (CVE-2026-32310 `kid` path-traversal / Hub-scheme regression, JWT HS256/384/512 and invalid-alg tests, name validation, creator/key-backup/config-loader/backup-state/metrics coverage), raising overall line coverage from 90.2% to 92.6% (`CryptoMakoShared` 83.0% → 88.6%, `CryptoMakoVault` 92.1% → 93.9%).
- Docs: added iOS unified logging (`OSLog`) / Console.app instructions and linked the 2026-12-17 security review in `README.md`.
- File Provider tests: the extension's sources now also build as a SwiftPM library (CryptoMakoFileProviderKit), so swift test drives the real FileProviderExtension, enumerators and VaultIndex on the Mac host with an injected session. New suite Tests/CryptoMakoFileProviderTests: item mapping, nested and large listings, padded / unicode / .c9s names, change tracking and anchor expiry, create / modify / rename / move / delete and Trash, collisions, conflict copies, linking on re-import, fail-closed on lock and S3 errors, the extension's unlock checks, Mac and stock Cryptomator fixtures served through Files, what iOS writes opening with the Mac's rules, and a MinIO round trip.
- Fix: Files showed (and was told after a download) each file's ciphertext size; it now gets the cleartext size.
- Fix: adding or re-importing a vault (Add Vault, Scan Vault QR, paste) is also refused when a vault at the same endpoint, bucket and prefix is already on the device but its Files domain isn't recorded yet. The existing check by vault id (jti) is unchanged and applies whether that vault is locked or not; nothing is saved and no Files location is touched.
- Test fix: the share inbox purge test wrote into the real App Group container and failed with EPERM on recent macOS; it uses a scratch folder now.

## Build 112
- **Share Vault…** in an unlocked vault's **…** menu: after Face ID, Touch ID or the device passcode, shows every connection detail with copy buttons, the vault code and a QR code (error correction M). Secret key and password are hidden until revealed; a warning says the code gives full access to the vault and its bucket. Covered while the app is in the background, closed when the vault locks. Copies are device-only and expire from the clipboard after 60 s.
- **Scan Vault QR** in Add Vault: camera (VisionKit DataScanner, AVFoundation fallback; works on iPad), a photo of the code (Vision), or a pasted vault code fills in the form; you still tap Add. Imports always add a new vault entry; a taken name becomes "Name 2". Virtual-hosted (pathStyle false) and non-HTTPS endpoints get a note.
- Import limits on iOS: HTTPS endpoints only, always path-style requests (a virtual-hosted vault gets a note), and the same vault can't be added twice on one device. The encrypted `.cryptomako-vault` Export/Import file from the Mac isn't supported on iOS; iOS only uses the share string.
- Format: `cryptomako-vault:1:<base64url, no padding, of UTF-8 JSON>` with keys v, name, endpoint, region, bucket, prefix, pathStyle, accessKeyId, secretAccessKey, vaultPassword; name, endpoint and bucket required; missing v means 1 and any other v is rejected; missing prefix/region/pathStyle default to "" / us-east-1 / true and missing keys/password to ""; unknown keys ignored. Tested against the shared vectors (fixtures/vault-share/v1.json, copied from the main repo). Same as CryptoMako for Mac 1.2.11. Spec: [docs/vault-share-format.md](https://github.com/guillebot/cryptomako/blob/main/docs/vault-share-format.md).
- Adds camera and Face ID usage descriptions.

## Build 111
- Vault Trash, the same as CryptoMako for Mac: Delete in the app and in the Files app moves the item into the encrypted folder `CryptoMako Trash` at the top of the vault instead of deleting it from the bucket. Name clashes there become `name 2.ext`, `name 3.ext`, … Deleting something already inside the trash, or the trash folder itself, is permanent; the app asks "Delete permanently?" first. New "Empty Trash" action with a confirmation. The trash is never emptied automatically.

## Build 110
- New per-vault setting "Leave no traces when locked": locking erases that vault's downloaded and cached files on this device. Manual Lock asks "Lock and Erase" and lists what will be erased; it waits up to 45 s for uploads, then offers Keep Waiting, Lock Without Erasing or Cancel. Vaults with the setting on also lock and erase when the app leaves the foreground, and are erased at launch; unsynced changes are kept and erased later. Wording follows Mac 1.2.10.
- Change-tracking snapshots store hashed folder names instead of cleartext names, for every vault; older snapshots are migrated at launch.
