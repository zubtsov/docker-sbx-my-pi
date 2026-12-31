#!/usr/bin/env bash
# Build (and optionally push) the my-pi sandbox kit set.
#
# Environment overrides:
#   REGISTRY    Registry/namespace            (default: ghcr.io/zubtsov)
#   IMAGE       Image name                    (default: my-pi)
#   TAG         Image tag                     (default: latest)
#   PLATFORMS   Target platforms              (default: linux/amd64,linux/arm64)
#   PUSH        1 = push, 0 = load locally    (default: 1; PUSH=0 needs one platform)
#   BUILDER     buildx builder name           (default: current, or creates sbx-kit)
#   DESCRIPTOR  Kit descriptor                (default: set.yaml)
#   CONTEXT     Build context directory       (default: repository root)
#   EXTRA_ARGS  Extra `docker buildx build` arguments (whitespace-separated)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh disable=SC1091
. "$SCRIPT_DIR/common.sh"

REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REGISTRY="${REGISTRY:-ghcr.io/zubtsov}"
IMAGE="${IMAGE:-my-pi}"
TAG="${TAG:-latest}"
PLATFORMS="${PLATFORMS:-linux/amd64,linux/arm64}"
PUSH="${PUSH:-1}"
CONTEXT="${CONTEXT:-$REPO_ROOT}"
DESCRIPTOR="${DESCRIPTOR:-set.yaml}"
BUILDER="${BUILDER:-}"

case "$DESCRIPTOR" in
  /*) descriptor_path="$DESCRIPTOR" ;;
  *) descriptor_path="$REPO_ROOT/$DESCRIPTOR" ;;
esac
[ -f "$descriptor_path" ] || die "descriptor not found: $descriptor_path"

require_cmd docker
docker buildx version >/dev/null 2>&1 || die "docker buildx is required"

current_buildx_driver() {
  docker buildx inspect 2>/dev/null | awk -F': ' '/^Driver:/{print $2}'
}

if [ -z "$BUILDER" ] && [ "$(current_buildx_driver || true)" != "docker-container" ]; then
  BUILDER="${BUILDER_NAME:-sbx-kit}"
fi
if [ -n "$BUILDER" ]; then
  if ! docker buildx inspect "$BUILDER" >/dev/null 2>&1; then
    log "Creating buildx builder '$BUILDER' (docker-container driver)"
    docker buildx create --name "$BUILDER" --driver docker-container --bootstrap >/dev/null
  fi
  builder_args=(--builder "$BUILDER")
else
  builder_args=()
fi

image_ref="${REGISTRY%/}/${IMAGE}:${TAG}"
build_args=(build "$CONTEXT" -f "$descriptor_path" --platform "$PLATFORMS" -t "$image_ref")

if [ "$PUSH" = "1" ]; then
  build_args+=(--push)
else
  case "$PLATFORMS" in
    *,*) die "PUSH=0 loads a single platform; got PLATFORMS=$PLATFORMS" ;;
  esac
  build_args+=(--load)
fi

if [ "${#builder_args[@]}" -gt 0 ]; then
  build_args+=("${builder_args[@]}")
fi
if [ -n "${EXTRA_ARGS:-}" ]; then
  # shellcheck disable=SC2206 # EXTRA_ARGS is intentionally word-split
  build_args+=(${EXTRA_ARGS})
fi

log "Building $image_ref ($PLATFORMS)"
docker buildx "${build_args[@]}"
log "Built $image_ref"
