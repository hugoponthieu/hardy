# Vault quick configuration

This deploys one persistent Vault server for local integration testing. It uses the official HashiCorp chart in standalone mode, disables TLS, and does not install the Agent Injector or CSI provider because External Secrets Operator is the intended delivery layer.

The configuration is not suitable for production.

## Prerequisites

The `kind` cluster must provide the `standard` storage class used by the other local services:

```bash
kubectl get storageclass standard
```

Helm 3.6 or later and `jq` are also required.

## Install

Run these commands from this directory:

```bash
helm repo add hashicorp https://helm.releases.hashicorp.com
helm repo update
helm upgrade --install vault hashicorp/vault \
  --version 0.35.0 \
  --values values.yaml
```

Do not add `--wait`: Vault remains unready until it has been initialized and unsealed. Wait for the container to be running instead:

```bash
kubectl wait \
  --for=jsonpath='{.status.phase}'=Running \
  pod/vault-0 \
  --timeout=120s
```

## Initialize and unseal

Initialize Vault once. The generated file contains the unseal key and initial root token, is ignored by Git, and must remain private:

```bash
umask 077
kubectl exec vault-0 -- \
  vault operator init \
    -key-shares=1 \
    -key-threshold=1 \
    -format=json \
  > .vault-init.json
```

Unseal Vault after initialization and after each Pod restart:

```bash
kubectl exec vault-0 -- \
  vault operator unseal \
  "$(jq --raw-output '.unseal_keys_b64[0]' .vault-init.json)"

kubectl exec vault-0 -- vault status
```

The single key share and disabled TLS are deliberate local-testing compromises.

## Bootstrap the KV engine and values

Enable a version 2 KV engine using the initial root token:

```bash
VAULT_TOKEN="$(jq --raw-output '.root_token' .vault-init.json)"
kubectl exec vault-0 -- \
  env VAULT_TOKEN="${VAULT_TOKEN}" \
  vault secrets enable -path=secret kv-v2
```

Load the default local credentials from files in this directory. These files are ignored by Git and must remain private:

```bash
. ./.env.s3.secret
. ./.env.pg.secret
```

Store one KV v2 secret per generated Kubernetes Secret, reading the JWKS directly from its file:

```bash
kubectl exec --stdin vault-0 -- \
  env VAULT_TOKEN="${VAULT_TOKEN}" \
  vault kv put -mount=secret hardy/jwks value=- \
  < ./keys.jwks

kubectl exec vault-0 -- \
  env VAULT_TOKEN="${VAULT_TOKEN}" \
  vault kv put -mount=secret hardy/s3 \
    accessKey="${S3_ACCESS_KEY}" \
    secretKey="${S3_SECRET_KEY}"

kubectl exec vault-0 -- \
  env VAULT_TOKEN="${VAULT_TOKEN}" \
  vault kv put -mount=secret hardy/postgres \
    username="${POSTGRES_USERNAME}" \
    password="${POSTGRES_PASSWORD}"

unset VAULT_TOKEN S3_ACCESS_KEY S3_SECRET_KEY POSTGRES_USERNAME POSTGRES_PASSWORD
```

The JWKS value is stored under the neutral Vault property `value`; the global `ExternalSecret` maps it to the required Kubernetes Secret key `keys.jwks`.

Vault is reachable from other Pods in the same namespace at `http://vault:8200`. Configure External Secrets Operator with Vault Kubernetes authentication and a narrowly scoped policy rather than storing the initial root token in Kubernetes.

## Local access

Forward the service when the Vault CLI or UI must be accessed from the host:

```bash
kubectl port-forward service/vault 8200:8200
```

Data survives Pod restarts through the PVC, but deleting the `kind` cluster deletes the local Vault data. Helm does not initialize, unseal, configure authentication, or operate Vault automatically.
