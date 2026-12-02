# Managed Observability for Hardy BPA

This document defines a portable Kubernetes architecture for collecting Hardy BPA logs now and adding metrics and traces later. The design minimizes self-operated infrastructure while preserving a choice between Grafana Cloud and Google Cloud Observability.

## Decision

Hardy will write newline-delimited structured JSON logs to stderr. Kubernetes will persist that stream in Container Runtime Interface (CRI) log files, and an OpenTelemetry Collector Contrib DaemonSet will tail those files. Each Collector will enrich, filter, batch, and export Hardy telemetry directly to the selected managed backend.

This is a pull-based design for the local log-collection step: the Collector tails files rather than receiving logs over OTLP from Hardy. The Collector then pushes batches to the remote backend. Native OTLP log export from Hardy will be disabled to prevent duplicate records.

The Collector DaemonSet is the only self-operated observability component. There is no initial Collector gateway and no self-hosted Grafana, Loki, Mimir, Tempo, Prometheus, or message queue. A gateway can be introduced later if distributed tail sampling, network boundaries, or measured scale requires it.

Grafana Cloud and Google Cloud Observability remain supported backend profiles rather than an architectural decision. The collection pipeline is common; only the final exporter, authentication, queries, dashboards, retention, and billing differ.

## Requirements and assumptions

The design must work on conformant Kubernetes distributions without GKE-only APIs, preserve structured log fields, keep backend credentials out of Hardy, and recover collection after Hardy or Collector Pod restarts. Collection is limited to Hardy BPA containers rather than every workload in the namespace or cluster.

Logs are operational telemetry, not an audit ledger. Occasional duplicates are acceptable, and records can be lost after node failure, log rotation, queue exhaustion, or a prolonged backend outage. A requirement for provable retention would need a transactional audit path rather than a larger telemetry stack.

Interactive deployments must retain readable console logs. Hardy will therefore support explicit `pretty` and `json` console formats. Kubernetes deployments select `json`; local interactive deployments may select `pretty`.

## Architecture

```mermaid
flowchart LR
    subgraph Node["Each Kubernetes node"]
        BPA["Hardy BPA Pod"]
        CRI["CRI log files"]
        Agent["OpenTelemetry Collector<br/>DaemonSet Pod"]
        State["Persistent offsets<br/>and export queue"]

        BPA -->|"JSON stderr"| CRI
        CRI -->|"filelog receiver"| Agent
        Agent <--> State
        BPA -.->|"OTLP metrics and traces later"| Agent
    end

    Agent -->|"OTLP over TLS"| Backend["Grafana Cloud or<br/>Google Cloud Observability"]
```

Kubernetes already captures container stdout and stderr, writes CRI-formatted files, and rotates them. No logging sidecar is added to the Hardy Pod. The Collector runs as a DaemonSet because each node's CRI files are local to that node.

The Collector mounts the Kubernetes Pod log directory read-only and a dedicated state directory read-write. Its `filelog` receiver selects Hardy BPA container logs and parses exactly one JSON event per line. Kubernetes metadata processors add cluster, node, namespace, workload, Pod, container, and instance identity before export.

The Collector pipeline applies, in order, memory limiting, metadata enrichment, filtering and redaction, batching, and a queued exporter. It excludes its own logs and all non-Hardy containers. The OTLP receiver required by later phases is exposed through an internal Kubernetes Service and is not reachable outside the cluster.

## Log data model

A log record must preserve its timestamp, severity, tracing target, message, and structured event attributes. Trace and span identifiers are retained when the event occurs within an active span. New Hardy instrumentation should record searchable values as structured fields rather than embedding them only in message text.

Only bounded resource attributes such as service, environment, severity, namespace, and component should become indexed labels. Bundle IDs, EIDs, peer identifiers, error text, and other high-cardinality values remain structured metadata. Keys, tokens, payload contents, credentials, and raw cryptographic material must never enter logs.

Multiline messages are encoded within one JSON object rather than emitted as multiple physical lines. This keeps CRI framing and file offsets unambiguous and avoids multiline reconstruction in the Collector.

## Restart recovery and delivery semantics

The Collector uses the `file_storage` extension on a dedicated per-node host path for receiver offsets and its export queue. This state survives a Collector Pod replacement on the same node. The queue is deliberately modest: it protects restarts and short interruptions but is not sized for a one-hour or 24-hour backend outage.

| Failure | Expected behavior |
| --- | --- |
| Hardy process or Pod restart | The Collector continues reading the CRI file until Kubernetes rotates it. |
| Collector Pod restart on the same node | Persistent offsets allow the new Collector to resume; records near the checkpoint can be duplicated. |
| Short backend interruption | The queued exporter retries with backoff. |
| Queue exhaustion or unread file rotation | Records can be lost. |
| Node and local disk loss | Unexported records and Collector state are lost. |
| Lost export acknowledgement | Retried records can be duplicated. |

Collector health is not proof of end-to-end delivery. Operations must monitor receiver refusal counts, queue occupancy and capacity, permanent exporter failures, dropped records, state-volume usage, and backend ingestion errors. A periodic synthetic record or backend query should verify the complete path.

## Backend separation

The common Collector configuration owns receivers, processors, resource attributes, filtering, batching, persistent state, and health telemetry. A small backend-specific overlay owns only the exporter and its authentication.

| Backend profile | Export path | Authentication |
| --- | --- | --- |
| Grafana Cloud | OTLP endpoint feeding managed Loki, Mimir, and Tempo | Scoped write-only token delivered to Collector Pods as a Kubernetes Secret |
| Google Cloud Observability | Google Telemetry API feeding Cloud Logging, Cloud Monitoring, and Cloud Trace | `googleclientauth` with Workload Identity Federation or another Application Default Credentials source |

