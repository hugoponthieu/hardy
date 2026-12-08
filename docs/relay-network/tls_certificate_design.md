# Certificate Management and TLS for Hardy BPA

A proposal to the SRE team for integrating Hardy's certificates and TLS with the infravend platform.

## Summary

Hardy is a DTN relay node with one public port, TCPCLv4 on 4556, whose TLS Hardy must terminate itself with a certificate both sides use to authenticate each other. Everything else reuses the platform as is: cert-manager, external-dns, Istio ambient, and, only if ever needed, the Gateways with `letsencrypt-prod`. What is new is a private DTN CA, an L4 passthrough load balancer, and a dedicated trust bundle. We need SRE decisions on the [questions below](#decisions-needed-from-sre).

## Hardy and its connections

Hardy runs as a single replica. Peers are other DTN nodes, some ours and some run by partner organisations. TCPCLv4 starts with a plaintext header and switches to TLS in the same connection, then both sides verify each other's certificate. A Gateway can neither route it (there is no TLS ClientHello at the start) nor terminate it (authentication must reach Hardy), so it needs an L4 passthrough load balancer.

| Connection | TLS terminated by | Certificate |
| --- | --- | --- |
| DTN peers ↔ Hardy, TCPCLv4 :4556, public | Hardy, behind an L4 `LoadBalancer` | Private Hardy DTN CA |
| In-cluster gRPC clients → Hardy :50051 | Ambient ztunnel | Mesh identity |
| Remote gRPC clients, only if ever needed | Per-app Gateway (`GRPCRoute`, Terminate) | `letsencrypt-prod` |
| Hardy → PostgreSQL (`a5a-pg-cluster`) | Ambient today; PostgreSQL TLS later | CNPG CA |
| Hardy → object storage (GCS) | Provider | Public CA, plus NGFW CA if egress is inspected |
| Hardy → `a5a-alloy` (OTLP) | None (Alloy is not ambient) | — |

## Reused unchanged

- `a5a-cert-manager`, and `letsencrypt-prod` with the Gateway shim and `edge-tls` policy for any future edge hostname.
- `a5a-external-dns` for the relay's DNS name.
- `a5a-istio` ambient mTLS for in-cluster hops.
- The trust-manager `Bundle` pattern from `cluster-trust-bundle`.

## New, and why

- **A private DTN CA.** Hardy presents one certificate as both server and client. Let's Encrypt no longer issues client-auth certificates, cannot issue the DTN node ID field (RFC 9174 NODE-ID), and trusting public roots would let anyone pass mutual TLS. The platform has no private-CA issuer today.
- **An L4 `LoadBalancer` on TCP 4556** with a reserved static IP, which also goes in the certificate.
- **A dedicated trust bundle**, `hardy-dtn-trust`: the Hardy root plus reviewed partner roots, no public roots, kept separate from the NGFW `ca-bundle`.

```mermaid
flowchart LR
    Peer["DTN peers"] <-->|"TCPCLv4 + TLS"| LB["L4 LoadBalancer :4556"] <--> BPA["Hardy BPA"]
    CM["cert-manager"] -->|"CSR"| CA["DTN CA backend"]
    CM -->|"Secret, directory mount"| BPA
    TM["trust-manager"] -->|"ConfigMap, directory mount"| BPA
    BPA -->|"ambient mTLS"| PG["PostgreSQL"]
```

## Asks and ownership

| Item | Where | Owner |
| --- | --- | --- |
| CA backend: CA pool, root CA, issuance policy | `infravend-terraform`, `hardy-cloud-resources` stack | SRE |
| Workload Identity binding for the issuer | `infravend-terraform` | SRE |
| Private-CA issuer controller (e.g. `google-cas-issuer`) | `infravend-helm` | SRE |
| trust-manager, if not already installed | `infravend-helm` | SRE |
| Static IP and firewall rule for TCP 4556 | `infravend-terraform` | SRE |
| Ambient enrollment, `PERMISSIVE` on 4556 | Tenant values | SRE |
| Alert routing for certificate alerts | `a5a-grafana` / alerting | SRE |
| `Issuer`, `Certificate`, `Bundle`, `LoadBalancer` Service, mounts | `a5a-hardy` chart | Hardy team |
| Partner root CAs and partner agreements | `a5a-hardy` chart values | Hardy team |
| TLS reload, metrics, PostgreSQL TLS in Hardy | Hardy repo ([reload plan](../../tcpclv4/docs/tls_reload_plan.md)) | Hardy team |

## Certificate lifecycle

- **Profile:** ECDSA P-256, server and client EKUs, the relay's DNS name and static IP. The certificate lasts 7 days and is renewed 2 days before expiry.
- **Renewal:** cert-manager renews it with a new key, and Hardy reloads the mounted files without a restart. Until that Hardy change ships, certificates last 90 days and take effect on restart.
- **Partners:** added or removed as a reviewed Git change to the bundle. Partners receive our root once and pin it, so a root change is a coordinated rollover.
- **Compromise:** delete the Secret to re-issue. Hardy does not check revocation, so the 7-day lifetime caps exposure.
- **Monitoring:** cert-manager expiry and readiness metrics through `a5a-alloy`, plus Hardy's loaded-certificate expiry metric.

## Decisions needed from SRE

1. **Environment.** Shared Spacetime cluster or a new env? *Proposal: decide alongside the wider Hardy onboarding.*
2. **CA backend and root ownership.** *Proposal: Google CAS, DevOps tier, one pool per environment class, root owned by SRE. Vault PKI if Vault becomes a production service.*
3. **Issuer delivery.** A new wrapper chart, or an option in `a5a-cert-manager`? *Proposal: an option in `a5a-cert-manager`, so other products can reuse it.*
4. **trust-manager.** Is it available on infravend clusters? We only found it in the `iac` `cluster-trust-bundle` module. *Proposal: add it to the `infravend-helm` catalog.*
5. **Public L4 exposure.** Is a public `LoadBalancer` on TCP 4556 with a static IP allowed, with firewall rules for partner ranges, and with ambient left `PERMISSIVE` on that port? *Proposal: yes, open to all at first, then restricted to partner ranges.*
6. **NGFW.** Is outbound traffic inspected? *Proposal: exempt outbound TCPCLv4, since inspection breaks in-band mutual TLS.*

## Known limits

- No revocation checking in Hardy; short lifetimes and removing a CA from the bundle are the only controls.
- Node IDs are not yet bound to certificates, so a trusted peer can claim any node ID.
- OTLP to `a5a-alloy` is plaintext inside the cluster.
- gRPC has no native TLS and relies on ambient.

## Sources

- Platform: [`a5a-cert-manager`](https://gitlab.com/aalyria/iac/infravend-helm/-/tree/main/charts/a5a-cert-manager), [per-app Gateway convention](https://gitlab.com/aalyria/iac/infravend-helm/-/blob/main/docs/per-app-gateway-ingress.md), [`a5a-istio`](https://gitlab.com/aalyria/iac/infravend-helm/-/blob/main/charts/a5a-istio/README.md), [`cluster-trust-bundle`](https://gitlab.com/aalyria/iac/iac/-/tree/main/modules/cluster-trust-bundle).
- [RFC 9174](https://datatracker.ietf.org/doc/html/rfc9174) Section 4 (contact header, TLS, certificate profile).
- [cert-manager](https://cert-manager.io/docs/), [trust-manager](https://cert-manager.io/docs/trust/trust-manager/), [google-cas-issuer](https://github.com/jetstack/google-cas-issuer), [Google CAS](https://cloud.google.com/certificate-authority-service/docs).
- Hardy: [TCPCLv4 design](../../tcpclv4/docs/design.md), [TLS reload plan](../../tcpclv4/docs/tls_reload_plan.md), [Portable Secret Management](./secret_management.md), [Public Endpoint for Hardy BPA](./bpa_endpoint_design.md).
