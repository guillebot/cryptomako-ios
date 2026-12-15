#!/usr/bin/env bash
# Local MinIO for the opt-in S3 integration tests (Tests/CryptoMakoIntegrationTests).
#   scripts/minio-test.sh start   # download (once) + start MinIO on 127.0.0.1:9900, create bucket
#   scripts/minio-test.sh env     # print the export lines the tests read
#   scripts/minio-test.sh stop
# Everything lives under build/ (gitignored). Credentials are random per start and only
# ever written to build/minio-test.env. Needs "minio" on PATH (brew install minio).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DATA="$ROOT/build/minio-data"
ENVF="$ROOT/build/minio-test.env"
PIDF="$ROOT/build/minio-test.pid"
PORT="${CRYPTOMAKO_MINIO_PORT:-9900}"
BUCKET="cryptomako-it"

minio_bin() {
  if command -v minio >/dev/null 2>&1; then command -v minio; return; fi
  # dl.min.io stopped serving binaries (HTTP 410); Homebrew still ships a bottle.
  echo "minio not found: brew install minio (or put a minio binary on PATH)" >&2
  exit 3
}

case "${1:-}" in
  start)
    if [[ -f "$PIDF" ]] && kill -0 "$(cat "$PIDF")" 2>/dev/null; then echo "already running"; exit 0; fi
    BIN="$(minio_bin)"
    AK="it$(openssl rand -hex 6)"; SK="$(openssl rand -hex 20)"
    rm -rf "$DATA"; mkdir -p "$DATA"
    MINIO_ROOT_USER="$AK" MINIO_ROOT_PASSWORD="$SK" nohup "$BIN" server "$DATA" \
      --address "127.0.0.1:$PORT" --console-address "127.0.0.1:$((PORT + 1))" \
      > "$ROOT/build/minio-test.log" 2>&1 &
    echo $! > "$PIDF"
    for _ in $(seq 1 50); do
      curl -fs "http://127.0.0.1:$PORT/minio/health/live" >/dev/null && break; sleep 0.2
    done
    curl -fs --aws-sigv4 "aws:amz:us-east-1:s3" --user "$AK:$SK" -X PUT "http://127.0.0.1:$PORT/$BUCKET" >/dev/null
    umask 077
    cat > "$ENVF" <<EOF
export CRYPTOMAKO_S3_IT_ENDPOINT=http://127.0.0.1:$PORT
export CRYPTOMAKO_S3_IT_BUCKET=$BUCKET
export CRYPTOMAKO_S3_IT_ACCESS_KEY=$AK
export CRYPTOMAKO_S3_IT_SECRET_KEY=$SK
EOF
    echo "MinIO up on 127.0.0.1:$PORT (bucket $BUCKET); env in build/minio-test.env"
    ;;
  env) cat "$ENVF" ;;
  stop)
    if [[ -f "$PIDF" ]]; then kill "$(cat "$PIDF")" 2>/dev/null || true; rm -f "$PIDF"; fi
    rm -rf "$DATA" "$ENVF"; echo stopped ;;
  *) echo "usage: $0 start|env|stop" >&2; exit 2 ;;
esac
