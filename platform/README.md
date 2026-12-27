# platform: web + identity-server + pbac on Kubernetes

Kustomize manifests and scripts for the whole system: the React site (`web`,
nginx), the auth service (`identity-server`, Postgres) and the policy service
(`pbac`, Postgres + OPA), all in namespace `riyadennis`, with images on Public
ECR. One base, two overlays: **minikube** (local) and **aws** (single-node k3s on
EC2 with ingress-nginx and cert-manager).

> The YAML files in the root of this repo (`identity.yaml`, `identity-gql.yaml`,
> `mysql.yaml`, `ingestion.yaml`, `deploy-minikube.sh`, `teardown-minikube.sh`)
> are **legacy** and not used by anything here. So is
> `ui-monorepo/deploy/k8s/` (superseded by this directory).

## Architecture

```
                       Internet / browser
                              │  https://<domain>   (minikube: http://platform.local)
                              ▼
               ┌──────────────────────────────┐
               │ ingress-nginx  (Ingress site) │  TLS: cert-manager, letsencrypt-prod
               │  rate limit on /api/identity/ │  (aws overlay only)
               │  login and /register          │
               └──────────────┬───────────────┘
 namespace riyadennis         │ :80
 ┌────────────────────────────┼──────────────────────────────────────────────┐
 │                            ▼                                              │
 │                ┌──────────────────────┐                                   │
 │                │ web (nginx)          │  static React build               │
 │                │  /api/identity/* ────┼──────────┐                        │
 │                │  /api/pbac/*     ────┼───┐      │                        │
 │                └──────────────────────┘   │      │                        │
 │                                           │      ▼                        │
 │                ┌──────────────────────┐   │  ┌──────────────────────┐     │
 │                │ pbac :8080           │◀──┘  │ identity-server :8090│     │
 │                │  REST + GraphQL      │      │  login, register,    │     │
 │                │  verifies JWT (pub)  │      │  user/me; signs JWT  │     │
 │                │  Rego meta-policy    │      │  (private key)       │     │
 │                └─────────┬────────────┘      └─────────┬────────────┘     │
 │       public.pem only    │   Secret jwt-keys   both keys│                  │
 │                          └──────────────┬───────────────┘                  │
 │                                         ▼                                   │
 │                       ┌───────────────────────────┐                        │
 │                       │ postgres :5432            │  dbs `pbac`+`identity`  │
 │                       │ StatefulSet + PVC         │  (one instance, 2 dbs)  │
 │                       └───────────────────────────┘                        │
 │                (components/in-cluster-db; or RDS, see "Switching to RDS")  │
 └───────────────────────────────────────────────────────────────────────────┘
 NetworkPolicy: default deny ingress; web ← ingress-nginx; identity-server, pbac ← web;
                postgres ← identity-server, pbac.
```

Only `web` is exposed. The browser talks to one origin, so production needs no
CORS. nginx strips the prefix: `/api/identity/login` → `identity-server:8090/login`,
`/api/pbac/policies` → `pbac:8080/policies`. The upstreams come from env
(`IDENTITY_UPSTREAM`, `PBAC_UPSTREAM`) as cluster FQDNs, because nginx's resolver
ignores search domains.

### Request and auth flow

1. **Login.** The UI sends `POST /api/identity/login` with HTTP Basic `email:password`.
   identity-server checks the password against Postgres and returns
   `{"access_token": "<jwt>", "token_type": "Bearer", ...}`.
2. **JWT (RS256).** The token is signed with `/var/keys/private.pem` (Secret
   `jwt-keys`). Claims: `iss=identity-server`, `aud=["pbac"]`, `sub=<user id>`,
   `email`, `role` (`admin` | `user`), `iat`, `exp` (`TOKEN_TTL`, 1h). The UI keeps it
   in `sessionStorage` and loads the profile from `GET /api/identity/user/me`.
3. **pbac verifies.** Every `/api/pbac/policies*` and `/api/pbac/graphql` call carries
   `Authorization: Bearer <jwt>`. pbac verifies the signature with
   `/var/keys/public.pem` (it has no private key), plus `iss` and `aud`.
   Missing/invalid → `401 {"error":"unauthorized"}`.
