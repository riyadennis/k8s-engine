#!/usr/bin/env bash
#
# Create the platform's Kubernetes Secrets in the current kubectl context.
# Idempotent: existing Secrets are left alone unless --force is given.
# Nothing is written inside the repo; key material lives in a private temp dir
# that is removed on exit.
set -euo pipefail

# shellcheck source=SCRIPTDIR/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") [--force] [--only NAME]... [-h|--help]

Creates these Secrets in namespace ${NAMESPACE} (skipping any that already exist):
  jwt-keys              private.pem, public.pem      (fresh RSA-2048 keypair)
  postgres-credentials  POSTGRES_PASSWORD
  pbac-db               DATABASE_URL (postgres://pbac:<pw>@postgres:5432/pbac?sslmode=disable)
  identity-db           POSTGRES_HOST, POSTGRES_PORT, POSTGRES_DATABASE,
                        POSTGRES_USERNAME, POSTGRES_PASSWORD, POSTGRES_SSLMODE
                        (in-cluster postgres:5432/identity, shared pg password)
  identity-admin        ADMIN_EMAIL, ADMIN_PASSWORD  (password printed once at the end)

Options:
  --force       Regenerate the selected Secrets even if they exist. Refused for the
                database Secrets while database PVCs exist (the databases keep their
                original passwords; see platform/README.md).
  --only NAME   Only handle this Secret (repeatable), e.g. --only jwt-keys.
  -h, --help    Show this help.

Environment:
  ADMIN_EMAIL   Admin user email for identity-admin (prompted for if unset and
                stdin is a terminal).

Examples:
  $(basename "$0")                          # first-time setup
  $(basename "$0") --force --only jwt-keys  # rotate the JWT signing keys
EOF
}

