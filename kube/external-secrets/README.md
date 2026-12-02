# External Secrets Operator quick configuration

This installs External Secrets Operator and its CRDs and configures Kubernetes authentication to the local Vault server. Application-specific `ExternalSecret` resources remain part of the global application manifests.

## Prerequisites

Vault must be initialized and unsealed, with the KV v2 engine enabled at `secret/` as described in [`../vault/README.md`](../vault/README.md). Helm 3.6 or later and `jq` are also required.

## Install

Run these commands from this directory:

```bash
helm repo add external-secrets https://charts.external-secrets.io
helm repo update
helm upgrade --install external-secrets external-secrets/external-secrets \
  --version 2.15.0 \
  --values values.yaml \
  --wait
```

Confirm that the controller and required CRDs are available:

```bash
kubectl get deployments
kubectl wait \
  --for=condition=Established \
  crd/externalsecrets.external-secrets.io \
  crd/secretstores.external-secrets.io \
  --timeout=120s
```

## Configure Vault authentication

Create the dedicated Kubernetes identity used by External Secrets Operator:

```bash
kubectl apply -f service-account.yaml
```

Load the local Vault bootstrap token:

```bash
VAULT_TOKEN="$(jq --raw-output '.root_token' ../vault/.vault-init.json)"
```

Enable the Kubernetes authentication method once:

```bash
kubectl exec vault-0 -- \
  env VAULT_TOKEN="${VAULT_TOKEN}" \
  vault auth enable kubernetes
```

Configure Vault to validate short-lived Kubernetes ServiceAccount tokens through the in-cluster API:

```bash
kubectl exec vault-0 -- \
  env VAULT_TOKEN="${VAULT_TOKEN}" \
  sh -c 'vault write auth/kubernetes/config \
    kubernetes_host="https://${KUBERNETES_SERVICE_HOST}:${KUBERNETES_SERVICE_PORT}"'
```

Install the read-only policy:

```bash
kubectl exec --stdin vault-0 -- \
  env VAULT_TOKEN="${VAULT_TOKEN}" \
  vault policy write hardy-external-secrets - \
  < vault-policy.hcl
```

Bind the `default/hardy-external-secrets` ServiceAccount to that policy. The audience must match the audience requested by `secret-store.yaml`:

```bash
kubectl exec vault-0 -- \
  env VAULT_TOKEN="${VAULT_TOKEN}" \
  vault write auth/kubernetes/role/hardy-external-secrets \
    bound_service_account_names=hardy-external-secrets \
    bound_service_account_namespaces=default \
    audience=vault \
    policies=hardy-external-secrets \
    ttl=1h
```

```bash
unset VAULT_TOKEN
```


## Connect External Secrets Operator to Vault

Create the namespaced store:

```bash
kubectl apply -f secret-store.yaml
kubectl wait \
  --for=condition=Ready \
  secretstore/vault \
  --timeout=120s
```

The store authenticates with a short-lived token for `default/hardy-external-secrets` and can read only `secret/data/hardy/*`. It never receives the Vault bootstrap token.

The global deployment can now create the application-specific `ExternalSecret` resources for JWKS, S3, and PostgreSQL.
