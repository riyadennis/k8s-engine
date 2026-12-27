#!/usr/bin/env bash
#
# Deploy the platform (web + identity-server + pbac [+ in-cluster DBs]) with one
# of the kustomize overlays, to the current kubectl context.
set -euo pipefail

# shellcheck source=SCRIPTDIR/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") <minikube|aws> [TAG] [--yes] [--timeout DURATION]

Deploys platform/overlays/<overlay> to the CURRENT kubectl context:
  1. checks the context (minikube overlay switches to context 'minikube' unless --yes;
     aws asks for confirmation unless --yes)
  2. creates the namespace and any missing Secrets (gen-secrets.sh)
  3. aws only: checks cert-manager/ingress-nginx and applies the ClusterIssuer
  4. renders the overlay (with image tag / domain overrides) and applies it
  5. waits for the rollouts and prints the URL

Arguments:
  TAG                 Image tag for all three images (default: latest). Committed
                      files are never edited; overrides are applied in a temp
                      kustomization that wraps the overlay.
Options:
  --yes, -y           Don't ask; also allows the minikube overlay on another context.
  --timeout DURATION  Rollout wait timeout (default: 300s).
  -h, --help          Show this help.

Environment:
  WEB_TAG, IDENTITY_TAG, PBAC_TAG  Per-image tag overrides (win over TAG).
  DOMAIN        aws: public hostname (replaces the riyadennis.com placeholder).
  ACME_EMAIL    aws: email for the Let's Encrypt ClusterIssuer (needed the first
                time, when the ClusterIssuer doesn't exist yet).
  ADMIN_EMAIL   Passed to gen-secrets.sh when identity-admin must be created.

Examples:
  $(basename "$0") minikube
  DOMAIN=riyadennis.com ACME_EMAIL=me@example.com $(basename "$0") aws sha-1a2b3c4
EOF
}