FORCE=false
ONLY=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=true ;;
    --only)
      [[ $# -ge 2 ]] || die "--only needs a secret name"
      ONLY+=("$2"); shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
  shift
done

for name in "${ONLY[@]+"${ONLY[@]}"}"; do
  [[ " ${PLATFORM_SECRETS[*]} " == *" ${name} "* ]] || die "unknown secret '${name}' (expected one of: ${PLATFORM_SECRETS[*]})"
done

need kubectl openssl base64

selected() {
  [[ ${#ONLY[@]} -eq 0 ]] && return 0
  [[ " ${ONLY[*]} " == *" $1 "* ]]
}

# should_create NAME -> 0 if the secret should be (re)generated now.
should_create() {
  selected "$1" || return 1
  if secret_exists "$1"; then
    if [[ "$FORCE" == true ]]; then
      info "$1: exists, regenerating (--force)"
      return 0
    fi
    info "$1: exists, skipping"
    return 1
  fi
  return 0
}

umask 077
WORK="$(mktemp -d "${TMPDIR:-/tmp}/platform-secrets.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# Random URL-safe password (hex), so it can go into DATABASE_URL unescaped.
rand_hex() { openssl rand -hex "${1:-24}"; }

# write_file NAME VALUE -> path of a private temp file holding VALUE (no newline).
# Values go through files, not --from-literal, so they never appear in `ps`.
write_file() {
  local path="${WORK}/$1"
  printf '%s' "$2" >"$path"
  printf '%s' "$path"
}

# apply_secret NAME --from-file=KEY=PATH... (create-or-update, labelled)
apply_secret() {
  local name="$1"; shift
  kubectl -n "$NAMESPACE" create secret generic "$name" "$@" --dry-run=client -o yaml \
    | kubectl label --local -f - "$PART_OF_LABEL" -o yaml \
    | kubectl apply -f - >/dev/null
  info "$name: created"
}

db_pvcs_exist() {
  [[ -n "$(kubectl -n "$NAMESPACE" get pvc -l 'app.kubernetes.io/name=postgres' -o name 2>/dev/null || true)" ]]
}

log "Context: $(current_context), namespace: ${NAMESPACE}"
ensure_namespace

if [[ "$FORCE" == true ]] && db_pvcs_exist; then
  for name in postgres-credentials; do
    if selected "$name" && secret_exists "$name"; then
      die "refusing to --force '${name}': database volumes already exist and keep their original passwords.
       Rotate the password inside the database first, then update the Secret by hand,
       or run teardown.sh --purge to start from empty databases. To rotate only the JWT
       keys use: $(basename "$0") --force --only jwt-keys"
    fi
  done
fi

ADMIN_PASSWORD_GENERATED=""

# --- jwt-keys -----------------------------------------------------------------
if should_create jwt-keys; then
  openssl genrsa -out "${WORK}/genrsa.pem" 2048 2>/dev/null
  # PKCS#1 ("RSA PRIVATE KEY") to match identity-server's own key format.
  # OpenSSL 3 needs -traditional for that; LibreSSL (macOS) emits PKCS#1 by default.
  if ! openssl rsa -in "${WORK}/genrsa.pem" -out "${WORK}/private.pem" -traditional 2>/dev/null; then
    openssl rsa -in "${WORK}/genrsa.pem" -out "${WORK}/private.pem" 2>/dev/null
  fi
  openssl rsa -in "${WORK}/private.pem" -pubout -out "${WORK}/public.pem" 2>/dev/null
  apply_secret jwt-keys \
    --from-file=private.pem="${WORK}/private.pem" \
    --from-file=public.pem="${WORK}/public.pem"
fi

# --- postgres-credentials + pbac-db -------------------------------------------
PG_PASSWORD=""
if should_create postgres-credentials; then
  PG_PASSWORD="$(rand_hex)"
  apply_secret postgres-credentials \
    --from-file=POSTGRES_PASSWORD="$(write_file pg_pw "$PG_PASSWORD")"
fi

if should_create pbac-db; then
  if [[ -z "$PG_PASSWORD" ]]; then
    PG_PASSWORD="$(secret_value postgres-credentials POSTGRES_PASSWORD || true)"
    [[ -n "$PG_PASSWORD" ]] || die "pbac-db needs postgres-credentials (create it first, or create pbac-db by hand for RDS)"
  fi
  apply_secret pbac-db \
    --from-file=DATABASE_URL="$(write_file pbac_url "postgres://pbac:${PG_PASSWORD}@postgres:5432/pbac?sslmode=disable")"
fi

# --- identity-db --------------------------------------------------------------
# identity-server reads six discrete POSTGRES_* vars (not a URL). In-cluster it
# shares the postgres StatefulSet, whose init script (postgres.yaml) created the
# `identity` db/user with this same POSTGRES_PASSWORD. For RDS, create this Secret
# by hand instead (distinct host/password, sslmode=require).
if should_create identity-db; then
  if [[ -z "$PG_PASSWORD" ]]; then
    PG_PASSWORD="$(secret_value postgres-credentials POSTGRES_PASSWORD || true)"
    [[ -n "$PG_PASSWORD" ]] || die "identity-db needs postgres-credentials (create it first, or create identity-db by hand for RDS)"
  fi
  apply_secret identity-db \
    --from-file=POSTGRES_HOST="$(write_file identity_host postgres)" \
    --from-file=POSTGRES_PORT="$(write_file identity_port 5432)" \
    --from-file=POSTGRES_DATABASE="$(write_file identity_db identity)" \
    --from-file=POSTGRES_USERNAME="$(write_file identity_user identity)" \
    --from-file=POSTGRES_PASSWORD="$(write_file identity_pw "$PG_PASSWORD")" \
    --from-file=POSTGRES_SSLMODE="$(write_file identity_sslmode disable)"
fi

# --- identity-admin -----------------------------------------------------------
if should_create identity-admin; then
  email="${ADMIN_EMAIL:-}"
  if [[ -z "$email" ]]; then
    [[ -t 0 ]] || die "ADMIN_EMAIL is not set and stdin is not a terminal; run with ADMIN_EMAIL=you@example.com"
    read -r -p "    Admin email for identity-server: " email
  fi
  [[ "$email" == *@*.* ]] || die "'${email}' does not look like an email address"
  ADMIN_PASSWORD_GENERATED="$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | cut -c1-24)"
  apply_secret identity-admin \
    --from-file=ADMIN_EMAIL="$(write_file admin_email "$email")" \
    --from-file=ADMIN_PASSWORD="$(write_file admin_pw "$ADMIN_PASSWORD_GENERATED")"
  ADMIN_EMAIL_GENERATED="$email"
fi

log "Secrets in ${NAMESPACE}:"
kubectl -n "$NAMESPACE" get secrets -l "$PART_OF_LABEL" 2>/dev/null | sed 's/^/    /' || true

if [[ -n "$ADMIN_PASSWORD_GENERATED" ]]; then
  cat <<EOF

    Admin login (shown once; also retrievable later with kubectl, see README):
      email:    ${ADMIN_EMAIL_GENERATED}
      password: ${ADMIN_PASSWORD_GENERATED}

EOF
fi

if selected jwt-keys && [[ "$FORCE" == true ]]; then
  info "JWT keys rotated. Restart the services so they pick up the new keys:"
  info "  kubectl -n ${NAMESPACE} rollout restart deployment/identity-server deployment/pbac"
fi
