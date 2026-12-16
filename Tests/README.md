# CryptoMako iOS tests

| Suite | Where | Runs by default | What it covers |
|---|---|---|---|
| Unit | Tests/CryptoMakoS3Tests, Tests/CryptoMakoVaultTests | yes | SigV4, S3 XML, retry policy, vault crypto/format 8, profiles + migration, explainer, creator, key backup, preferences, excludes |
| Integration (FakeS3) | Tests/CryptoMakoIntegrationTests/FakeS3IntegrationTests.swift | yes | The real S3ObjectStore + VaultSession over an in-process S3 (URLProtocol): create → unlock → upload/list/overwrite/rename/delete → lock, plus fault injection (5xx, timeouts, 403, truncated bodies/listings, missing bucket, cancellation, read-only keys) |
| Unit: write path | Tests/CryptoMakoVaultTests/ConflictMoveTests.swift, UnpaddedNameTests.swift | yes | If-Match / If-None-Match, conflict-copy names, collisions ("name 2.ext"), rename/move of files and folders (marker-only), move-into-itself, shortened names, dirid.c9r forms, unpadded base64url names from Windows and padded/unpadded twins, unlock marker, Files names, per-vault share inbox |
| Integration (FakeS3): write path | Tests/CryptoMakoIntegrationTests/FakeS3WriteTests.swift + WriteScenarios.swift | yes | Conditional PUTs (incl. servers that ignore or reject the headers), multipart (part retry, abort on failure), server-side copy and its fallback, vault conflict copies and unpadded names over the real S3ObjectStore |
| File Provider (extension) | Tests/CryptoMakoFileProviderTests | yes | The real FileProviderExtension, enumerators and VaultIndex (Sources/CryptoMakoFileProvider built as the SwiftPM library CryptoMakoFileProviderKit) over an in-memory bucket with an injected session and clock: item mapping, nested/large/padded/.c9s listings, sync anchors and expiry (no snapshot, other vault, new unlock epoch, vault replaced), hashed snapshots, create/modify/rename/move/delete/Trash, collisions, conflict copies, re-import linking, fail-closed on lock and S3 errors, the extension's own unlock checks, Mac + stock Cryptomator fixtures through Files, and a MinIO round trip (opt-in) |
| Files integration (app side) | Tests/CryptoMakoVaultTests/FilesIntegrationSharedTests.swift | yes | Duplicate / locked re-import guard, which Files domains are removed, "CryptoMako - <vault>" names, share inbox staging and purge, DirectoryIndex |
| Integration (MinIO) | Tests/CryptoMakoIntegrationTests/MinIOIntegrationTests.swift | skipped unless configured | Same round trip and error explanations against a real S3 server, plus the WriteScenarios (conditional writes, 11 MiB multipart, copy, conflicts, unpadded names) |
| UI smoke / ASC screenshots | Tests/ASCScreenshotUITests | Xcode only | List → Add Vault (local fixtures) → unlock → browse → preview; writes screenshots |

## Run

    swift test                                # unit + FakeS3 integration; MinIO tests skip
    scripts/coverage.sh                       # same, with per-module line coverage (build/coverage/summary.txt)
    scripts/coverage.sh --integration --files # also starts a local MinIO and runs the MinIO tests

## MinIO (opt-in)

    brew install minio
    scripts/minio-test.sh start    # 127.0.0.1:9900 (CRYPTOMAKO_MINIO_PORT), random creds, bucket cryptomako-it
    source build/minio-test.env    # exports CRYPTOMAKO_S3_IT_ENDPOINT/BUCKET/ACCESS_KEY/SECRET_KEY
    swift test --filter MinIO
    scripts/minio-test.sh stop     # kills it and deletes build/minio-data + the env file

The MinIO server is plain http on loopback. S3ObjectStore only allows http in DEBUG builds with an
injected URLSession, which is what the tests use; release builds stay HTTPS-only. Each test writes
under a unique it-<uuid>/ prefix and deletes it in tearDown. Credentials are generated per run and
live only in build/ (gitignored).

## UI test

Needs a working Simulator (CoreSimulator must match Xcode):

    xcodegen generate
    xcodebuild test -project CryptoMako.xcodeproj -scheme CryptoMako \
      -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
      ASC_VAULT_PATH="$PWD/fixtures/vault" ASC_PASSWORD_FILE="$PWD/fixtures/PASSWORD"

Without a simulator, check that it compiles with
xcodebuild build-for-testing -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO.
