# Portable Secret Management for Kubernetes

This document evaluates established approaches for delivering JWKS material, PostgreSQL credentials, and S3 credentials to workloads that must run on any conformant Kubernetes distribution. The decision is to use External Secrets Operator with GCP Secret Manager, while retaining HCP Vault as the migration path if the requirements expand beyond static secrets or Kubernetes-platform portability.

## Decision

External Secrets Operator (ESO) will provide the Kubernetes integration layer, and GCP Secret Manager will be the initial system of record. ESO will synchronize externally managed values into native Kubernetes Secrets, which workloads can consume without depending on a particular Kubernetes distribution or cloud-specific cluster extension.

This choice deliberately separates two concerns. GCP Secret Manager stores, versions, audits, and controls access to secret values, while ESO translates those values into the Kubernetes-native interface expected by workloads. Changing the backend later requires identity and data migration, but it does not require every workload to adopt a new secret-consumption mechanism.

Native Kubernetes Secrets are acceptable in this threat model. That decision removes the main reason to prefer direct CSI mounts and permits one delivery model for file-mounted JWKS data and environment-based database and object-storage credentials. It also makes encryption at rest, strict RBAC, and control of namespace-level Pod creation mandatory rather than optional hardening.

## Requirements and assumptions

The solution must work on managed and self-hosted Kubernetes without relying on GKE-only APIs. It must have an established maintenance history, support central auditing and rotation, and avoid plaintext secret material in source control. The current credentials are static rather than dynamically leased, and using HCP Vault would be acceptable if Vault became the better functional fit.

The workload consumes two distinct forms of secret data. JWKS is a mounted file that can be re-read after the mounted content changes, whereas PostgreSQL and S3 credentials are supplied through environment variables. Kubernetes updates mounted Secret volumes with eventual consistency, but values injected into a process environment remain fixed for the life of the container. A database or S3 credential rotation therefore requires a controlled Pod replacement regardless of which controller updates the Kubernetes Secret.

Portability here means that the workloads and their secret-delivery contract can run on any Kubernetes distribution. It does not require the initial backend to be independent of every cloud provider. GCP Secret Manager can be reached from clusters outside GCP, although each environment still needs an appropriate workload-identity federation and network configuration.

## Separating the backend from delivery

A secret backend and a Kubernetes delivery mechanism solve different problems. Backends such as GCP Secret Manager and Vault own durable storage, versioning, authorization, audit records, and lifecycle operations. Delivery mechanisms such as ESO, the Secrets Store CSI Driver, and Vault Secrets Operator authenticate a workload or controller, retrieve selected values, and expose them in a form the application can consume.

This distinction prevents a misleading portability claim. ESO makes the Kubernetes resources and workload interface portable, but it cannot automatically move values, policies, audit history, or identities between GCP and Vault. Backend migration remains a deliberate operation. Consistent logical secret names and data keys can make that operation mechanical, but not automatic.

## Alternatives considered

| Approach | Maintenance evidence | Fit for static file and environment secrets | Principal trade-off | Outcome |
|---|---|---|---|---|
| External Secrets Operator | First commit recorded in 2018; CNCF Sandbox project; GCP and Vault providers classified stable | Produces ordinary Kubernetes Secrets for both consumption models | Secret values are replicated into etcd, and only the current ESO minor receives support | Selected delivery layer |
| GKE Secret Manager add-on and Secret Sync | Google-managed integration derived from the Kubernetes CSI project | Supports direct file mounts or native Secret synchronization | Tied to GKE versions and GKE-specific APIs | Rejected because cluster portability is required |
| Secrets Store CSI Driver | Kubernetes SIG project created in 2019 with active provider implementations | Strong for files; environment variables require optional Secret synchronization | Synchronization requires a mounted CSI volume, and automatic rotation remains documented as alpha | Rejected as the default because its complexity provides little benefit when native Secrets are allowed |
| Vault Secrets Operator | Vendor-supported Vault integration; repository created in 2022 | Produces native Secrets and can coordinate workload restarts | Couples delivery to Vault and is younger than the Vault server itself | Viable if Vault becomes the backend, but unnecessary initially |
| Vault Agent Injector | Established Vault sidecar integration maintained with Vault Kubernetes tooling | Strong templating and renewal for files | Adds a sidecar to every Pod and cannot change an existing process environment | Rejected for the current consumption model |
| SOPS or Sealed Secrets | SOPS dates from 2015 and Sealed Secrets from 2017; both remain active | Produces native Secrets from encrypted Git content | Provides encrypted configuration rather than a central runtime source with independent audit and rotation | Useful for offline bootstrap cases, not selected as the primary manager |
| Direct backend SDK access | Uses provider-supported client libraries | Can avoid Kubernetes Secrets entirely | Couples application code to backend authentication, APIs, retries, and rotation semantics | Rejected because applications do not need backend awareness |

