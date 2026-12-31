#!/usr/bin/env bash
set -euo pipefail

# Local/CI OpenWrt ASU build script.
# Source of truth for image config: config/build.env, config/packages.txt, defaults/uci-defaults.sh
# Usage:
#   ./bld_openwrt.sh [version]
# Env overrides:
#   OPENWRT_VERSION, ASU_API_BASE, OUTPUT_DIR, MAX_ATTEMPTS, POLL_SECONDS

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_ENV="$ROOT_DIR/config/build.env"
PACKAGES_FILE="$ROOT_DIR/config/packages.txt"
DEFAULTS_FILE="$ROOT_DIR/defaults/uci-defaults.sh"

if [[ ! -f "$CONFIG_ENV" || ! -f "$PACKAGES_FILE" || ! -f "$DEFAULTS_FILE" ]]; then
  echo "Missing config files. Expected $CONFIG_ENV, $PACKAGES_FILE, $DEFAULTS_FILE" >&2
  exit 1
fi

# shellcheck disable=SC1090
source "$CONFIG_ENV"

OPENWRT_VERSION="${1:-${OPENWRT_VERSION:-}}"
ASU_API_BASE="${ASU_API_BASE:-https://sysupgrade.openwrt.org}"
OUTPUT_DIR="${OUTPUT_DIR:-$ROOT_DIR/download}"
MAX_ATTEMPTS="${MAX_ATTEMPTS:-120}"   # 120 * 15s = 30 min by default
POLL_SECONDS="${POLL_SECONDS:-15}"

if [[ -z "${OPENWRT_VERSION}" ]]; then
  echo "OPENWRT_VERSION is required (arg or config/build.env)" >&2
  exit 1
fi

for cmd in curl jq; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Required command not found: $cmd" >&2
    exit 1
  fi
done

log() { printf '%s\n' "$*" >&2; }

api() {
  # Usage: api METHOD PATH [curl args...]
  local method="$1"; shift
  local path="$1"; shift
  curl --fail-with-body -sS -X "$method" \
    "${ASU_API_BASE}${path}" \
    -H 'accept: application/json' \
    "$@"
}