4. **Rego meta-policy.** pbac then asks its embedded `package pbac.authz` module
   (OPA) whether `{"subject":{id,email,role}, "action":"list|read|create|update|delete|evaluate", "resource":"policy"}`
   is allowed: `admin` may do everything, any signed-in user may list, read and
   evaluate. Denied → `403 {"error":"forbidden"}`.

### Components

| Component | Kind | Image | Port | Config | Secrets | Probes |
|---|---|---|---|---|---|---|
| `web` | Deployment + Service | `public.ecr.aws/riyadennis/ui-monorepo` | 80 | ConfigMap `web-config` | none | `/` |
| `identity-server` | Deployment + Service | `public.ecr.aws/riyadennis/identity-server` | 8090 | ConfigMap `identity-config` | `identity-db`, `identity-admin`, `jwt-keys` (both keys at `/var/keys/`) | startup+liveness `/liveness`, readiness `/readiness` |
| `pbac` | Deployment + Service | `public.ecr.aws/riyadennis/pbac` | 8080 | ConfigMap `pbac-config` | `pbac-db`, `jwt-keys` (`public.pem` only) | startup+liveness `/healthz`, readiness `/readyz` |
| `postgres` | StatefulSet + headless Service, 2Gi PVC | `postgres:16-alpine` | 5432 | dbs/users `pbac` and `identity` (the latter added by an init script) | `postgres-credentials` | `pg_isready` |
| `site` (+ `site-auth` on aws) | Ingress, class `nginx` | | | host `platform.local` / your domain | `site-tls` (cert-manager) | |
| `letsencrypt-prod` | ClusterIssuer (aws) | | | ACME email | | |

identity-server and pbac each have a `wait-for-postgres` initContainer
(`pg_isready`), so on a cold start they wait for Postgres instead of crash-looping.

Environment, as set by the manifests:

| Service | From ConfigMap | From Secret |
|---|---|---|
| identity-server | `REST_PORT=8090`, `ISSUER=identity-server`, `AUDIENCE=pbac`, `TOKEN_TTL=1h`, `KEY_PATH=/var/keys/`, `MIGRATION_PATH=/home/webuser/migrations` | `POSTGRES_HOST`, `POSTGRES_PORT`, `POSTGRES_DATABASE`, `POSTGRES_USERNAME`, `POSTGRES_PASSWORD`, `POSTGRES_SSLMODE` (`identity-db`); `ADMIN_EMAIL`, `ADMIN_PASSWORD` (`identity-admin`) |
| pbac | `PORT=8080`, `ENV=production`, `JWT_ISSUER=identity-server`, `JWT_AUDIENCE=pbac`, `JWT_PUBLIC_KEY_PATH=/var/keys/public.pem` | `DATABASE_URL` (`pbac-db`) |
| web | `IDENTITY_UPSTREAM=identity-server.riyadennis.svc.cluster.local:8090`, `PBAC_UPSTREAM=pbac.riyadennis.svc.cluster.local:8080`, `NGINX_ENTRYPOINT_LOCAL_RESOLVERS=1` | none |

### Secrets (never committed)

Created by `scripts/gen-secrets.sh`; templates in `secrets/*.example.yaml`.

| Secret | Keys | Notes |
|---|---|---|
| `jwt-keys` | `private.pem`, `public.pem` | RSA-2048, PKCS#1 private / PKIX public |
| `postgres-credentials` | `POSTGRES_PASSWORD` | in-cluster Postgres only; the shared password `pbac-db` and `identity-db` both reuse |
| `pbac-db` | `DATABASE_URL` | `postgres://pbac:<pw>@postgres:5432/pbac?sslmode=disable` |
| `identity-db` | `POSTGRES_HOST`, `POSTGRES_PORT`, `POSTGRES_DATABASE`, `POSTGRES_USERNAME`, `POSTGRES_PASSWORD`, `POSTGRES_SSLMODE` | in-cluster: host `postgres`, port 5432, db/user `identity`, sslmode `disable` |
| `identity-admin` | `ADMIN_EMAIL`, `ADMIN_PASSWORD` | bootstrap admin, created on identity startup if absent |

