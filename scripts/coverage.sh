#!/usr/bin/env bash
# Run the SwiftPM test suite with code coverage and print line coverage per module.
# Usage: scripts/coverage.sh [--integration] [--files]
#   --integration  also run the MinIO S3 integration tests: starts a throwaway local
#                  MinIO via scripts/minio-test.sh (brew install minio) if needed.
#                  Without it, the MinIO tests skip (the in-process FakeS3 suite always runs).
#   --files        also list per-file coverage.
# Writes build/coverage/{test.log,codecov.json,summary.txt}. No secrets involved.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
OUT="$ROOT/build/coverage"
mkdir -p "$OUT"
INTEGRATION=0
FILES=""
for arg in "$@"; do
  case "$arg" in
    --integration) INTEGRATION=1 ;;
    --files) FILES="--files" ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

if [[ $INTEGRATION -eq 1 ]]; then
  ENVF="$ROOT/build/minio-test.env"
  healthy() {
    [[ -f "$ENVF" ]] || return 1
    # shellcheck disable=SC1090
    (source "$ENVF"; curl -fsS -m 3 "$CRYPTOMAKO_S3_IT_ENDPOINT/minio/health/live" >/dev/null)
  }
  if ! healthy; then
    "$ROOT/scripts/minio-test.sh" stop >/dev/null 2>&1 || true
    "$ROOT/scripts/minio-test.sh" start
  fi
  # shellcheck disable=SC1090
  source "$ENVF"
  export CRYPTOMAKO_S3_IT=1
else
  # Make the default run deterministic even if a shell still has these exported.
  unset CRYPTOMAKO_S3_IT CRYPTOMAKO_S3_IT_ENDPOINT CRYPTOMAKO_S3_IT_BUCKET \
        CRYPTOMAKO_S3_IT_ACCESS_KEY CRYPTOMAKO_S3_IT_SECRET_KEY
fi

set +e
swift test --enable-code-coverage > "$OUT/test.log" 2>&1
STATUS=$?
set -e
grep -E "Executed [0-9]+ tests" "$OUT/test.log" | tail -1 || true
grep -cE "Test Case .* skipped" "$OUT/test.log" | sed 's/^/skipped: /' || true
if [[ $STATUS -ne 0 ]]; then
  grep -E "error:|failed" "$OUT/test.log" | head -20 || true
  echo "tests failed (see $OUT/test.log)"
  exit 1
fi
JSON="$(swift test --show-codecov-path)"
cp "$JSON" "$OUT/codecov.json"
python3 "$ROOT/scripts/coverage_summary.py" "$OUT/codecov.json" $FILES | tee "$OUT/summary.txt"