Backend neutrality ends at the export contract. Log queries, dashboards, alert definitions, retention controls, ingestion exclusions, quotas, and costs remain backend-specific. Downloadable GCP service-account keys and Grafana credentials embedded in images or configuration files are not acceptable.

Managed OpenTelemetry for GKE is a valid replacement for the DaemonSet when GKE becomes a committed platform and managed operation is more important than Kubernetes portability. Grafana Alloy is a valid Collector distribution when Grafana-specific support becomes more important than distribution neutrality.

## Signal rollout

### Phase 1: logs

Hardy emits JSON to stderr. Its OTLP logs, metrics, and traces exporters are disabled. The Collector tails only Hardy logs and exports them through the chosen backend profile. Initial operations establish retention, ingestion limits, useful queries, and alerts for startup failure, forwarding failure, storage pressure, and Collector export failure.

### Phase 2: metrics

Hardy's existing BPA, TCPCLv4, routing, and storage metrics are enabled over OTLP to the internal Collector Service. The same Collector tier exports them to the managed backend. Dashboards and alerts should use the existing bounded labels before new instruments are added; bundle IDs and EIDs must never become metric labels.

### Phase 3: traces

Hardy is built with its optional instrumentation and trace export is enabled. Initial sampling is parent-based head sampling because independent node agents cannot reliably tail-sample a distributed trace whose spans reach different Collectors. A central gateway becomes justified if distributed tail sampling is required. Blanket unsampled tracing is unsuitable for a busy BPA.

## Required Hardy changes

The existing `hardy_otel::init()` constructs log, metric, and trace providers together and always installs a human-readable formatting layer. The selected deployment therefore requires a clean separation of concerns:

- Console formatting must support explicit `pretty` and newline-delimited `json` modes.
- Log, metric, and trace providers must be independently enabled or disabled using standard OpenTelemetry signal controls.
- The console subscriber must continue working when every OTLP provider is disabled.
- Provider guards must own and shut down only the providers that were enabled.

Phase 1 selects JSON console output and disables every OTLP provider. Phase 2 enables only metrics. Phase 3 additionally enables traces. OTLP logs remain disabled for this architecture to avoid duplicating file-collected events.

## Security and operational consequences

The Collector DaemonSet is a security boundary because it can read node-level container logs and holds backend write credentials. Its service account, host mounts, network policy, and backend permissions must be narrowly scoped. The Pod log mount is read-only; only the dedicated Collector state directory is writable.

Filtering collection to Hardy reduces accidental disclosure and ingestion cost but does not replace safe source instrumentation. Redaction in the Collector is a second boundary. Access to log bodies and trace attributes should be narrower than access to aggregate dashboards, and retention must follow the classification of EIDs, peer addresses, and bundle metadata.

Each node exports directly to the backend, so credentials are present in every Collector Pod. This is accepted to avoid a central gateway. GCP deployments use workload identity; Grafana credentials use the existing secret-management path and are rotated without changing Hardy.

## Alternatives considered

| Approach | Principal trade-off | Outcome |
| --- | --- | --- |
| Hardy pushes OTLP logs directly | Fewer file-collection concerns, but application buffers can be lost on crash and backend delivery is coupled to Hardy | Rejected for logs |
| Central Collector Deployment only | Cannot tail CRI files on every node without another agent tier | Rejected |
| DaemonSet plus gateway | Centralizes credentials and enables distributed tail sampling, but doubles Collector infrastructure | Deferred until required |
| Logging sidecar per Hardy Pod | Avoids node-level collection but adds a container and queue to every Pod | Rejected |
| Cluster-wide log collection | Reuses one agent for every workload but broadens RBAC, cost, and data exposure | Rejected; Hardy only |
| Self-hosted Grafana LGTM stack | Full control but requires operating several storage and query services | Rejected in favor of managed storage |

## Reconsideration triggers

Add a gateway when distributed tail sampling, centralized network egress, credential isolation, tenant routing, or measured Collector scale requires it. Increase persistent buffering only after measured log volume and an explicit outage recovery objective justify the node storage and replay load. Replace operational logging with a transactional audit path if records require provable, non-duplicated retention. Select Managed OpenTelemetry for GKE when GKE portability is no longer required.

## Sources

- [Hardy OpenTelemetry design](../otel/docs/design.md) and [`hardy_otel::init()`](../otel/src/lib.rs) describe the current three-signal OTLP integration and exporter lifecycle.
- [Kubernetes logging architecture](https://kubernetes.io/docs/concepts/cluster-administration/logging/) documents CRI log capture, rotation, node agents, sidecars, and direct application push.
- [OpenTelemetry Collector components for Kubernetes](https://opentelemetry.io/docs/platforms/kubernetes/collector/components/) documents the `filelog` receiver and its preferred DaemonSet deployment.
- [OpenTelemetry Collector agent deployment](https://opentelemetry.io/docs/collector/deployment/agent/) documents the node-local agent pattern.
- [OpenTelemetry Collector resiliency](https://opentelemetry.io/docs/collector/resiliency/) documents queues, retries, persistent `file_storage`, and remaining loss modes.
- [Grafana Cloud OTLP ingestion](https://grafana.com/docs/grafana-cloud/send-data/otlp/send-data-otlp/) documents its Collector-based production architecture and three-signal endpoint.
- [Google Cloud OTLP support](https://cloud.google.com/stackdriver/docs/otlp/overview) documents Telemetry API ingestion into Cloud Logging, Cloud Monitoring, and Cloud Trace.
- [Managed OpenTelemetry for GKE](https://cloud.google.com/kubernetes-engine/docs/concepts/managed-otel-gke) documents Google's managed in-cluster OTLP endpoint and its platform trade-off.