OVERLAY=""
TAG=""
YES=false
TIMEOUT="300s"
while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes) YES=true ;;
    --timeout)
      [[ $# -ge 2 ]] || die "--timeout needs a value"
      TIMEOUT="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; die "unknown option: $1" ;;
    *)
      if [[ -z "$OVERLAY" ]]; then OVERLAY="$1"
      elif [[ -z "$TAG" ]]; then TAG="$1"
      else usage >&2; die "unexpected argument: $1"
      fi ;;
  esac
  shift
done

[[ -n "$OVERLAY" ]] || { usage >&2; exit 2; }
[[ "$OVERLAY" == minikube || "$OVERLAY" == aws ]] || die "overlay must be 'minikube' or 'aws', got '${OVERLAY}'"
OVERLAY_DIR="${PLATFORM_DIR}/overlays/${OVERLAY}"
[[ -d "$OVERLAY_DIR" ]] || die "missing overlay directory ${OVERLAY_DIR}"

TAG="${TAG:-latest}"
WEB_TAG="${WEB_TAG:-$TAG}"
IDENTITY_TAG="${IDENTITY_TAG:-$TAG}"
PBAC_TAG="${PBAC_TAG:-$TAG}"
DOMAIN="${DOMAIN:-}"

need kubectl

# --- 1. context check -----------------------------------------------------------
CTX="$(current_context)"
[[ -n "$CTX" ]] || die "no current kubectl context (kubectl config current-context)"
log "kubectl context: ${CTX}"

if [[ "$OVERLAY" == minikube ]]; then
  if [[ "$CTX" != minikube ]]; then
    if [[ "$YES" == true ]]; then
      warn "deploying the minikube overlay to context '${CTX}' (--yes)"
    else
      kubectl config get-contexts -o name 2>/dev/null | grep -qx minikube \
        || die "no kubectl context named 'minikube' exists (current: '${CTX}').
       Start it with 'minikube start', or pass --yes to deploy to the current context."
      log "Switching kubectl context: ${CTX} -> minikube"
      kubectl config use-context minikube >/dev/null
      CTX=minikube
    fi
  fi
  if command -v minikube >/dev/null 2>&1; then
    minikube status >/dev/null 2>&1 || die "minikube is not running; start it with 'minikube start'"
    log "Enabling the minikube ingress addon (idempotent)"
    minikube addons enable ingress >/dev/null
    # The controller's admission webhook must be up before an Ingress can be applied.
    kubectl -n ingress-nginx rollout status deployment/ingress-nginx-controller --timeout=180s >/dev/null \
      || warn "ingress-nginx controller is not ready yet; applying the Ingress may fail"
  else
    warn "minikube CLI not found; make sure an nginx ingress controller is installed"
  fi
else
  if [[ "$YES" != true ]]; then
    confirm "Deploy the aws overlay to context '${CTX}'?" || die "aborted (use --yes to skip this prompt)"
  fi
fi

# --- 2. namespace and secrets --------------------------------------------------
log "Ensuring namespace ${NAMESPACE}"
ensure_namespace

missing=()
for s in "${PLATFORM_SECRETS[@]}"; do
  secret_exists "$s" || missing+=("$s")
done
if [[ ${#missing[@]} -gt 0 ]]; then
  log "Creating missing secrets: ${missing[*]}"
  "${SCRIPTS_DIR}/gen-secrets.sh"
else
  log "All secrets present"
fi

# --- 3. aws prerequisites ------------------------------------------------------
if [[ "$OVERLAY" == aws ]]; then
  kubectl get crd clusterissuers.cert-manager.io >/dev/null 2>&1 \
    || die "cert-manager is not installed (ui-monorepo/deploy/README.md step 4)"
  kubectl get ingressclass nginx >/dev/null 2>&1 \
    || warn "IngressClass 'nginx' not found; install ingress-nginx (ui-monorepo/deploy/README.md step 4)"

  issuer_file="${OVERLAY_DIR}/cluster-issuer/clusterissuer.yaml"
  if [[ -n "${ACME_EMAIL:-}" ]]; then
    log "Applying ClusterIssuer letsencrypt-prod (email ${ACME_EMAIL})"
    sed "s|you@example.com|${ACME_EMAIL}|" "$issuer_file" | kubectl apply -f - >/dev/null
  elif kubectl get clusterissuer letsencrypt-prod >/dev/null 2>&1; then
    log "ClusterIssuer letsencrypt-prod exists (set ACME_EMAIL to update it)"
  else
    die "ClusterIssuer letsencrypt-prod does not exist; rerun with ACME_EMAIL=you@example.com"
  fi
  [[ -n "$DOMAIN" ]] || warn "DOMAIN not set; using the host in overlays/aws/ingress.yaml (riyadennis.com)"
fi

# --- 4. render and apply -------------------------------------------------------
WORK="$(mktemp -d "${TMPDIR:-/tmp}/platform-deploy.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
# kustomize refuses absolute resource paths, so link the platform dir in.
ln -s "$PLATFORM_DIR" "${WORK}/platform"
{
  cat <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - platform/overlays/${OVERLAY}
images:
  - name: ${REGISTRY}/ui-monorepo
    newTag: "${WEB_TAG}"
  - name: ${REGISTRY}/identity-server
    newTag: "${IDENTITY_TAG}"
  - name: ${REGISTRY}/pbac
    newTag: "${PBAC_TAG}"
EOF
  if [[ "$OVERLAY" == aws && -n "$DOMAIN" ]]; then
    cat <<EOF
patches:
  - target:
      kind: Ingress
    patch: |-
      - op: replace
        path: /spec/rules/0/host
        value: "${DOMAIN}"
      - op: replace
        path: /spec/tls/0/hosts/0
        value: "${DOMAIN}"
EOF
  fi
} >"${WORK}/kustomization.yaml"

log "Rendering overlay '${OVERLAY}' (web:${WEB_TAG} identity-server:${IDENTITY_TAG} pbac:${PBAC_TAG})"
kustomize_build "$WORK" >"${WORK}/rendered.yaml"

existing_deploys=()
for d in web identity-server pbac; do
  kubectl -n "$NAMESPACE" get deployment "$d" >/dev/null 2>&1 && existing_deploys+=("deployment/${d}")
done

log "Applying"
kubectl apply -f "${WORK}/rendered.yaml"

# Re-applying an unchanged ':latest' spec doesn't restart anything, so restart
# Deployments that already existed to pull the newest ':latest' images.
if [[ "$WEB_TAG $IDENTITY_TAG $PBAC_TAG" == *latest* && ${#existing_deploys[@]} -gt 0 ]]; then
  log "Restarting existing Deployments to pull ':latest' images"
  kubectl -n "$NAMESPACE" rollout restart "${existing_deploys[@]}"
fi

# --- 5. wait -------------------------------------------------------------------
log "Waiting for rollouts (timeout ${TIMEOUT} each)"
targets=()
for sts in postgres; do
  kubectl -n "$NAMESPACE" get statefulset "$sts" >/dev/null 2>&1 && targets+=("statefulset/${sts}")
done
targets+=(deployment/identity-server deployment/pbac deployment/web)

failed=false
for t in "${targets[@]}"; do
  if ! kubectl -n "$NAMESPACE" rollout status "$t" --timeout="$TIMEOUT"; then
    failed=true
    warn "${t} did not become ready"
  fi
done

kubectl -n "$NAMESPACE" get pods -o wide

if [[ "$failed" == true ]]; then
  cat >&2 <<EOF

Some workloads are not ready. Useful next steps:
  kubectl -n ${NAMESPACE} get events --sort-by=.lastTimestamp | tail -20
  kubectl -n ${NAMESPACE} describe pod -l app.kubernetes.io/name=<web|identity-server|pbac>
  kubectl -n ${NAMESPACE} logs deploy/identity-server -c wait-for-postgres
  kubectl -n ${NAMESPACE} logs deploy/pbac --previous
See platform/README.md "Troubleshooting".
EOF
  exit 1
fi

# --- 6. where to go ------------------------------------------------------------
echo
if [[ "$OVERLAY" == minikube ]]; then
  MK_IP="$(minikube ip 2>/dev/null || echo '<minikube ip>')"
  cat <<EOF
Deployed. The Ingress serves http://platform.local

  macOS with the docker driver (the default on Apple silicon):
    echo "127.0.0.1 platform.local" | sudo tee -a /etc/hosts
    minikube tunnel            # keep running in another terminal
  Other drivers (hyperkit, qemu, virtualbox, Linux):
    echo "${MK_IP} platform.local" | sudo tee -a /etc/hosts

  Without the Ingress:
    kubectl -n ${NAMESPACE} port-forward svc/web 8080:80   # then http://localhost:8080

Smoke test:
  ${SCRIPTS_DIR}/smoke-test.sh http://platform.local
EOF
else
  HOST="${DOMAIN:-riyadennis.com}"
  cat <<EOF
Deployed. https://${HOST}

  Certificate status (Ready=True once DNS points at the node and HTTP-01 passes):
    kubectl -n ${NAMESPACE} get certificate
Smoke test:
  ${SCRIPTS_DIR}/smoke-test.sh https://${HOST}
EOF
fi
cat <<EOF

Admin credentials:
  kubectl -n ${NAMESPACE} get secret identity-admin -o jsonpath='{.data.ADMIN_EMAIL}' | base64 --decode; echo
  kubectl -n ${NAMESPACE} get secret identity-admin -o jsonpath='{.data.ADMIN_PASSWORD}' | base64 --decode; echo
EOF