# Build packages JSON array from config/packages.txt (ignores blank lines and # comments)
PACKAGES_JSON=$(jq -R -s '
  split("
")
  | map(gsub("^[[:space:]]+|[[:space:]]+$"; ""))
  | map(select(length>0 and (startswith("#")|not)))
' "$PACKAGES_FILE")
DEFAULTS_JSON=$(jq -R -s '.' "$DEFAULTS_FILE")

REQUEST_JSON=$(jq -n \
  --argjson packages "$PACKAGES_JSON" \
  --arg profile "$OPENWRT_PROFILE" \
  --arg target "$OPENWRT_TARGET" \
  --arg version "$OPENWRT_VERSION" \
  --arg filesystem "$OPENWRT_FILESYSTEM" \
  --argjson defaults "$DEFAULTS_JSON" \
  '{
    packages: $packages,
    profile: $profile,
    target: $target,
    version: $version,
    filesystem: $filesystem,
    diff_packages: false,
    defaults: $defaults
  }')

log "Submitting ASU build request for ${OPENWRT_TARGET}/${OPENWRT_PROFILE} ${OPENWRT_VERSION} (${OPENWRT_FILESYSTEM})"
REQ=$(api POST /api/v1/build -H 'Content-Type: application/json' -d "$REQUEST_JSON") || {
  log "ASU request submission failed"
  exit 1
}

REQ_HASH=$(echo "$REQ" | jq -r '.request_hash // empty')
if [[ -z "$REQ_HASH" || "$REQ_HASH" == "null" ]]; then
  log "No request_hash in ASU response:"
  echo "$REQ" | jq . >&2 || echo "$REQ" >&2
  exit 1
fi

log "Request hash: $REQ_HASH"

STATUS=""
ATTEMPT=0
while :; do
  ATTEMPT=$((ATTEMPT + 1))
  REQ=$(api GET "/api/v1/build/${REQ_HASH}") || {
    log "Failed to poll ASU build status (attempt $ATTEMPT)"
    exit 1
  }
  STATUS=$(echo "$REQ" | jq -r '.status // empty')
  DETAIL=$(echo "$REQ" | jq -r '.detail // empty')
  QUEUE_POS=$(echo "$REQ" | jq -r '.queue_position // empty')
  ENQUEUE=$(echo "$REQ" | jq -r '.enqueued_at // empty')
  log "Poll ${ATTEMPT}/${MAX_ATTEMPTS}: status=${STATUS} detail=${DETAIL:-n/a} queue_position=${QUEUE_POS:-n/a} enqueued_at=${ENQUEUE}"

  if [[ "$STATUS" == "200" ]]; then
    break
  fi

  # ASU error statuses are non-200 numeric codes with detail/errors; treat as failure.
  if [[ "$STATUS" =~ ^4[0-9][0-9]$ || "$STATUS" =~ ^5[0-9][0-9]$ ]]; then
    log "ASU build failed (status $STATUS):"
    echo "$REQ" | jq . >&2 || echo "$REQ" >&2
    exit 1
  fi

  if [[ "$ATTEMPT" -ge "$MAX_ATTEMPTS" ]]; then
    log "Timed out waiting for ASU build after $ATTEMPT attempts (last status: $STATUS)"
    echo "$REQ" | jq . >&2 || echo "$REQ" >&2
    exit 1
  fi
  sleep "$POLL_SECONDS"
done

IMAGE=$(echo "$REQ" | jq -c --arg fs "$OPENWRT_FILESYSTEM" '.images[] | select(.type=="combined" and .filesystem==$fs)' | head -n 1)
if [[ -z "$IMAGE" ]]; then
  log "No combined/${OPENWRT_FILESYSTEM} image found in ASU response"
  echo "$REQ" | jq '.images' >&2 || true
  exit 1
fi

IMAGE_NAME=$(echo "$IMAGE" | jq -r '.name')
IMAGE_SHA256=$(echo "$IMAGE" | jq -r '.sha256')
IMAGE_SIZE=$(echo "$IMAGE" | jq -r '.size // 0')
STORE_PATH=$(echo "$REQ" | jq -r '.store_path // empty')
BUILD_AT=$(echo "$REQ" | jq -r '.build_at // empty')
IMAGE_URL=$(echo "$REQ" | jq -r --arg name "$IMAGE_NAME" '.image_url // empty | if . == "" then "" else . end')
if [[ -z "$IMAGE_URL" ]]; then
  # ASU public store layout
  IMAGE_URL="${ASU_API_BASE}/store/${REQ_HASH}/${IMAGE_NAME}"
fi

BUILD_DIR="$OUTPUT_DIR/$REQ_HASH"
mkdir -p "$BUILD_DIR"
IMAGE_PATH="$BUILD_DIR/$IMAGE_NAME"

if [[ ! -f "$IMAGE_PATH" ]]; then
  log "Downloading image: $IMAGE_URL"
  if ! curl --fail-with-body -L -sS "$IMAGE_URL" -o "$IMAGE_PATH"; then
    rm -f "$IMAGE_PATH"
    log "Download failed (ASU store may have expired for $REQ_HASH; wait for the job TTL to expire or change config to force a new build)"
    exit 1
  fi
else
  log "Image already exists locally: $IMAGE_PATH"
fi

DOWNLOADED_SHA256=$(sha256sum "$IMAGE_PATH" | awk '{print $1}')
if [[ "$DOWNLOADED_SHA256" != "$IMAGE_SHA256" ]]; then
  log "SHA256 mismatch!"
  log "  expected (ASU): $IMAGE_SHA256"
  log "  actual   (file): $DOWNLOADED_SHA256"
  exit 1
fi
log "SHA256 verified: $DOWNLOADED_SHA256"

# Stable-named copy for release consumers.
STABLE_IMAGE_NAME="${STABLE_IMAGE_NAME:-$IMAGE_NAME}"
cp -f "$IMAGE_PATH" "$BUILD_DIR/$STABLE_IMAGE_NAME"

# Checksums for both names.
(
  cd "$BUILD_DIR"
  sha256sum "$IMAGE_NAME" > sha256sums.txt
  if [[ "$STABLE_IMAGE_NAME" != "$IMAGE_NAME" ]]; then
    sha256sum "$STABLE_IMAGE_NAME" >> sha256sums.txt
  fi
)

# Manifest for CI/release notes.
jq -n \
  --arg version "$OPENWRT_VERSION" \
  --arg target "$OPENWRT_TARGET" \
  --arg profile "$OPENWRT_PROFILE" \
  --arg filesystem "$OPENWRT_FILESYSTEM" \
  --arg request_hash "$REQ_HASH" \
  --arg image_name "$IMAGE_NAME" \
  --arg stable_image_name "$STABLE_IMAGE_NAME" \
  --arg sha256 "$IMAGE_SHA256" \
  --argjson size "$IMAGE_SIZE" \
  --arg image_url "$IMAGE_URL" \
  --arg store_path "$STORE_PATH" \
  --arg build_at "$BUILD_AT" \
  --arg source_script "bld_openwrt.sh" \
  --argjson packages "$PACKAGES_JSON" \
  '{
    version: $version,
    target: $target,
    profile: $profile,
    filesystem: $filesystem,
    request_hash: $request_hash,
    image_name: $image_name,
    stable_image_name: $stable_image_name,
    sha256: $sha256,
    size: $size,
    image_url: $image_url,
    store_path: $store_path,
    build_at: $build_at,
    source_script: $source_script,
    packages: $packages
  }' > "$BUILD_DIR/build-manifest.json"

# Also emit a top-level copy for easy CI artifact pickup.
cp -f "$BUILD_DIR/build-manifest.json" "$OUTPUT_DIR/build-manifest.json"
cp -f "$BUILD_DIR/sha256sums.txt" "$OUTPUT_DIR/sha256sums.txt"

log "Build complete."
log "  Request hash: $REQ_HASH"
log "  Image:        $IMAGE_PATH"
log "  SHA256:       $IMAGE_SHA256"
log "  Manifest:     $BUILD_DIR/build-manifest.json"

# Machine-readable output for CI (KEY=VALUE)
cat > "$BUILD_DIR/build.env" <<EOF_ENV
REQUEST_HASH=$REQ_HASH
IMAGE_NAME=$IMAGE_NAME
STABLE_IMAGE_NAME=$STABLE_IMAGE_NAME
IMAGE_SHA256=$IMAGE_SHA256
IMAGE_SIZE=$IMAGE_SIZE
IMAGE_PATH=$BUILD_DIR/$IMAGE_NAME
STABLE_IMAGE_PATH=$BUILD_DIR/$STABLE_IMAGE_NAME
MANIFEST_PATH=$BUILD_DIR/build-manifest.json
CHECKSUMS_PATH=$BUILD_DIR/sha256sums.txt
OPENWRT_VERSION=$OPENWRT_VERSION
OPENWRT_TARGET=$OPENWRT_TARGET
OPENWRT_PROFILE=$OPENWRT_PROFILE
EOF_ENV

# Print the manifest path to stdout for convenience (preserves useful script output).
echo "$BUILD_DIR/build-manifest.json"
