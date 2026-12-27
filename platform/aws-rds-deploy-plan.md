# AWS deployment plan — existing k3s/EC2 + single RDS Postgres + Strikingly domain

A tailored runbook for deploying the `platform/` manifests to an existing
single-node k3s cluster on EC2, using **one managed RDS for PostgreSQL** instance
for both services and a domain **registered with Strikingly** for public TLS.

> This is the concrete path for one specific setup. The authoritative reference
> is [`platform/README.md`](README.md) — consult it for anything not covered here
> (full env/secret tables, auth flow, troubleshooting matrix).

## Assumptions (confirmed)

- **Cluster already provisioned**: single-node k3s on EC2 with `ingress-nginx`
  (IngressClass `nginx`) and `cert-manager` installed, and your local kubeconfig
  can reach it. If any are missing, `deploy.sh aws` stops with a clear error.
- **Databases: one RDS for PostgreSQL 16 instance**, hosting two databases —
  `identity` and `pbac` — with distinct users. No in-cluster databases, no MySQL.
- **identity-server has migrated MySQL → Postgres** and now reads discrete
  `POSTGRES_*` connection vars (`HOST`/`PORT`/`DATABASE`/`USERNAME`/`PASSWORD`/
  `SSLMODE`). pbac still takes a single `DATABASE_URL`.
- **Domain registered with Strikingly**, whose DNS Manager will hold the A record.

## Why these steps (the load-bearing facts)

- The apps read **all** DB connection details from Secrets, so DB changes are
  mostly Secret changes — but the migration also means the **identity-server
  manifest still references MySQL and must be updated** (Step 2), or it will look
  for `MYSQL_*` vars that no longer exist.
- `gen-secrets.sh` is **create-if-missing**; `deploy.sh` runs it for absent
  Secrets. Create the RDS Secrets **first** so the script won't fill them with
  in-cluster defaults.
- The `aws` overlay serves **one host** = whatever `DOMAIN=` you pass. Pick one
  name; its A record and `DOMAIN=` must match.
- cert-manager's Let's Encrypt **HTTP-01** challenge validates immediately on
  deploy, so the name must already resolve to the node (port 80 open) or issuance
  fails — and repeated failures hit LE rate limits.

---

## Step 1 — Create the RDS for PostgreSQL instance

One **RDS PostgreSQL 16** instance, **not publicly accessible**, in the EC2
instance's VPC, with a security group allowing **5432 from the EC2 instance's
security group**. On it, create two databases and two users:

| Database | User | Used by |
|---|---|---|
| `identity` | `identity` | identity-server |
| `pbac` | `pbac` | pbac |

```sql
CREATE USER identity WITH PASSWORD '...';
CREATE DATABASE identity OWNER identity;
CREATE USER pbac WITH PASSWORD '...';
CREATE DATABASE pbac OWNER pbac;
```

(Only 5432 is needed now — MySQL/3306 is gone.)

## Step 2 — Update the manifests for the migration + RDS (repo edits)

**2a. Drop the in-cluster DB component.** In
[`overlays/aws/kustomization.yaml`](overlays/aws/kustomization.yaml), remove the
`components:` entry that pulls in `../../components/in-cluster-db`.

**2b. Point identity-server at Postgres.** In
[`base/identity-server.yaml`](base/identity-server.yaml), make it mirror pbac:

- Replace the `wait-for-mysql` initContainer (`mysql:8.0`, `mysqladmin ping`) with
  a `wait-for-postgres` initContainer modelled on
  [`base/pbac.yaml`](base/pbac.yaml) — image `postgres:16-alpine`, command
  `until pg_isready -h "$POSTGRES_HOST" -p "$POSTGRES_PORT" -t 2 >/dev/null; do ... done`,
  with `POSTGRES_HOST` and `POSTGRES_PORT` from Secret `identity-db`.