### Layout

```
platform/
├── namespace.yaml                 # namespace riyadennis (applied by the scripts)
├── base/                          # web, identity-server, pbac, ConfigMaps, NetworkPolicies
├── components/in-cluster-db/      # kustomize Component: one Postgres StatefulSet (pbac + identity dbs)
├── overlays/
│   ├── minikube/                  # base + DB + Ingress platform.local, imagePullPolicy Always
│   └── aws/                       # base + DB + TLS Ingress + rate limit + ACME solver policy
│       └── cluster-issuer/        # ClusterIssuer letsencrypt-prod (applied separately)
├── secrets/*.example.yaml         # templates only
└── scripts/
    ├── ecr-create-repos.sh        # Public ECR repos (once)
    ├── build-push.sh [TAG]        # buildx multi-arch build + push of all three images
    ├── gen-secrets.sh             # create the Secrets (idempotent)
    ├── deploy.sh <overlay> [TAG]  # context check, secrets, apply, wait, print URL
    ├── teardown.sh <overlay>      # remove workloads (--purge: data, secrets, namespace)
    └── smoke-test.sh <url>        # end-to-end check through the Ingress
```

---

## First-time runbook

### Prerequisites

`kubectl` (1.27+, for its built-in kustomize v5), `openssl`, `curl`; optional `jq`.
For building: `docker` with buildx, `git`, AWS CLI v2. For local: `minikube`.

### 1. Public ECR repositories (once)

```bash
./platform/scripts/ecr-create-repos.sh     # ui-monorepo, identity-server, pbac in us-east-1
```

### 2. GitHub OIDC role for CI (once)

The role `github-actions-ecr` must trust all three repos. The setup script lives
in ui-monorepo:

```bash
~/code/ui-monorepo/deploy/aws/setup-github-oidc.sh
```

It trusts `riyadennis/ui-monorepo`, `riyadennis/identity-server` and
`riyadennis/pbac` (on the `repository` claim) and grants ECR Public push.

### 3. Images

Either push to `main` in each repo (CI builds `linux/amd64,linux/arm64` and pushes
`latest`, `sha-<short>` and git tags), or build locally:

```bash
./platform/scripts/build-push.sh            # tags sha-<short> per repo + latest
./platform/scripts/build-push.sh v0.3.0     # tags v0.3.0 + latest on all three
```

Override source paths with `UI_MONOREPO_DIR`, `IDENTITY_SERVER_DIR`, `PBAC_DIR`.

### 4a. Local: minikube

```bash
minikube start --cpus 4 --memory 6g          # add --cni=calico to enforce NetworkPolicies
kubectl config use-context minikube
ADMIN_EMAIL=you@example.com ./platform/scripts/deploy.sh minikube
```

`deploy.sh` enables the ingress addon, creates the namespace, runs
`gen-secrets.sh` for any missing Secret (it prints the admin password once), applies
the overlay, waits for the rollouts and prints how to reach it:

```bash
# Docker driver on macOS (default on Apple silicon): tunnel + loopback
echo "127.0.0.1 platform.local" | sudo tee -a /etc/hosts
minikube tunnel                              # leave running

# Other drivers: point the name at the VM
echo "$(minikube ip) platform.local" | sudo tee -a /etc/hosts

./platform/scripts/smoke-test.sh http://platform.local
```

No Ingress needed for a quick look:
`kubectl -n riyadennis port-forward svc/web 8080:80`, then http://localhost:8080
(and `smoke-test.sh http://localhost:8080`).

### 4b. AWS: single-node k3s on EC2

