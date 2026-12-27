#!/usr/bin/env bash
#
# Remove what deploy.sh applied. By default keeps the namespace, the Secrets and
# the database PVCs, so a later deploy comes back with the same data and keys.
set -euo pipefail

# shellcheck source=SCRIPTDIR/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") <minikube|aws> [--purge] [--yes]

Deletes the resources of platform/overlays/<overlay> from the CURRENT context.

Options:
  --purge     Also delete the database PVCs (all data), the platform Secrets
              (JWT keys, DB and admin credentials) and the ${NAMESPACE} namespace.
  --yes, -y   Don't ask for confirmation; also allows the minikube overlay on a
              context other than 'minikube'.
  -h, --help  Show this help.

Left in place: the cluster-scoped ClusterIssuer letsencrypt-prod (aws), and the
ingress-nginx / cert-manager installations.
EOF
}

OVERLAY=""
PURGE=false
YES=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --purge) PURGE=true ;;
    -y|--yes) YES=true ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; die "unknown option: $1" ;;
    *)
      [[ -z "$OVERLAY" ]] || { usage >&2; die "unexpected argument: $1"; }
      OVERLAY="$1" ;;
  esac
  shift
done

[[ -n "$OVERLAY" ]] || { usage >&2; exit 2; }
[[ "$OVERLAY" == minikube || "$OVERLAY" == aws ]] || die "overlay must be 'minikube' or 'aws', got '${OVERLAY}'"
OVERLAY_DIR="${PLATFORM_DIR}/overlays/${OVERLAY}"

need kubectl

CTX="$(current_context)"
[[ -n "$CTX" ]] || die "no current kubectl context"
log "kubectl context: ${CTX}"

if [[ "$OVERLAY" == minikube && "$CTX" != minikube && "$YES" != true ]]; then
  die "refusing to tear down the minikube overlay on context '${CTX}' (pass --yes to override)"
fi

if [[ "$YES" != true ]]; then
  what="the '${OVERLAY}' workloads in ${NAMESPACE}"
  [[ "$PURGE" == true ]] && what="${what}, AND all database data, secrets and the namespace"
  confirm "Delete ${what} on context '${CTX}'?" || die "aborted (use --yes to skip this prompt)"
fi

log "Deleting overlay '${OVERLAY}' resources"
kustomize_build "$OVERLAY_DIR" | kubectl delete --ignore-not-found -f -
# Older hash-suffixed ConfigMaps from earlier config versions aren't in the render.
kubectl -n "$NAMESPACE" delete configmap --ignore-not-found -l "$PART_OF_LABEL"

if [[ "$PURGE" == true ]]; then
  log "Deleting database PVCs"
  # `mysql` is kept only to sweep up a leftover PVC on clusters that predate the
  # MySQL->Postgres migration; the platform no longer deploys MySQL.
  kubectl -n "$NAMESPACE" delete pvc --ignore-not-found -l 'app.kubernetes.io/name in (mysql,postgres)'
  log "Deleting secrets: ${PLATFORM_SECRETS[*]}"
  kubectl -n "$NAMESPACE" delete secret --ignore-not-found "${PLATFORM_SECRETS[@]}"
  log "Deleting namespace ${NAMESPACE} (also removes the TLS certificate secret)"
  kubectl delete namespace "$NAMESPACE" --ignore-not-found
else
  info "Kept: namespace ${NAMESPACE}, secrets, database PVCs (use --purge to remove them)"
fi

log "Done"
