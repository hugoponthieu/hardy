# Public Endpoint for Hardy BPA

A proposal for how DTN peers reach the Hardy BPA. The local configuration is settled; the GKE configuration is a proposal, and the final choice is made with the SRE team.

## Summary

Each Hardy BPA instance has one public endpoint: a Kubernetes `LoadBalancer` Service, `hardy-bpa-tcpcl-public`, carrying TCPCLv4 on TCP 4556 on a fixed IP. Locally, MetalLB binds that IP inside the kind cluster. On GKE, we propose an external passthrough Network Load Balancer on a reserved regional static IP bound to the same Service. MetalLB is a local stand-in only and is never deployed to GKE. We need SRE decisions on the [questions below](#decisions-needed-from-sre).

## Why a fixed IP

Hardy dials a socket address and never resolves names. With no configured server name, it verifies the peer's certificate against the IP it dialed (`tcpclv4/src/connection/connect.rs`). The BPA's certificate therefore carries its public IP as an IP SAN, and that IP must be known before the certificate is issued and must not change while peers use it. DNS does not help, because peers dial the IP itself.

Each instance runs at most one replica with its own PostgreSQL database and S3 path, and instances share no state. Each instance therefore gets its own Service and its own IP, rather than one load balancer spreading traffic over several backends.

The load balancer passes TCP through untouched, because TCPCLv4 negotiates TLS inside the connection after the contact header ([RFC 9174 section 4.4](https://datatracker.ietf.org/doc/html/rfc9174#section-4.4)) and the BPA terminates TLS itself. Certificates and trust are covered in [Certificate Management and TLS for Hardy BPA](./tls_certificate_design.md).

## Shared configuration

The Hardy manifests in `kustomize/base/` are the same in every environment.

- **Public Service.** `hardy-bpa-tcpcl-public` is `type: LoadBalancer`, exposes only port 4556, and requests its IP in `spec.loadBalancerIP`. `externalTrafficPolicy: Local` keeps the peer's source address.
- **Certificate IP.** A kustomize `replacements` entry copies `spec.loadBalancerIP` into the Certificate's first IP address, so the IP is written once. The production overlay repeats the entry because its own patch changes the IP after the base replacement has run.
- **Internal Service.** gRPC on 50051 stays on the cluster-internal `hardy-bpa` Service and is never on a load balancer.

Only the IP value and the GKE-specific settings differ between the overlays.

## Local environment: MetalLB

kind has no cloud load balancer, so a `LoadBalancer` Service would stay `<pending>`. MetalLB fills that role locally, from `kustomize/platform/metallb/` and `kustomize/platform/metallb-pool.yaml`.

- **Pinned network.** The `kind` Docker network uses the subnet `172.18.0.0/16`, so addresses stay valid when the cluster is re-created.
- **Pool.** MetalLB's L2 pool covers `172.18.255.200-172.18.255.210`, at the top of the subnet, away from the container addresses Docker allocates from the bottom.
- **Binding.** The MetalLB controller assigns the requested `172.18.255.200` to the Service, and the speaker answers ARP for it with the kind node's address. kube-proxy on the node forwards the traffic to the BPA Pod; MetalLB itself carries no traffic.
- **Reachability.** The VM that runs kind routes to the `kind` network directly, so `bp ping` from the VM reaches the BPA as an external peer would and verifies the same IP SAN.

The local setup has limits. The address is reachable only from that VM. There is no cloud firewall in front of it. A ping from inside the cluster does not test the external path, because kube-proxy handles traffic to the load balancer IP inside the cluster.

```mermaid
flowchart LR
    subgraph Local["Local (kind)"]
        VM["VM: bp ping"] -->|"172.18.255.200:4556"| KP["kind node: MetalLB ARP + kube-proxy"] --> P1["BPA Pod"]
    end
    subgraph GKE["GKE (proposal)"]
        Peer["DTN peers"] -->|"static IP :4556"| NLB["External passthrough NLB"] --> P2["BPA Pod"]
    end
```

## GKE: proposal

We propose an external passthrough Network Load Balancer, created by GKE from the same `LoadBalancer` Service, on a reserved regional static external IP. GKE does not keep an address it allocated itself once the Service is deleted, so the address must be reserved as its own resource, in the cluster's region and the Service's network tier, one per BPA instance.

GKE offers two ways to bind the reserved address to the Service:

- **`spec.loadBalancerIP`** set to the reserved IPv4 address. It works on all supported GKE versions, for IPv4 only. The production overlay does this today, with the annotation `cloud.google.com/l4-rbs: "enabled"` for a backend-service-based load balancer and the IP left as `changeme`. It needs no change to the shared manifests.
- **The annotation `networking.gke.io/load-balancer-ip-addresses`**, set to the reserved address's resource name rather than the IP. It requires GKE 1.29 or later, supports IPv6 and dual-stack, and takes precedence over `spec.loadBalancerIP` when both are set. For an external Service it needs `spec.loadBalancerClass: networking.gke.io/l4-regional-external` when the Service is created. The certificate replacement would then need the IP from another field, since the annotation holds a name.

Our proposal is `spec.loadBalancerIP` with a reserved IPv4 address, because it keeps the local and GKE manifests identical and lets the certificate take the IP from the Service. The final mechanism is to be resolved with SRE.

Both the `l4-rbs` annotation and `loadBalancerClass` take effect only when the Service is created, so changing either later means deleting and re-creating the Service.

## Decisions needed from SRE

1. **Exposure mechanism.** Is an external passthrough Network Load Balancer from a `LoadBalancer` Service acceptable, or does the platform have a preferred L4 exposure? *Proposal: the passthrough NLB described above.*
2. **IP binding.** `spec.loadBalancerIP` or the `networking.gke.io/load-balancer-ip-addresses` annotation? *Proposal: `spec.loadBalancerIP`, unless the platform standardises on the annotation.*
3. **Address ownership.** Who reserves the static IPs, one per BPA instance, and where are they managed? *Proposal: SRE, in `infravend-terraform`, beside the other Hardy resources.*
4. **Firewall.** Which sources may reach TCP 4556? *Proposal: open at first, then restricted to partner ranges.* This is the same question as decision 5 in the [TLS design](./tls_certificate_design.md#decisions-needed-from-sre).
5. **IP family.** IPv4 only, or dual-stack? *Proposal: IPv4 only at first; dual-stack requires the annotation.*

## Known limits

- Changing an instance's IP reissues its certificate, and every peer must update the address it dials.
- Each instance costs one reserved static IP and one load balancer.
- MetalLB's behaviour locally does not reproduce GKE firewall rules, network tiers, or health checks.

## Sources

- [RFC 9174](https://datatracker.ietf.org/doc/html/rfc9174) section 4.4 (TLS negotiation after the contact header).
- GKE: [LoadBalancer Service parameters](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/service-load-balancer-parameters).
- [MetalLB concepts](https://metallb.io/concepts/).
- Hardy: [Certificate Management and TLS for Hardy BPA](./tls_certificate_design.md), [TCPCLv4 design](../../tcpclv4/docs/design.md), [local deployment README](../../kustomize/README.md).
