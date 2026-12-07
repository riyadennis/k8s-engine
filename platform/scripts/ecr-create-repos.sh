#!/usr/bin/env bash
#
# Create the three Public ECR repositories (idempotent).
set -euo pipefail

# shellcheck source=SCRIPTDIR/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") [-h|--help]

Creates Public ECR repositories ui-monorepo, identity-server and pbac in
${ECR_REGION} (Public ECR's API region). Existing repositories are left alone.
Requires AWS credentials allowed to call ecr-public:CreateRepository.
Images end up at ${REGISTRY}/<repo> (the registry alias must be 'riyadennis').
EOF
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  "") ;;
  *) usage >&2; die "unexpected argument: $1" ;;
esac

need aws

REPOS=(ui-monorepo identity-server pbac)

for repo in "${REPOS[@]}"; do
  if out="$(aws ecr-public create-repository --repository-name "$repo" --region "$ECR_REGION" \
      --query 'repository.repositoryUri' --output text 2>&1)"; then
    log "created ${repo}: ${out}"
  elif [[ "$out" == *RepositoryAlreadyExistsException* ]]; then
    log "exists  ${repo}"
  else
    die "creating ${repo} failed: ${out}"
  fi
done

# shellcheck disable=SC2016  # backticks are JMESPath literals, not shell
alias_name="$(aws ecr-public describe-registries --region "$ECR_REGION" \
  --query 'registries[0].aliases[?primaryRegistryAlias==`true`].name | [0]' --output text 2>/dev/null || true)"
if [[ -n "$alias_name" && "$alias_name" != None && "$alias_name" != riyadennis ]]; then
  warn "your Public ECR alias is '${alias_name}', but the manifests use ${REGISTRY}"
fi