- Replace the five `MYSQL_*` container env entries with the six discrete
  `POSTGRES_*` vars (`HOST`/`PORT`/`DATABASE`/`USERNAME`/`PASSWORD`/`SSLMODE`),
  each from Secret `identity-db`. Keep `ADMIN_EMAIL`/`ADMIN_PASSWORD` and the
  `KUBERNETES_*` fieldRef vars as they are.
- The header comment and the `enableServiceLinks` note still mention MySQL; update
  them for clarity (functionally harmless).

**2c. Fix the Secret list.** In
[`scripts/common.sh`](scripts/common.sh), change `PLATFORM_SECRETS` from
`mysql-credentials` to `identity-db` (and you can drop `postgres-credentials`,
which only served the in-cluster Postgres).

Then validate the render:

```bash
kubectl kustomize platform/overlays/aws    # no mysql/postgres StatefulSets; identity-server uses POSTGRES_* vars
```

> Scope note: the **minikube / in-cluster** path now runs identity on in-cluster
> Postgres too — the single `postgres` StatefulSet provisions an `identity`
> database/user alongside `pbac` (`components/in-cluster-db/postgres.yaml`), and
> `gen-secrets.sh` mints `identity-db` for it. MySQL is fully removed. This AWS
> runbook still creates `identity-db` by hand (Step 3) because RDS needs a
> distinct host/password and `sslmode=require`.

## Step 3 — Create the two DB Secrets by hand (before deploying)

Both Secrets point at the **same** RDS endpoint, differing only in user +
database. The two have **different shapes**, because the services read their
connection details differently:

- **`identity-db`** — six discrete `POSTGRES_*` keys (identity-server reads
  `POSTGRES_HOST`/`PORT`/`DATABASE`/`USERNAME`/`PASSWORD`/`SSLMODE` individually,
  see `business/store/connection.go`).
- **`pbac-db`** — a single `DATABASE_URL` (pbac still takes one connection string).

```bash
read -rs IDENTITY_PW; echo        # typed without echo
read -rs PBAC_PW;     echo

RDS_HOST=<rds-endpoint>.xxxx.<region>.rds.amazonaws.com

kubectl -n riyadennis create secret generic identity-db \
  --from-literal=POSTGRES_HOST="${RDS_HOST}" \
  --from-literal=POSTGRES_PORT="5432" \
  --from-literal=POSTGRES_DATABASE="identity" \
  --from-literal=POSTGRES_USERNAME="identity" \
  --from-literal=POSTGRES_PASSWORD="${IDENTITY_PW}" \
  --from-literal=POSTGRES_SSLMODE="require" \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl -n riyadennis create secret generic pbac-db \
  --from-literal=DATABASE_URL="postgres://pbac:${PBAC_PW}@${RDS_HOST}:5432/pbac?sslmode=require" \
  --dry-run=client -o yaml | kubectl apply -f -
```

- `identity-db` passes the password as its own literal, so it needs **no**
  URL-encoding. For `pbac-db`, still URL-encode a password containing reserved
  characters (`@ : / ? # [ ]`), since it's embedded in the `DATABASE_URL`.
- RDS uses `SSLMODE=require` / `sslmode=require` (the old in-cluster default was
  `disable`); `POSTGRES_SSLMODE` is the only `identity-db` key identity-server
  will default (`disable`) if omitted.
- `deploy.sh` will still auto-generate `jwt-keys` and `identity-admin`.

## Step 4 — Ensure images are on Public ECR

If CI hasn't already pushed them (push to `main` in each service repo builds
`latest` + `sha-<short>`), build locally:

```bash
./platform/scripts/ecr-create-repos.sh     # once: ui-monorepo, identity-server, pbac (us-east-1)
./platform/scripts/build-push.sh           # buildx multi-arch build + push of all three
```

Make sure the `identity-server` image you deploy is the **post-migration** build.

## Step 5 — Point the Strikingly domain at the EC2 Elastic IP

Decide the hostname first — it must equal `DOMAIN=` in Step 6:

