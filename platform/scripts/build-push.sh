#!/usr/bin/env bash
#
# Build multi-arch images for web, identity-server and pbac from local checkouts
# and push them to Public ECR. (CI does the same on push to main; this is the
# manual path.)
set -euo pipefail

# shellcheck source=SCRIPTDIR/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

UI_MONOREPO_DIR="${UI_MONOREPO_DIR:-${HOME}/code/ui-monorepo}"
IDENTITY_SERVER_DIR="${IDENTITY_SERVER_DIR:-${HOME}/go/src/github.com/riyadennis/identity-server}"
PBAC_DIR="${PBAC_DIR:-${HOME}/go/src/github.com/riyadennis/pbac}"
PLATFORMS="${PLATFORMS:-linux/amd64,linux/arm64}"
BUILDER="${BUILDER:-platform-builder}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [TAG] [--only ui-monorepo|identity-server|pbac]... [--no-latest] [--no-login]

Builds and pushes (docker buildx, ${PLATFORMS}):
  ${REGISTRY}/ui-monorepo      from \$UI_MONOREPO_DIR     (context = repo root, -f apps/web/Dockerfile)
  ${REGISTRY}/identity-server  from \$IDENTITY_SERVER_DIR (Dockerfile at repo root)
  ${REGISTRY}/pbac             from \$PBAC_DIR            (Dockerfile at repo root)

Each image is tagged TAG and 'latest'. Without TAG, each image gets
'sha-<short git sha>' of its own repo (the same scheme as CI), with '-dirty'
appended when that checkout has uncommitted changes.

Options:
  --only NAME   Build only this image (repeatable).
  --no-latest   Don't also tag/push 'latest'.
  --no-login    Skip 'docker login' to public.ecr.aws (already logged in).
  -h, --help    Show this help.

Environment (defaults):
  UI_MONOREPO_DIR      ${UI_MONOREPO_DIR}
  IDENTITY_SERVER_DIR  ${IDENTITY_SERVER_DIR}
  PBAC_DIR             ${PBAC_DIR}
  PLATFORMS            ${PLATFORMS}
  BUILDER              ${BUILDER}  (docker-container buildx builder, created if missing)
EOF
}

TAG=""
ONLY=()
LATEST=true
LOGIN=true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --only)
      [[ $# -ge 2 ]] || die "--only needs an image name"
      ONLY+=("$2"); shift ;;
    --no-latest) LATEST=false ;;
    --no-login) LOGIN=false ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; die "unknown option: $1" ;;
    *)
      [[ -z "$TAG" ]] || { usage >&2; die "unexpected argument: $1"; }
      TAG="$1" ;;
  esac
  shift
done

for name in "${ONLY[@]+"${ONLY[@]}"}"; do
  case "$name" in ui-monorepo|identity-server|pbac) ;; *) die "unknown image '${name}'" ;; esac
done

need docker git
docker buildx version >/dev/null 2>&1 || die "docker buildx is required"

selected() {
  [[ ${#ONLY[@]} -eq 0 ]] && return 0
  [[ " ${ONLY[*]} " == *" $1 "* ]]
}

if [[ "$LOGIN" == true ]]; then
  need aws
  log "Logging Docker in to public.ecr.aws"
  aws ecr-public get-login-password --region "$ECR_REGION" \
    | docker login --username AWS --password-stdin public.ecr.aws >/dev/null
fi

# Multi-platform builds that push need a docker-container builder (the default
# 'docker' driver can't produce multi-arch manifests without the containerd store).
if ! docker buildx inspect "$BUILDER" >/dev/null 2>&1; then
  log "Creating buildx builder ${BUILDER}"
  docker buildx create --name "$BUILDER" --driver docker-container --bootstrap >/dev/null
fi

tag_for() {
  local dir="$1" sha
  if [[ -n "$TAG" ]]; then
    printf '%s' "$TAG"
    return
  fi
  sha="$(git -C "$dir" rev-parse --short=7 HEAD)"
  if [[ -n "$(git -C "$dir" status --porcelain --untracked-files=no)" ]]; then
    printf 'sha-%s-dirty' "$sha"
  else
    printf 'sha-%s' "$sha"
  fi
}

# Built tags, one variable per image (bash 3.2 on macOS has no associative arrays).
BUILT_ui_monorepo=""
BUILT_identity_server=""
BUILT_pbac=""

# build NAME DIR DOCKERFILE(relative to DIR)
build() {
  local name="$1" dir="$2" dockerfile="$3" tag image args
  selected "$name" || return 0
  [[ -d "$dir" ]] || die "${name}: source directory ${dir} not found (set the env var override)"
  [[ -f "${dir}/${dockerfile}" ]] || die "${name}: ${dir}/${dockerfile} not found"

  tag="$(tag_for "$dir")"
  image="${REGISTRY}/${name}"
  [[ "$tag" == *-dirty ]] && warn "${name}: working tree has uncommitted changes; tagging ${tag}"

  args=(--builder "$BUILDER" --platform "$PLATFORMS" --push
        -f "${dir}/${dockerfile}" -t "${image}:${tag}")
  [[ "$LATEST" == true && "$tag" != latest ]] && args+=(-t "${image}:latest")
  args+=(--label "org.opencontainers.image.revision=$(git -C "$dir" rev-parse HEAD)")

  log "Building ${image}:${tag} from ${dir}"
  docker buildx build "${args[@]}" "$dir"
  printf -v "BUILT_${name//-/_}" '%s' "$tag"
}

build ui-monorepo     "$UI_MONOREPO_DIR"     apps/web/Dockerfile
build identity-server "$IDENTITY_SERVER_DIR" Dockerfile
build pbac            "$PBAC_DIR"            Dockerfile

echo
log "Pushed:"
for name in ui-monorepo identity-server pbac; do
  var="BUILT_${name//-/_}"
  [[ -n "${!var}" ]] && info "${REGISTRY}/${name}:${!var}"
done

echo
info "Deploy these exact tags with:"
info "  WEB_TAG=${BUILT_ui_monorepo:-latest} IDENTITY_TAG=${BUILT_identity_server:-latest} PBAC_TAG=${BUILT_pbac:-latest} \\"
info "    ${SCRIPTS_DIR}/deploy.sh <minikube|aws>"