Provision the box with the steps in
[`ui-monorepo/deploy/README.md`](https://github.com/riyadennis/ui-monorepo/blob/main/deploy/README.md)
(locally `~/code/ui-monorepo/deploy/README.md`)
(EC2 + Elastic IP, k3s with Traefik disabled, ingress-nginx, cert-manager;
RDS is optional, see below). Then, with your kubeconfig pointing at the k3s
cluster and an A record for your domain pointing at the Elastic IP:

```bash
kubectl config use-context <k3s-context>
DOMAIN=riyadennis.com ACME_EMAIL=you@example.com ADMIN_EMAIL=you@example.com \
  ./platform/scripts/deploy.sh aws           # asks to confirm the context; --yes to skip
kubectl -n riyadennis get certificate -w     # READY=True after the HTTP-01 challenge
./platform/scripts/smoke-test.sh https://riyadennis.com
```

`ACME_EMAIL` is only needed the first time (it creates the ClusterIssuer). Without
`DOMAIN` the placeholder host in `overlays/aws/ingress.yaml` is used; for a
permanent change edit that file instead.

If the legacy `ui-monorepo/deploy/k8s` manifests are already running there: this
overlay takes over the `site` Ingress, `web` and `pbac` (same names), but the old
pbac Deployment's selector (`app: pbac`) differs and Deployment selectors are
immutable, so delete the old ones first:
`kubectl -n riyadennis delete deployment web pbac` (and the old Secret `pbac-secrets`
when you no longer need it).

---

## Day 2

### Deploy a new version

```bash
./platform/scripts/deploy.sh aws                         # :latest, restarts to re-pull
./platform/scripts/deploy.sh aws sha-1a2b3c4             # one tag for all three images
WEB_TAG=sha-1a2b3c4 PBAC_TAG=v0.4.0 ./platform/scripts/deploy.sh aws   # per image
```

Tags are applied through a temporary kustomization that wraps the overlay, so
committed files never change. ConfigMaps are hash-suffixed: changing a value in
`base/kustomization.yaml` rolls the affected Deployment on the next deploy.

### Rotate the JWT keys

```bash
./platform/scripts/gen-secrets.sh --force --only jwt-keys
kubectl -n riyadennis rollout restart deployment/identity-server deployment/pbac
```

All existing tokens stop verifying; users sign in again. (The Secret volume
refreshes in running pods within about a minute anyway, but restart so neither
service keeps a cached key.)

### Admin user

`identity-admin` only bootstraps: on startup identity-server creates that user
with role `admin` if no user has the email. Changing the Secret later does not
change an existing user's password. To read the current values:

```bash
kubectl -n riyadennis get secret identity-admin -o jsonpath='{.data.ADMIN_EMAIL}' | base64 --decode; echo
kubectl -n riyadennis get secret identity-admin -o jsonpath='{.data.ADMIN_PASSWORD}' | base64 --decode; echo
```

### Database passwords

The Postgres image applies passwords only when its volume is first initialised,
so `gen-secrets.sh --force` refuses to regenerate `postgres-credentials` while the
PVC exists. Change the password inside the DB (`ALTER USER ...`), then update the
Secret by hand and restart the app.

### Teardown

```bash
./platform/scripts/teardown.sh minikube              # workloads only; keeps data, secrets, namespace
./platform/scripts/teardown.sh minikube --purge      # also PVCs, secrets and the namespace
```

The aws ClusterIssuer is left in place.

---

## Switching to RDS

The apps read all DB connection settings from Secrets, so moving to managed
databases changes only Secrets plus dropping the in-cluster component.

1. Create one **RDS for PostgreSQL 16** instance (both services share it), in the
   instance's VPC, not public, with a security group allowing 5432 from the EC2
   instance's security group. On it create two databases and two users:

   ```sql
   CREATE USER identity WITH PASSWORD '...';  CREATE DATABASE identity OWNER identity;
   CREATE USER pbac     WITH PASSWORD '...';  CREATE DATABASE pbac     OWNER pbac;
   ```

2. Replace the two app Secrets (read the passwords without echoing them). Both
   point at the same RDS endpoint but have **different shapes** — identity-server
   reads discrete `POSTGRES_*` vars, pbac reads a `DATABASE_URL`:

   ```bash
   read -rs IDENTITY_PW; read -rs PBAC_PW
   RDS_HOST=<rds-endpoint>.xxxx.eu-west-1.rds.amazonaws.com
   kubectl -n riyadennis create secret generic identity-db \
     --from-literal=POSTGRES_HOST="$RDS_HOST" --from-literal=POSTGRES_PORT=5432 \
     --from-literal=POSTGRES_DATABASE=identity --from-literal=POSTGRES_USERNAME=identity \
     --from-literal=POSTGRES_PASSWORD="$IDENTITY_PW" --from-literal=POSTGRES_SSLMODE=require \
     --dry-run=client -o yaml | kubectl apply -f -
   kubectl -n riyadennis create secret generic pbac-db \
     --from-literal=DATABASE_URL="postgres://pbac:${PBAC_PW}@${RDS_HOST}:5432/pbac?sslmode=require" \
     --dry-run=client -o yaml | kubectl apply -f -
   ```

   (identity-db needs no URL-encoding — the password is its own literal. For
   pbac-db, URL-encode the password if it has reserved characters.)
3. Remove the `components:` entry from `overlays/aws/kustomization.yaml` (or copy
   the overlay to `overlays/aws-rds/` without it) and deploy:
   `./platform/scripts/deploy.sh aws`.
4. `kubectl apply` doesn't prune, so remove the in-cluster DB once the data is
   moved (`pg_dump` through `kubectl exec`):

   ```bash
   kubectl -n riyadennis delete statefulset postgres
   kubectl -n riyadennis delete service postgres
   kubectl -n riyadennis delete networkpolicy postgres-allow-apps
   kubectl -n riyadennis delete configmap postgres-init-identity
   kubectl -n riyadennis delete pvc -l 'app.kubernetes.io/name=postgres'   # data!
   ```

Egress is unrestricted, so no NetworkPolicy change is needed. The
`wait-for-postgres` initContainers use the same Secrets, so they wait for RDS too.

---

## Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| Pod stuck in `Init:0/1` | DB not reachable. `kubectl -n riyadennis logs deploy/identity-server -c wait-for-postgres` (or `deploy/pbac -c wait-for-postgres`); check `kubectl get pods,pvc`. A PVC stuck `Pending` means no default StorageClass. |
| `CreateContainerConfigError` | A Secret or key is missing: `kubectl -n riyadennis describe pod ...`, then `./platform/scripts/gen-secrets.sh`. |
| `container has runAsNonRoot and image will run as root` | The Go image no longer has `USER webuser`; restore it in that repo's Dockerfile. |
| identity-server `CrashLoopBackOff` | `kubectl -n riyadennis logs deploy/identity-server --previous`. Migrations, Postgres auth (password Secret changed after the volume was created) or unreadable keys under `/var/keys/`. |
| 401 from pbac with a fresh token | `iss`/`aud` mismatch (`ISSUER`/`AUDIENCE` vs `JWT_ISSUER`/`JWT_AUDIENCE`) or keys rotated without restarting identity-server. Decode the token's payload to compare. |
| 403 from pbac | Signed in as a `user`; create/update/delete need `admin`. |
| 502/504 on `/api/...` | Backend not ready, or web can't resolve it: `kubectl -n riyadennis logs deploy/web`. The upstream env vars must be FQDNs. |
| Works via port-forward, not via Ingress | NetworkPolicy: the ingress controller pods must carry `app.kubernetes.io/name=ingress-nginx`. If your controller uses `hostNetwork`, allow the node CIDR in `web-allow-ingress-controller` instead. |
| Certificate stays `False` | DNS A record not at the Elastic IP yet, port 80 closed in the security group, or the ACME solver blocked (the aws overlay's `acme-http01-solver-allow-ingress-controller` policy handles that). `kubectl -n riyadennis describe challenge`. |
| Rate limit hits everyone at once | k3s ServiceLB hides the client IP. `kubectl -n ingress-nginx patch svc ingress-nginx-controller -p '{"spec":{"externalTrafficPolicy":"Local"}}'`. |
| `platform.local` doesn't resolve / hangs on macOS | Docker driver needs `minikube tunnel` running and `127.0.0.1 platform.local` in `/etc/hosts`. |
| Old image still running after a push | `deploy.sh` restarts Deployments only when deploying `latest`; for a fixed tag, push a new tag. Check `kubectl -n riyadennis get deploy -o wide`. |
| Pods `Pending` on a t3.small | Not enough memory for Postgres + ingress + cert-manager. Use t3.medium or move the DB to RDS. |