- **Subdomain** (e.g. `app.yourdomain.com`) — recommended if a Strikingly site
  still lives on the apex; you only add a record, leaving that site untouched.
- **Apex** (`yourdomain.com`) — dedicates the whole domain here. ⚠️ Editing the
  apex A record away from Strikingly takes any Strikingly site on it offline.

In the Strikingly dashboard: **Domain** tab → select the domain → **Settings** →
**Open DNS Manager** → click the **lock** icon to unlock (pencil turns green) →
add/edit the record → **Add** to save:

| Host | Type | Value | TTL |
|---|---|---|---|
| `app` (subdomain) **or** `@` (apex) | `A` | *EC2 Elastic IP* | `300` while testing |

Then confirm resolution and that the security group allows **80 and 443** (80 is
required for the HTTP-01 challenge):

```bash
dig +short app.yourdomain.com     # must print the Elastic IP before deploying
```

If Strikingly's DNS editor is restricted on your plan, the fallback is to delegate
this name to Route 53 by setting `NS` records in Strikingly to a Route 53 hosted
zone, and manage the A record there.

## Step 6 — Deploy

```bash
kubectl config use-context <k3s-context>
DOMAIN=app.yourdomain.com ACME_EMAIL=you@example.com ADMIN_EMAIL=you@example.com \
  ./platform/scripts/deploy.sh aws
```

`deploy.sh` confirms the context, creates the namespace + missing Secrets
(**prints the admin password once — save it**), applies the ClusterIssuer with
`ACME_EMAIL`, patches `DOMAIN` into the Ingress via a temp kustomization (committed
files unchanged), applies, and waits for the rollouts.

## Step 7 — Verify

```bash
kubectl -n riyadennis get certificate -w          # READY=True once HTTP-01 passes
./platform/scripts/smoke-test.sh https://app.yourdomain.com
```

Read back the bootstrap admin credentials if needed:

```bash
kubectl -n riyadennis get secret identity-admin -o jsonpath='{.data.ADMIN_EMAIL}'    | base64 --decode; echo
kubectl -n riyadennis get secret identity-admin -o jsonpath='{.data.ADMIN_PASSWORD}' | base64 --decode; echo
```

---

## If something sticks

| Symptom | Likely cause |
|---|---|
| Pod in `Init:0/1` | `wait-for-postgres` can't reach RDS — security-group rule (5432), endpoint, or `POSTGRES_HOST`/`POSTGRES_PORT` wrong. `kubectl -n riyadennis logs deploy/identity-server -c wait-for-postgres`. |
| identity-server `CrashLoopBackOff` | Migrations or bad `POSTGRES_*` connection values/credentials, or the deployed image predates the Postgres migration. `kubectl -n riyadennis logs deploy/identity-server --previous`. |
| Certificate stays `False` | DNS not resolving to the EIP yet, port 80 closed, or the ACME solver blocked. `kubectl -n riyadennis describe challenge`. Burning LE quota? Switch the ClusterIssuer to the staging server first (see `clusterissuer.yaml`). |
| `CreateContainerConfigError` | A Secret/key is missing — re-check Step 3 (`identity-db`, `pbac-db`). |
| 401 from pbac with a fresh token | `iss`/`aud` mismatch between `identity-config` and `pbac-config`, or keys rotated without restarting identity-server. |

Full matrix: [`platform/README.md`](README.md#troubleshooting).

## Rolling back / later changes

- **Teardown workloads** (RDS is external, untouched): `./platform/scripts/teardown.sh aws`.
  `--purge` also removes Secrets and the namespace.
- **New version**: `./platform/scripts/deploy.sh aws sha-<short>` (one tag for all
  three) or per-image `WEB_TAG=... PBAC_TAG=... ./platform/scripts/deploy.sh aws`.
- **Rotate JWT keys**: `./platform/scripts/gen-secrets.sh --force --only jwt-keys`
  then `kubectl -n riyadennis rollout restart deployment/identity-server deployment/pbac`.