### Why not a managed GKE integration

Google's managed add-on has low operational overhead and direct Secret Manager integration, but it moves portability into a later migration project. The CSI add-on also does not implement the open-source driver's native Secret-sync feature; Google supplies a separate GKE Secret Sync controller for that use case. These are good GKE choices, but the cluster-specific lifecycle and APIs conflict with the requirement to run the same workload model on other distributions.

### Why not CSI by default

Direct CSI mounting has an important security advantage: values can remain outside Kubernetes etcd and appear only in an ephemeral mounted volume. That advantage is decisive when policy forbids native Secrets. It is not decisive here because native Secrets are allowed and two credentials are consumed through environment variables. Supporting those variables would reintroduce synchronized Kubernetes Secrets while retaining CSI volumes, provider daemons, `SecretProviderClass` resources, and rotation constraints. One ESO reconciliation model is simpler and covers all three secret forms.

CSI remains the preferred reconsideration path if policy later prohibits secret persistence in etcd. Such a change should be accompanied by application support for file-based database and S3 credentials so that CSI does not need to mirror values back into native Secrets.

### Why not a Vault-specific delivery mechanism

Vault Agent and Vault Secrets Operator are credible solutions, but the current requirements do not need dynamic leases, per-Pod templating, PKI issuance, or Vault-specific renewal. Adopting either integration would couple the workload layer to a backend selected mainly for capabilities that are not currently used. ESO preserves the option to adopt Vault without making that commitment prematurely.

### Why ESO fits

ESO matches the accepted security model and the workload interface directly. Its GCP Secret Manager and Vault providers are both classified stable, and the same `ExternalSecret` API can target either through a provider-specific store. It runs as a controller rather than adding a sidecar to each workload or a provider daemon to each node.

The maturity evidence is strong but not absolute. ESO entered CNCF Sandbox in 2022 and traces its first commit to 2018, yet it has not reached CNCF Incubating or Graduated status. Its support policy covers only the current minor release, so routine upgrades and release-note review are part of operating it safely. These limitations are preferable to a cluster-specific integration because they are visible operational obligations rather than architectural lock-in.

## Backend choice

| Consideration | GCP Secret Manager | HCP Vault |
|---|---|---|
| Current static-secret requirement | Direct fit with versioning, IAM, audit logging, and managed availability | Fully capable, but most lease, dynamic-secret, PKI, and templating features would be unused |
| Kubernetes distribution portability | Reachable from any cluster with network access and federated identity | Reachable from any cluster with network access and configured Vault authentication |
| Operational responsibility | Fully managed service with a narrow secret-storage model | Managed control plane, but Vault policies, auth mounts, engines, leases, and namespaces still require Vault expertise |
| Backend portability | Retains a GCP service dependency | Better suited to a cloud-neutral security platform and non-Kubernetes consumers |
| Integration through ESO | Stable provider | Stable provider |

GCP Secret Manager is selected because the present requirement is Kubernetes-platform portability with a small set of static values. It supplies the required lifecycle and audit functions without introducing Vault's broader policy and secrets-engine model. Authentication must use workload identity federation rather than downloadable service-account keys, including when ESO runs outside GCP.

HCP Vault becomes the better choice if portability is redefined to include independence from GCP, or if the secret platform must serve substantial non-Kubernetes workloads. It also becomes preferable when dynamic PostgreSQL credentials, leased credentials, centralized PKI, or immediate revocation are required. ESO can remain the delivery layer during that transition unless a later policy forbids native Kubernetes Secrets.

