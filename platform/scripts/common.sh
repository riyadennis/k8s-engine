# shellcheck shell=bash
# Shared helpers for the platform scripts. Sourced, not executed.

# Directory layout (resolved relative to this file, so scripts work from any cwd).
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLATFORM_DIR="$(cd "${SCRIPTS_DIR}/.." && pwd)"
export SCRIPTS_DIR PLATFORM_DIR

# The manifests hard-code this namespace (and the web upstream FQDNs use it).
readonly NAMESPACE="riyadennis"
# shellcheck disable=SC2034
readonly PART_OF_LABEL="app.kubernetes.io/part-of=riyadennis-platform"
# shellcheck disable=SC2034
readonly REGISTRY="public.ecr.aws/riyadennis"
# shellcheck disable=SC2034
readonly ECR_REGION="us-east-1"

# Secrets the workloads need; created by gen-secrets.sh.
# shellcheck disable=SC2034  # used by the scripts that source this file
PLATFORM_SECRETS=(jwt-keys mysql-credentials postgres-credentials pbac-db identity-admin)

log()  { printf '==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

need() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "'$cmd' is required but was not found in PATH"
  done
}

current_context() {
  kubectl config current-context 2>/dev/null || true
}

ensure_namespace() {
  kubectl apply -f "${PLATFORM_DIR}/namespace.yaml" >/dev/null
}

secret_exists() {
  kubectl -n "$NAMESPACE" get secret "$1" >/dev/null 2>&1
}

# secret_value NAME KEY -> prints the decoded value (empty if missing).
secret_value() {
  local encoded
  encoded="$(kubectl -n "$NAMESPACE" get secret "$1" -o "jsonpath={.data.${2//./\\.}}" 2>/dev/null || true)"
  [[ -n "$encoded" ]] && printf '%s' "$encoded" | base64 --decode
}

# confirm "question" -> returns 0 on y/yes. Fails closed when stdin is not a TTY.
confirm() {
  local reply
  [[ -t 0 ]] || return 1
  read -r -p "$1 [y/N] " reply
  [[ "$reply" =~ ^([yY]|[yY][eE][sS])$ ]]
}

# Render an overlay with kustomize (standalone binary if present, else kubectl's).
kustomize_build() {
  if command -v kustomize >/dev/null 2>&1; then
    kustomize build "$1"
  else
    kubectl kustomize "$1"
  fi
}
