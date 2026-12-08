# k8s-engine

Kubernetes manifests for riyadennis's services.

## Current: `platform/`

**[`platform/`](platform/README.md)** deploys the whole system: the React site
(`web`), `identity-server` (JWT auth, MySQL) and `pbac` (Rego policies, Postgres),
with kustomize overlays for **minikube** and **single-node k3s on EC2**, plus
scripts to build and push images, generate secrets, deploy, tear down and smoke
test.

```bash
ADMIN_EMAIL=you@example.com ./platform/scripts/deploy.sh minikube
./platform/scripts/smoke-test.sh http://platform.local
```

See [platform/README.md](platform/README.md) for the architecture and runbooks.

## Legacy (unused, kept for reference)

These root files predate `platform/` and are not used by it:

| File | What it was |
|---|---|
| `identity.yaml`, `identity-gql.yaml` | bare Pods for identity-server (REST / GraphQL), Docker Hub images |
| `mysql.yaml` | MySQL Deployment with a hard-coded password Secret and a hostPath PV |
| `ingestion.yaml` | ingestion-rest-service + MinIO |
| `deploy-minikube.sh`, `teardown-minikube.sh`, `.env.example` | apply/delete the files above on minikube |

They deploy into the `default` namespace and don't conflict with `platform/`
(namespace `riyadennis`), but don't mix them with the new setup.
