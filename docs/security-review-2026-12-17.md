# CryptoMako iOS security review — 2026-12-17

Pre-production security review of `guillebot/cryptomako-ios` (following [security-review-2026-09-23.md](security-review-2026-09-23.md)).
Scope: iOS / iPadOS app, File Provider extension, Share extension, shared Swift packages, dependencies, and entitlements.

## Summary

- **Dependencies (Trivy, Grype, Syft, OSV, NVD):** **0 vulnerabilities** across both SwiftPM dependencies (`Base32 0.9.0`, `cryptolib-swift 1.1.0`).
- **Secrets & misconfigurations (Trivy):** **0 real secrets**, **0 misconfigurations**. The 6 medium JWT hits are expected test fixtures (`fixtures/**/vault.cryptomator`), which are Cryptomator format-8 vault config JWTs signed with throwaway test masterkeys.
- **NVD Cryptomator CVE audit:** All 13 NVD CVEs matching `cryptomator` (including the 2026 CVEs) were audited individually and verified **not applicable** to CryptoMako iOS.
- **Code hardening in this pass:** Redacted S3 PUT retry log fields (`key`, `detail`) in `S3ObjectStore.swift` from `privacy: .public` to `privacy: .private`, closing residual follow-up #6 from the September 2026 review, and added regression tests for `CVE-2026-32310` (`kid` path traversal / Hub schemes) and JWT algorithm enforcement.

## Automated scans

| Tool | Command / Source | Result |
|------|------------------|--------|
| Trivy | `trivy fs --skip-dirs .build --skip-dirs build --skip-dirs .git --scanners vuln,secret,misconfig .` | `Package.resolved`: **0** vulns; misconfig: **0**; secrets: 6 expected fixture `vault.cryptomator` JWTs |
| Syft + Grype | `syft scan file:Package.resolved` + `grype file:Package.resolved` | `base32 0.9.0`, `cryptolib-swift 1.1.0` — **No vulnerabilities found** |
| OSV | `api.osv.dev/v1/querybatch` (`SwiftURL` ecosystem) | **0** advisories for `Base32 0.9.0` and `cryptolib-swift 1.1.0` |
| NVD | `services.nvd.nist.gov/rest/json/cves/2.0` (`cryptolib-swift`, `cryptomator`) | **0** for `cryptolib-swift`; **13** for `cryptomator`, all verified not applicable (see below) |

## NVD Cryptomator CVE audit

| CVE | CVSS | Summary | CryptoMako iOS status |
|-----|------|---------|-----------------------|
| `CVE-2022-25366` | 7.8 | macOS DYLIB injection entitlements | **Not affected** — iOS app/extensions have only App Group and Keychain access group entitlements. |
| `CVE-2023-37907`, `CVE-2023-39520` | 7.0 / 5.5 | Windows MSI installer LPE | **Not affected** — Windows installer only. |
| `CVE-2026-29110` | 2.2 | Cleartext paths leaked into logs on filesystem errors | **Not affected** — Every `item.filename` and `error.localizedDescription` in `CryptoMakoFileProvider` uses `privacy: .private`. S3 PUT retry logs (`S3ObjectStore.putLog`) also now use `privacy: .private` for `key` and `detail`. |
| `CVE-2026-32310` | 4.1 | Unverified `kid` in `vault.cryptomator` used as filesystem path before JWT verification | **Not affected** — `VaultSession.unlock` ignores unverified `kid` as a path and always loads `location.key("masterkey.cryptomator")` directly, then verifies the JWT HMAC before trusting any claim. `SafePath` also blocks `..` and leading `/`. Covered by `ProductionReadinessTests.testUnlockIgnoresMaliciousKidAndNeverTraversesPath`. |
| `CVE-2026-32303`, `CVE-2026-32309`, `CVE-2026-32317`, `CVE-2026-32318`, `CVE-2026-33472`, `CVE-2026-64674`, `CVE-2026-64681`, `CVE-2026-64683` | 4.8–7.6 | Cryptomator Hub OAuth / key-loading / emergency-access server | **Not affected** — CryptoMako does not support Cryptomator Hub (`hub+http` / `hub+https` / OAuth). |

## Feature security review (builds 108–112 + PR #17)

1. **Share Vault & Scan Vault QR (`VaultShareViews.swift`, `VaultSharePayload.swift`):**
   - Gated behind `LAContext` `.deviceOwnerAuthentication` (Face ID, Touch ID, or device passcode); fails closed when no device passcode is set.
   - Secret access key and vault password are hidden until explicitly revealed.
   - Prominent warning states that the QR / share string grants full read/write/delete access to the vault and bucket.
   - Sheet is covered when `scenePhase != .active` and dismissed when the vault locks.
   - Copies use `UIPasteboard.general.setItems(..., options: [.localOnly: true, .expirationDate: +60s])` (no Universal Clipboard, 60-second expiry).
   - Import (`Scan Vault QR` / `Paste`) only pre-fills Add Vault; nothing is saved until the user taps **Add**. Non-HTTPS endpoints are flagged and blocked by ATS + `S3ObjectStore`.
2. **Leave no traces when locked (`TraceCleaner.swift`, `VaultAppModel.swift`):**
   - Removes Files domain (clearing materialized downloads and listings), scrubs app caches, temp files, transfer history, and staged share inbox items, and sets `isExcludedFromBackup` on caches.
   - Change-tracking snapshots store hashed folder names rather than cleartext names for all vaults.
3. **Vault Trash (`VaultSession+Trash.swift`, `FileProviderExtension.swift`):**
   - Moves deleted items into encrypted `CryptoMako Trash` at vault root without exposing cleartext names to S3; permanent deletion requires explicit confirmation in-app.
4. **Transport, Keychain, and Crypto (`S3ObjectStore.swift`, `CredentialStore.swift`, `MasterkeyScryptLimits.swift`):**
   - HTTPS-only in Release builds (no ATS exceptions); `http://` is compiled out outside `DEBUG` injected test sessions.
   - `URLSessionConfiguration.ephemeral` with URLCache disabled.
   - `MasterkeyScryptLimits` caps scrypt cost before `cryptolib-swift` runs (prevents OOM DoS from a tampered `masterkey.cryptomator`).
   - Share extension has App Group entitlement only — no Keychain access.
   - S3 PUT retry logs now mark `key` and `detail` as `privacy: .private`.

## Residual risks

- **Unencrypted share string by design:** `cryptomako-vault:1:…` and its QR code carry the S3 secret key and vault password in cleartext (cross-platform spec). Mitigated by owner auth, UI warning, background privacy cover, and 60 s local-only clipboard.
- **Spotlight on Files items:** iOS indexes names (and sometimes thumbnails) of File Provider working-set items with no per-vault API opt-out. Documented in [README.md](../README.md#files-app).
- **Keychain accessibility (`AfterFirstUnlockThisDeviceOnly`)** and in-memory masterkey lifetime while unlocked remain as documented in [security-review-2026-09-23.md](security-review-2026-09-23.md).
- **App Store release state:** Version 1.0 is still in `Prepare for Submission` on App Store Connect; build 107 is waiting for TestFlight beta review.
