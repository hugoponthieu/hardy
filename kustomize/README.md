# Hardy BPA Kubernetes deployment

Everything needed to run the Hardy BPA on Kubernetes lives in this directory:

| Path | Contents |
|------|----------|
| `platform/external-secrets/` | External Secrets Operator: CRDs, controller, and validating webhook. Installed once per cluster, before the stack. |
| `platform/cert-manager/` | cert-manager: CRDs, controller, and validating webhook. Installed once per cluster, after External Secrets Operator. |
| `platform/trust-manager/` | trust-manager: CRDs, controller, and validating webhook. Installed once per cluster, after cert-manager. |
| `platform/metallb/` | MetalLB in L2 mode, the local stand-in for the GKE load balancer: it gives `type: LoadBalancer` Services an IP from the pool in `platform/metallb-pool.yaml`. Installed once per cluster, before the stack. Local kind environment only. |
| `platform/` | The other third-party services rendered from their Helm charts: Vault, PostgreSQL, RustFS. Local kind environment only. |
| `platform/observability/` | The telemetry pipeline from `docs/observability_design.md` with a local backend: an OpenTelemetry Collector DaemonSet exporting to single-instance Mimir, Loki, and Tempo, and Grafana over all three. Included by `platform/`. |
| `base/` | The `hardy-bpa` application, configured to work as-is against `platform/`. |
| `overlays/dev/` | The Hardy node from `base/` plus a `tools` Pod with the Hardy CLI tools. |
| `overlays/dev-fullstack/` | `overlays/dev` plus the `platform/` services, deployed together. |
| `overlays/production/` | The base with production image tag, storage endpoints, and Vault address patched in. Values marked `changeme` must be filled in. |
| `.secrets/` | Local, Git-ignored credentials: Vault init output, S3 and PostgreSQL credentials, JWKS. |

The `platform/` services disable TLS and use demo credentials; they are not suitable for production.

## Prerequisites

- `kind`, `kubectl`, `helm` (Kustomize invokes it to render the charts), `jq`, and `openssl`.

Run every command below from this directory.

## 0. Prepare the cluster and local secrets

Create the `kind` Docker network with a fixed subnet, unless it already exists, then the `kind` cluster, which joins it. The MetalLB pool, `172.18.255.200-172.18.255.210`, lies inside this subnet, and the BPA's load balancer IP, `172.18.255.200`, is reachable from this machine only. The cluster provides the `standard` storage class used by the platform volumes:

```bash
docker network inspect kind --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}' ||
  docker network create --subnet 172.18.0.0/16 kind
kind create cluster --name hardy
kubectl get storageclass standard
```

The first command prints the subnets of an existing `kind` network, which `kind delete cluster` leaves in place. If none of them is `172.18.0.0/16`, the BPA's Service never gets its IP: delete the cluster and the network with `kind delete cluster --name hardy` and `docker network rm kind`, then run the block again.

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

## 1. Install the operators

Install External Secrets Operator, cert-manager, trust-manager, and MetalLB before the stack; each webhook rejects its objects until it is running. The script installs them in parallel and waits for each to be available, except trust-manager, which waits for cert-manager because its chart holds a cert-manager `Certificate` for its webhook. Each line of output is labelled with its install job:

```bash
./scripts/main.sh operators
```

This is needed once per cluster; re-run it only to upgrade an operator. The operator list is `OPERATORS` in `scripts/commands/dev.sh`.

## 2. Deploy the stack

`kubectl apply -k` cannot render Helm charts, so build with `--enable-helm` and pipe the result. `overlays/dev-fullstack` deploys the platform services and the Hardy node together in one apply:

```bash
kubectl kustomize --enable-helm overlays/dev-fullstack | kubectl apply --server-side -f -
```

The `SecretStore` and the `Issuer` stay not ready, and the Hardy Pod waits for its Secrets, certificate, and trust bundle, until Vault is configured in step 3; the operators and the kubelet retry on their own, so nothing needs re-applying.

A stack deployed before the public load balancer Service was added needs `kubectl delete service hardy-bpa` once, because its cluster IP is no longer fixed and the field is immutable. Apply again, then run `./scripts/main.sh restart` so the BPA loads the certificate reissued for the load balancer IP.

A stack deployed before TLS was added needs `kubectl delete pod tools` once, because it gains a volume and Pod volumes are immutable. Then apply again.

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

Then ping the BPA's echo service from this machine, through its load balancer IP, as an external peer would; `bp` verifies the BPA certificate against the Vault root CA:

```bash
mkdir -p hardy-trust
./scripts/main.sh ca > hardy-trust/hardy-root.crt
cargo build --release -p hardy-tools
../target/release/bp ping --tls-ca hardy-trust ipn:1.7 172.18.255.200:4556
```

Replies mean the whole path works: MetalLB, the Service, TLS with the Vault-issued certificate, and the BPA. If the ping fails, see [Reaching the BPA from this machine](#reaching-the-bpa-from-this-machine).

Setup configures Vault, RustFS, and PostgreSQL and waits for the observability stack, all in parallel, then waits for the Hardy BPA. Every step is skipped when already done, so `setup` can be re-run at any time, for example to unseal Vault after its Pod restarts. `check` runs every assertion and reports all failures at once. Append service names to act on some services only, for example `./scripts/main.sh check vault hardy`.

Each service lives in its own file under `scripts/services/`, with a `<service>_setup`, `<service>_check`, and `<service>_teardown` function:

| File | Setup | Teardown |
|------|-------|----------|
| `vault.sh`, `vault_pki.sh` | Initializes Vault into `.secrets/.vault-init.json` and unseals it, stores `hardy/jwks`, `hardy/s3`, and `hardy/postgres` in a KV v2 engine at `secret/`, writes the `platform/vault-policy.hcl` policy, and creates the Kubernetes auth role External Secrets Operator logs in with. Creates the PKI: a root CA at `pki/`, an intermediate CA at `pki_int/`, the `hardy-dtn` role that limits what cert-manager may issue, the `platform/vault-pki-policy.hcl` policy, and the Kubernetes auth role cert-manager logs in with. | Deletes Vault's volume, `.secrets/.vault-init.json`, and the `hardy-bpa-tls` Secret signed by the deleted root; Vault comes back uninitialized. |
| `rustfs.sh` | Creates the `hardy-bpa` bucket named in `base/config.yaml`. | Deletes the bucket and its bundles. |
| `postgres.sh` | Waits for PostgreSQL and checks the application credentials; the chart creates the user and database. | Drops the BPA tables, keeping the user and database. |
| `mimir.sh`, `loki.sh`, `tempo.sh` | Wait for the backend; they need no configuration. `check` also looks for Hardy's metrics in Mimir and its logs in Loki. | Deletes the backend's volume and with it every stored metric, log line, or trace. |
| `grafana.sh` | Waits for Grafana; its datasources and dashboards are provisioned by the chart. `check` asks Grafana to test each datasource and confirms the dashboards are loaded. | Nothing: Grafana keeps no state. |
| `otel_collector.sh` | Waits for the Collector DaemonSet. | Nothing. |
| `hardy.sh` | Scales the BPA up, waits for External Secrets Operator to sync its Secrets, for cert-manager to issue its certificate, and for trust-manager to publish `hardy-dtn-trust`, rolls the BPA onto a newly issued certificate, then waits for the rollout. | Scales the BPA to zero so nothing writes during the other teardowns. |

The single Vault key share and disabled TLS are deliberate local-testing compromises. Secrets reach the Pods on stdin, never on a command line. External Secrets Operator authenticates as the `default/hardy-external-secrets` ServiceAccount (`base/service-account.yaml`) with short-lived tokens and may read only `secret/data/hardy/*`; it never receives the root token. cert-manager authenticates as the `default/hardy-cert-manager` ServiceAccount the same way and may only call `pki_int/sign/hardy-dtn`.

Check the BPA:

```bash
kubectl get pods
kubectl logs --follow deployment/hardy-bpa
```

The Hardy telemetry checks pass once the BPA has run for a minute, its metric export interval.

## Common commands

`scripts/main.sh` also wraps the commands used day to day, defined in `scripts/commands/dev.sh`; `./scripts/main.sh help` lists them all:

| Command | Does |
|---------|------|
| `operators [delete]` | Installs External Secrets Operator, cert-manager, trust-manager, and MetalLB in parallel, trust-manager after cert-manager, waiting for each (step 1). With `delete`, removes them in reverse order, with their CRDs. |
| `deploy`, `render [file]`, `delete` | Render `overlays/dev-fullstack` with `--enable-helm` and apply it, write it to a file, or delete it. Set `OVERLAY` to use another overlay. |
| `status` | Lists the Pods, Services, SecretStores, and ExternalSecrets. |
| `logs [args...]`, `restart` | Follows the BPA logs, or restarts the BPA and waits for the rollout. |
| `shell`, `bp [args...]` | Opens a shell in the `tools` Pod, or runs the `bp` CLI there. |
| `ping [args...]` | Looks up the load balancer IP and `tcpcl` port of the `hardy-bpa-tcpcl-public` Service and runs `bp ping` over TLS from the `tools` Pod against the BPA's built-in echo service, `ipn:1.7`, verifying the BPA certificate against `hardy-dtn-trust`. From a Pod, kube-proxy delivers load balancer traffic on the node, so this checks the certificate and port for the public IP, not reachability from outside; the `bp ping` in "Reaching the BPA from this machine" checks that. Extra arguments go to `bp ping` and replace the default `-c 5`. |
| `ca` | Prints the Vault root CA certificate and its SHA-256 fingerprint. |
| `grafana`, `vault` | Port-forward Grafana to <http://localhost:3000> or Vault to <http://localhost:8200>. |

```bash
./scripts/main.sh ping                    # 5 pings
./scripts/main.sh ping -c 20 -i 200ms -s 4096
```

## Observability

The BPA sends its logs, metrics, and traces over OTLP to the `otel-collector` Service, which reaches the Collector Pod on the same node. The Collector also tails the logs of the other Pods in the namespace, collects Kubernetes Events and Pod resource metrics, and exports everything to Mimir, Loki, and Tempo. Retention is 7 days on 2 GiB volumes.

Open Grafana at <http://localhost:3000>; anonymous access is Admin, with no login:

```bash
kubectl port-forward service/grafana 3000:80
```

Three dashboards are provisioned in the **Hardy** folder, linked to each other from their top bar:

| Dashboard | Shows |
|-----------|-------|
| Hardy BPA · Metrics | Throughput, drops by reason, bundles by state, storage, TCPCLv4 sessions and transfers, routing, Pod CPU, memory, and network, and the Collector's own delivery and queues. |
| Hardy BPA · Logs | Log volume by level, errors and warnings, the full stream with level and text filters, Kubernetes Events, and the other services' logs. |
| Hardy BPA · Traces | Span rate, errors, and latency percentiles from Tempo's span metrics, the service map, span flow through the Collector, and trace search. Empty until the BPA runs the `instrument` build. |

The dashboards live in `platform/observability/dashboards/` and reach Grafana through the chart (`dashboardsConfigMaps` in `values/grafana.yaml`). They are read-only in the UI: to change one, edit it in Grafana, export it with **Share > Export > Save to file**, replace the JSON file, and re-apply; Grafana picks up the new version within a minute.

Queries to start from in Explore:

| Datasource | Query | Shows |
|------------|-------|-------|
| Loki | `{service_name="hardy-bpa-server"}` | BPA logs; the `trace_id` field links to Tempo. |
| Loki | `{k8s_namespace_name="default", service_name!="hardy-bpa-server"}` | Logs of the other Pods in the namespace. |
| Mimir | `{job="hardy-bpa-server"}` | Every BPA metric, such as the `bpa_bundle_*` counters. |
| Mimir | `{__name__=~"k8s_pod_memory.*", k8s_pod_name=~"hardy-bpa-.*"}` | BPA Pod memory from the kubelet. |
| Tempo | Search by service `hardy-bpa-server` | Spans, which the default image does not create; they come with the `instrument` build. |

Logs travel over OTLP rather than through the Collector's file tailing because the current image prints plain text, not JSON; the Collector therefore excludes the BPA's log files. The exporters live in `platform/observability/values/otel-collector-local.yaml`, so a managed backend replaces that file only.

## Configuration

The BPA configuration is `base/config.yaml`, mounted from a generated ConfigMap; editing it changes the ConfigMap name hash and rolls the Deployment. Overlays do not copy the file: they override individual keys through `HARDY_BPA_SERVER_*` environment variables, where `__` separates nesting levels and `_` maps to `-` within a key (for example `HARDY_BPA_SERVER_STORAGE__BUNDLE__ENDPOINT_URL` sets `storage.bundle.endpoint-url`). See `overlays/production/kustomization.yaml`.

PostgreSQL credentials reach the BPA as `PGUSER`/`PGPASSWORD` and S3 credentials as `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`, all from Secrets synced by External Secrets Operator.

## TLS

The BPA's TCPCLv4 listener refuses plaintext. It presents a certificate from a private PKI in Vault, and verifies the certificate of any dialer that presents one; dialers without a certificate, such as `bp ping`, are accepted.

| Object | Role |
|--------|------|
| Vault `pki/` | Root CA, `Hardy Dev Root CA`, 10 years. Signs only the intermediate. |
| Vault `pki_int/` | Intermediate CA, `Hardy Dev Intermediate CA`, 5 years. Its `hardy-dtn` role is the issuance policy: names, ECDSA P-256 keys, server and client usages, 90 days at most. |
| `Issuer` `vault-pki` | cert-manager's access to `pki_int/sign/hardy-dtn`. |
| `Certificate` `hardy-bpa` | The BPA identity: the `hardy-bpa` Service names and the load balancer IP of the `hardy-bpa-tcpcl-public` Service, `172.18.255.200`, copied from the Service by `base/kustomization.yaml`. cert-manager writes it with a new key to the `hardy-bpa-tls` Secret: `tls.crt` holds the leaf and the intermediate, `tls.key` the key, `ca.crt` the root. |
| `Bundle` `hardy-dtn-trust` | trust-manager copies the root into the `hardy-dtn-trust` ConfigMap, mounted as the BPA's `ca-certs` and in the `tools` Pod. |

The BPA does not reload renewed certificates yet, so the certificate lasts 90 days, is renewed 30 days before expiry, and the renewal takes effect on `./scripts/main.sh restart`.

The `hardy-dtn-trust` bundle lists the roots the BPA trusts; it is not what peers receive. A peer outside the cluster receives the root CA only, and confirms its fingerprint over a second, authenticated channel before trusting it:

```bash
./scripts/main.sh ca > hardy-root.crt
```

Inspect the issued certificate:

```bash
kubectl get secret hardy-bpa-tls --output=jsonpath='{.data.tls\.crt}' | base64 --decode |
  openssl x509 -noout -subject -issuer -dates -ext subjectAltName,extendedKeyUsage
```

## Reaching the BPA from this machine

The `hardy-bpa-tcpcl-public` Service is a `type: LoadBalancer` Service, as on GKE. MetalLB gives it `172.18.255.200` and answers ARP for it on the `kind` Docker network, and kube-proxy on the node forwards TCP port 4556 to the BPA, which terminates TLS. The address is reachable from this machine and its containers only. The production overlay keeps the same Service and sets a reserved GKE static IP instead.

The `bp ping` in step 3 takes the path an external peer takes. It needs only the Vault root CA, to verify the BPA certificate, whose IP SAN is `172.18.255.200`; the BPA accepts dialers without a client certificate (`client-auth: optional`). `--tls-ca` takes a directory of CA certificates, and `main.sh ca` writes the root to stdout and its SHA-256 fingerprint to stderr. `ipn:1.7` is the BPA's built-in echo service. Extra `bp ping` options, such as `-c 20 -i 200ms -s 4096`, go before the EID.

If the ping times out, `kubectl get service hardy-bpa-tcpcl-public` must show `EXTERNAL-IP` `172.18.255.200`, and `ip neigh show 172.18.255.200` must list the kind node's MAC address; otherwise the MetalLB speaker is not announcing the IP, and `kubectl logs daemonset/metallb-speaker` says why. If TLS fails, the certificate must name `172.18.255.200`: inspect it with the `openssl` command in the TLS section; a certificate issued before the load balancer Service existed names the old cluster IP until it is reissued and the BPA restarts.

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
kubectl kustomize --enable-helm platform/metallb | kubectl delete --ignore-not-found -f -
kubectl kustomize --enable-helm platform/trust-manager | kubectl delete --ignore-not-found -f -
kubectl kustomize --enable-helm platform/cert-manager | kubectl delete --ignore-not-found -f -
kubectl kustomize --enable-helm platform/external-secrets | kubectl delete --ignore-not-found -f -
```

`./scripts/main.sh delete` followed by `./scripts/main.sh operators delete` runs the same commands.

Deleting an operator also deletes its CRDs, and with them every object of those kinds in the cluster: `SecretStore` and `ExternalSecret`, `Issuer` and `Certificate`, `Bundle`, or `IPAddressPool` and `L2Advertisement`.

The Vault, PostgreSQL, RustFS, Mimir, Loki, and Tempo StatefulSets keep their PersistentVolumeClaims. To also wipe their data, delete the claims; kind's `standard` storage class then deletes the volumes:

```bash
kubectl get pvc
kubectl delete pvc --all
```

A wiped Vault comes back uninitialized: remove `.secrets/.vault-init.json` and start again from step 1, or from step 2 if External Secrets Operator is still installed. To remove everything at once, delete the cluster with `kind delete cluster --name hardy`.