## Security and operational consequences

Synchronizing a value creates another protected copy in Kubernetes. Kubernetes documents that Secrets are stored unencrypted in etcd by default, so each cluster must enable encryption at rest and limit Secret reads through RBAC. Permission to create Pods in a namespace is also sensitive because a newly created Pod can usually arrange to consume Secrets available in that namespace. Namespace-scoped stores and narrowly scoped controller identities reduce the effect of a controller or tenant compromise.

The external backend remains the source of truth; neither generated Secret YAML nor cloud credentials belong in Git. Controller authentication should use short-lived workload identity. Backend permissions should grant access only to the exact secret versions or names required by a namespace, and production and non-production identities should not share access policies.

Rotation must follow the application's consumption model. A JWKS update can flow from the backend to the Kubernetes Secret and then to the mounted file without replacing the Pod, provided the application continues watching the file. PostgreSQL and S3 updates require a rollout after synchronization because running processes cannot receive changed environment variables. Safe rotation should create an overlap in which old and new credentials both work, complete the rollout and health validation, and revoke the old credential only after all old Pods have terminated.

ESO and backend failures should be monitored independently. Existing synchronized Secrets allow running workloads, and normally replacement Pods, to continue using the last successfully synchronized value during a temporary backend outage. Alerts should cover failed `ExternalSecret` conditions, stale refresh timestamps, backend authorization failures, and rollout failures. Audit logs in both Kubernetes and the backend are required to distinguish reconciliation access from human access.

## Recommendation and reconsideration triggers

Use External Secrets Operator as the portable Kubernetes delivery layer and GCP Secret Manager as the initial backend. Accept the controlled etcd copy, protect it with encryption and least-privilege RBAC, use workload identity federation for controller authentication, and make Pod rollout part of PostgreSQL and S3 rotation. This is the smallest architecture that satisfies distribution portability, static-secret management, auditability, and established maintenance history.

Reconsider HCP Vault when cloud-provider independence, dynamic credentials, PKI, immediate lease revocation, or significant non-Kubernetes consumption becomes a requirement. Reconsider direct CSI mounts when security policy disallows values in etcd. Those are requirement changes rather than reasons to add complexity to the initial design.

## Sources

- [Kubernetes Secrets](https://kubernetes.io/docs/concepts/configuration/secret/) documents storage risks, mounted-volume updates, environment-variable consumption, RBAC implications, and external-store alternatives.
- [External Secrets Operator overview](https://external-secrets.io/latest/introduction/overview/) describes its synchronization model, while its [stability and support policy](https://external-secrets.io/main/introduction/stability-support/) records provider status and supported releases.
- The [CNCF External Secrets project page](https://www.cncf.io/projects/external-secrets/) records project maturity and history.
- [Google Secret Manager](https://cloud.google.com/secret-manager/docs/overview) documents the managed backend, and the [ESO GCP provider documentation](https://external-secrets.io/latest/provider/google-secrets-manager/) covers authentication and provider behavior.
- The [GKE Secret Manager add-on](https://docs.cloud.google.com/secret-manager/docs/secret-manager-managed-csi-component) and [GKE Secret Sync](https://docs.cloud.google.com/secret-manager/docs/sync-k8-secrets) document Google's cluster-specific integrations and their constraints.
- The [Secrets Store CSI Driver synchronization](https://secrets-store-csi-driver.sigs.k8s.io/topics/sync-as-kubernetes-secret) and [rotation](https://secrets-store-csi-driver.sigs.k8s.io/topics/secret-auto-rotation) documentation defines its lifecycle and feature status.
- HashiCorp's [Kubernetes integration comparison](https://developer.hashicorp.com/vault/docs/deploy/kubernetes/comparisons) and [Vault Secrets Operator documentation](https://developer.hashicorp.com/vault/docs/deploy/kubernetes/vso) describe the Vault-specific alternatives.
- The active [SOPS](https://github.com/getsops/sops) and [Sealed Secrets](https://github.com/bitnami/sealed-secrets) projects document the encrypted-Git alternatives.
