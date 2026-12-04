# Hardy BPA Kubernetes deployment

Everything needed to run the Hardy BPA on Kubernetes lives in this directory:

| Path | Contents |
|------|----------|
| `platform/external-secrets/` | External Secrets Operator: CRDs, controller, and validating webhook. Installed once per cluster, before everything else. |
| `platform/` | The other third-party services rendered from their Helm charts: Vault, PostgreSQL, RustFS. Local kind environment only. |
| `base/` | The `hardy-bpa` application, configured to work as-is against `platform/`. |
| `overlays/dev/` | The Hardy node from `base/` plus a `tools` Pod with the Hardy CLI tools. |
| `overlays/dev-fullstack/` | `overlays/dev` plus the `platform/` services, deployed together. |
| `overlays/production/` | The base with production image tag, storage endpoints, and Vault address patched in. Values marked `changeme` must be filled in. |
| `.secrets/` | Local, Git-ignored credentials: Vault init output, S3 and PostgreSQL credentials, JWKS. |

The `platform/` services disable TLS and use demo credentials; they are not suitable for production.

## Prerequisites

- `kind`, `kubectl`, `helm` (Kustomize invokes it to render the charts), and `jq`.

Run every command below from this directory.

## 0. Prepare the cluster and local secrets

Create a `kind` cluster; it provides the `standard` storage class used by the platform volumes:

```bash
kind create cluster --name hardy
kubectl get storageclass standard
```

Create the Git-ignored `.secrets/` directory with the credentials the setup steps load into Vault:

```bash
umask 077
mkdir -p .secrets
cat > .secrets/.env.s3.secret <<'SECRET'
S3_ACCESS_KEY=<rustfs access key>
S3_SECRET_KEY=<rustfs secret key>
SECRET
cat > .secrets/.env.postgres.secret <<'SECRET'
POSTGRES_USERNAME=<postgres username>
POSTGRES_PASSWORD=<postgres password>
SECRET
```

The S3 values must equal `secret.rustfs.accessKey`/`secretKey` in `platform/values/rustfs.yaml`, and the PostgreSQL values must equal `global.postgresql.auth.username`/`password` in `platform/values/postgres.yaml`.

Provide `.secrets/keys.jwks` with the BPSec keys referenced by `base/config.yaml` (kids `test-hmac` and `test-aes`). For local testing, the example key set works:

```bash
cp ../bpa-server/examples/keys.jwks .secrets/keys.jwks
```

## 1. Install External Secrets Operator

Install External Secrets Operator (its CRDs, controller, and validating webhook) before the stack. The webhook rejects every `SecretStore` and `ExternalSecret` until it is running, so wait for it to be available:

```bash
kubectl kustomize --enable-helm platform/external-secrets | kubectl apply --server-side -f -
kubectl wait --for=condition=Available deployment --all \
  --selector=app.kubernetes.io/instance=external-secrets --timeout=180s
```

This is needed once per cluster; re-run it only to upgrade the operator.

## 2. Deploy the stack

`kubectl apply -k` cannot render Helm charts, so build with `--enable-helm` and pipe the result. `overlays/dev-fullstack` deploys the platform services and the Hardy node together in one apply:

```bash
kubectl kustomize --enable-helm overlays/dev-fullstack | kubectl apply --server-side -f -
```

The `SecretStore` stays not ready and the Hardy Pod waits for its Secrets until Vault is configured in step 3; External Secrets Operator and the kubelet retry on their own, so nothing needs re-applying.

To inspect the rendered manifests instead, write them to a file:

```bash
kubectl kustomize --enable-helm overlays/dev-fullstack > rendered.yaml
```

## 3. Configure the services

`scripts/main.sh` performs the post-deploy configuration. It waits for each service on its own, so it can run right after step 2:

```bash
./scripts/main.sh setup
./scripts/main.sh check
```

Setup configures Vault, RustFS, and PostgreSQL in parallel, then waits for the Hardy BPA. Every step is skipped when already done, so `setup` can be re-run at any time, for example to unseal Vault after its Pod restarts. `check` runs every assertion and reports all failures at once. Append service names to act on some services only, for example `./scripts/main.sh check vault hardy`.

Each service lives in its own file under `scripts/services/`, with a `<service>_setup`, `<service>_check`, and `<service>_teardown` function:

| File | Setup | Teardown |
|------|-------|----------|
| `vault.sh` | Initializes Vault into `.secrets/.vault-init.json` and unseals it, stores `hardy/jwks`, `hardy/s3`, and `hardy/postgres` in a KV v2 engine at `secret/`, writes the `platform/vault-policy.hcl` policy, and creates the Kubernetes auth role External Secrets Operator logs in with. | Deletes Vault's volume and `.secrets/.vault-init.json`; Vault comes back uninitialized. |
| `rustfs.sh` | Creates the `hardy-bpa` bucket named in `base/config.yaml`. | Deletes the bucket and its bundles. |
| `postgres.sh` | Waits for PostgreSQL and checks the application credentials; the chart creates the user and database. | Drops the BPA tables, keeping the user and database. |
| `hardy.sh` | Scales the BPA up, waits for External Secrets Operator to sync its Secrets, and waits for the rollout. | Scales the BPA to zero so nothing writes during the other teardowns. |

The single Vault key share and disabled TLS are deliberate local-testing compromises. Secrets reach the Pods on stdin, never on a command line. External Secrets Operator authenticates as the `default/hardy-external-secrets` ServiceAccount (`base/service-account.yaml`) with short-lived tokens and may read only `secret/data/hardy/*`; it never receives the root token.

Check the BPA:

```bash
kubectl get pods
kubectl logs --follow deployment/hardy-bpa
```

## Configuration

The BPA configuration is `base/config.yaml`, mounted from a generated ConfigMap; editing it changes the ConfigMap name hash and rolls the Deployment. Overlays do not copy the file: they override individual keys through `HARDY_BPA_SERVER_*` environment variables, where `__` separates nesting levels and `_` maps to `-` within a key (for example `HARDY_BPA_SERVER_STORAGE__BUNDLE__ENDPOINT_URL` sets `storage.bundle.endpoint-url`). See `overlays/production/kustomization.yaml`.

PostgreSQL credentials reach the BPA as `PGUSER`/`PGPASSWORD` and S3 credentials as `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`, all from Secrets synced by External Secrets Operator.

## Local access

```bash
kubectl port-forward service/vault 8200:8200
```

Data survives Pod restarts through PVCs; deleting the `kind` cluster deletes it.

## Teardown

To reset the services to their freshly deployed state, keeping the stack, run `./scripts/main.sh teardown` followed by `./scripts/main.sh setup`.

Delete the stack:

```bash
kubectl kustomize --enable-helm overlays/dev-fullstack | kubectl delete --ignore-not-found -f -
kubectl kustomize --enable-helm platform/external-secrets | kubectl delete --ignore-not-found -f -
```

Deleting External Secrets Operator also deletes its CRDs, and with them every `SecretStore` and `ExternalSecret` in the cluster.

The Vault, PostgreSQL, and RustFS StatefulSets keep their PersistentVolumeClaims. To also wipe their data, delete the claims; kind's `standard` storage class then deletes the volumes:

```bash
kubectl get pvc
kubectl delete pvc --all
```

A wiped Vault comes back uninitialized: remove `.secrets/.vault-init.json` and start again from step 1, or from step 2 if External Secrets Operator is still installed. To remove everything at once, delete the cluster with `kind delete cluster --name hardy`.
