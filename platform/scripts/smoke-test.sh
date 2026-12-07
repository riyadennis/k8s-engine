#!/usr/bin/env bash
#
# End-to-end check through the public entry point (web/nginx), exercising the
# same paths the browser uses: /, /api/identity/*, /api/pbac/*.
set -euo pipefail

# shellcheck source=SCRIPTDIR/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") <base-url> [-k|--insecure]

Examples:
  $(basename "$0") http://platform.local
  $(basename "$0") http://localhost:8080        # via kubectl port-forward svc/web 8080:80
  $(basename "$0") https://riyadennis.com

Checks:
  GET  /                                  200 (web)
  GET  /api/identity/liveness             200
  POST /api/identity/login (Basic, admin) 200 + access_token
  GET  /api/identity/user/me              200, role admin
  GET  /api/pbac/policies (no token)      401
  GET  /api/pbac/policies (Bearer)        200
  POST /api/pbac/policies                 201 (structured definition)
  POST /api/pbac/policies/{id}/evaluate   200, allow true
  DELETE /api/pbac/policies/{id}          204

Admin credentials come from ADMIN_EMAIL / ADMIN_PASSWORD if set, otherwise
from Secret identity-admin via kubectl (current context).
Options:
  -k, --insecure  Don't verify TLS (e.g. Let's Encrypt staging certificates).
EOF
}

BASE_URL=""
CURL_TLS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -k|--insecure) CURL_TLS=(--insecure) ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; die "unknown option: $1" ;;
    *)
      [[ -z "$BASE_URL" ]] || { usage >&2; die "unexpected argument: $1"; }
      BASE_URL="${1%/}" ;;
  esac
  shift
done
[[ -n "$BASE_URL" ]] || { usage >&2; exit 2; }

need curl

umask 077
WORK="$(mktemp -d "${TMPDIR:-/tmp}/platform-smoke.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# json_get FILE KEY -> top-level string/number/bool value, or empty.
json_get() {
  if command -v jq >/dev/null 2>&1; then
    jq -r --arg k "$2" 'if type == "object" and has($k) and .[$k] != null then .[$k] | tostring else empty end' "$1" 2>/dev/null || true
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import json,sys
try:
    v=json.load(open(sys.argv[1])).get(sys.argv[2])
except Exception:
    v=None
print("" if v is None else (str(v).lower() if isinstance(v,bool) else v))' "$1" "$2"
  else
    sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" "$1" | head -n1
  fi
}

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf '  PASS  %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$*"; }

BODY="${WORK}/body"
# req METHOD PATH [curl args...] -> sets CODE, body in $BODY
req() {
  local method="$1" path="$2"; shift 2
  CODE="$(curl -sS "${CURL_TLS[@]+"${CURL_TLS[@]}"}" -o "$BODY" -w '%{http_code}' \
    -X "$method" --max-time 15 "$@" "${BASE_URL}${path}" 2>"${WORK}/curl.err" || true)"
  [[ -n "$CODE" && "$CODE" != 000 ]] || CODE="000 ($(tr -d '\n' <"${WORK}/curl.err"))"
}

# check NAME EXPECTED_CODE -> pass/fail on $CODE
check() {
  if [[ "$CODE" == "$2" ]]; then
    pass "$1 -> $CODE"
    return 0
  fi
  fail "$1 -> $CODE (expected $2): $(head -c 300 "$BODY" 2>/dev/null || true)"
  return 1
}

# --- admin credentials -----------------------------------------------------------
EMAIL="${ADMIN_EMAIL:-}"
PASSWORD="${ADMIN_PASSWORD:-}"
if [[ -z "$EMAIL" || -z "$PASSWORD" ]]; then
  need kubectl base64
  EMAIL="$(secret_value identity-admin ADMIN_EMAIL || true)"
  PASSWORD="$(secret_value identity-admin ADMIN_PASSWORD || true)"
  [[ -n "$EMAIL" && -n "$PASSWORD" ]] || die "no admin credentials: set ADMIN_EMAIL/ADMIN_PASSWORD or create Secret identity-admin"
fi
# Credentials and the token go to curl via config files, never on the command line.
printf 'user = "%s:%s"\n' "$EMAIL" "$PASSWORD" >"${WORK}/basic.cfg"

log "Smoke testing ${BASE_URL} as ${EMAIL}"

# --- web + identity --------------------------------------------------------------
req GET / ; check "GET / (web)" 200 || true
req GET /api/identity/liveness ; check "GET /api/identity/liveness" 200 || true

TOKEN=""
req POST /api/identity/login -K "${WORK}/basic.cfg"
if check "POST /api/identity/login" 200; then
  TOKEN="$(json_get "$BODY" access_token)"
  if [[ -n "$TOKEN" ]]; then pass "login returned access_token"; else fail "login response has no access_token"; fi
fi

if [[ -z "$TOKEN" ]]; then
  printf '\n%d passed, %d failed (cannot continue without a token)\n' "$PASS" "$FAIL"
  exit 1
fi
printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" >"${WORK}/bearer.cfg"
JSON=(-H "Content-Type: application/json")

req GET /api/identity/user/me -K "${WORK}/bearer.cfg"
if check "GET /api/identity/user/me" 200; then
  role="$(json_get "$BODY" role)"
  if [[ "$role" == admin ]]; then pass "user/me role=admin"; else fail "user/me role='${role}' (expected admin)"; fi
fi

# --- pbac ------------------------------------------------------------------------
req GET /api/pbac/policies ; check "GET /api/pbac/policies without token" 401 || true
req GET /api/pbac/policies -K "${WORK}/bearer.cfg" ; check "GET /api/pbac/policies with token" 200 || true

stamp="$(date +%s)"
module="smoke_${stamp}"
cat >"${WORK}/policy.json" <<EOF
{
  "name": "smoke-test-${stamp}",
  "description": "Created by k8s-engine/platform/scripts/smoke-test.sh; safe to delete",
  "definition": {
    "module": "${module}",
    "default": "deny",
    "rules": [
      { "effect": "allow", "when": { "field": "role", "op": "eq", "value": "admin" } }
    ]
  }
}
EOF

req POST /api/pbac/policies -K "${WORK}/bearer.cfg" "${JSON[@]}" --data-binary "@${WORK}/policy.json"
POLICY_ID=""
if check "POST /api/pbac/policies" 201; then
  POLICY_ID="$(json_get "$BODY" id)"
  [[ -n "$POLICY_ID" ]] || fail "create response has no id"
fi

if [[ -n "$POLICY_ID" ]]; then
  req POST "/api/pbac/policies/${POLICY_ID}/evaluate" -K "${WORK}/bearer.cfg" "${JSON[@]}" \
    --data-binary "{\"input\":{\"role\":\"admin\"},\"query\":\"data.${module}.allow\"}"
  if check "POST /api/pbac/policies/{id}/evaluate" 200; then
    allow="$(json_get "$BODY" allow)"
    if [[ "$allow" == true ]]; then pass "evaluate allow=true"; else fail "evaluate allow='${allow}' (expected true)"; fi
  fi

  req DELETE "/api/pbac/policies/${POLICY_ID}" -K "${WORK}/bearer.cfg"
  check "DELETE /api/pbac/policies/{id}" 204 || true
fi

echo
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
