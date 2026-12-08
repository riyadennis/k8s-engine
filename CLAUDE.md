# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

Kubernetes deployment manifests (kustomize) plus bash scripts for riyadennis's
platform: a React site (`web`, nginx), `identity-server` (JWT auth, MySQL) and
`pbac` (Rego/OPA policies, Postgres). **There is no application source here** —
the services are built in separate repos (`ui-monorepo`, `identity-server`,
`pbac`) and their images live on Public ECR (`public.ecr.aws/riyadennis/*`).
Despite the `.../go/src/...` path, this repo is YAML + bash only.

`platform/README.md` is the authoritative, detailed reference (architecture,
auth flow, env/secret tables, runbooks, troubleshooting). Read it before any
non-trivial change. This file only captures the things most likely to bite.

## Commands

All scripts live in `platform/scripts/`, source `common.sh`, and work from any cwd.

```bash
# Render / "lint" an overlay (the primary way to validate a manifest change)
kubectl kustomize platform/overlays/minikube        # or: kustomize build <dir>
kubectl kustomize platform/overlays/aws

# Deploy to the CURRENT kubectl context (checks context, creates secrets, waits)
ADMIN_EMAIL=you@example.com ./platform/scripts/deploy.sh minikube
DOMAIN=example.com ACME_EMAIL=you@example.com ./platform/scripts/deploy.sh aws
./platform/scripts/deploy.sh aws sha-1a2b3c4        # one image tag for all three
WEB_TAG=sha-1a2b3c4 PBAC_TAG=v0.4.0 ./platform/scripts/deploy.sh aws  # per-image

# End-to-end check through the Ingress (the closest thing to a test suite)
./platform/scripts/smoke-test.sh http://platform.local

# Other lifecycle scripts
./platform/scripts/gen-secrets.sh                   # create missing Secrets (idempotent)
./platform/scripts/build-push.sh [TAG]              # buildx multi-arch build+push of all 3 images
./platform/scripts/teardown.sh minikube [--purge]   # --purge also drops PVCs/secrets/namespace
```

## Architecture essentials

- **One base, overlays add the rest.** `base/` holds only the three app workloads,
  their Services, ConfigMaps and NetworkPolicies — **no databases, no Ingress**.
  Overlays (`overlays/minikube`, `overlays/aws`) pull in `base`, the
  `components/in-cluster-db` component (MySQL + Postgres StatefulSets), and their
  own Ingress. To use RDS instead, drop the `components:` entry — only Secrets
  change (see README "Switching to RDS").
- **Only `web` is exposed.** nginx reverse-proxies `/api/identity/*` →
  `identity-server:8090` and `/api/pbac/*` → `pbac:8080`, stripping the prefix.
  So there's one origin and no CORS in prod.
- **Auth:** identity-server signs RS256 JWTs with the private key; pbac verifies
  with the public key only, then runs an embedded Rego meta-policy
  (`package pbac.authz`) for RBAC. `jwt-keys` Secret carries both keys.

## Conventions & gotchas when editing

- **Validate every manifest edit by rendering the overlay** (`kubectl kustomize`),
  not just by eyeballing YAML — kustomize merges/patches make the effective output
  non-obvious.
- **Namespace `riyadennis` is hard-coded**, including inside the `web` upstream
  FQDNs (`identity-server.riyadennis.svc.cluster.local:8090`). It's also pinned in
  `common.sh`. Don't rename it casually.
- **nginx upstreams must be fully-qualified** (`...svc.cluster.local`): nginx's
  resolver ignores search domains.
- **`ISSUER`/`AUDIENCE` (identity-config) must match `JWT_ISSUER`/`JWT_AUDIENCE`
  (pbac-config)** in `base/kustomization.yaml`, or pbac 401s every token.
- **ConfigMaps are hash-suffixed** (`configMapGenerator`): changing a literal rolls
  the affected Deployment automatically on next deploy — intended, not a bug.
- **Never hardcode image tags or the domain into committed files for a deploy.**
  `deploy.sh` applies tag/`DOMAIN` overrides through a temporary kustomization that
  wraps the overlay; the placeholder host `riyadennis.com` in
  `overlays/aws/ingress.yaml` is replaced by `DOMAIN` at deploy time.
- **Secrets are never committed.** Only `secrets/*.example.yaml` templates exist;
  real Secrets come from `gen-secrets.sh`. DB-password Secrets can't be regenerated
  while their PVCs exist (the DB images only apply the password on first init).
- **NetworkPolicies default-deny ingress** and are tiered (ingress-nginx→web→apps→DBs).
  Any new pod-to-pod path needs a matching policy or traffic silently fails.
