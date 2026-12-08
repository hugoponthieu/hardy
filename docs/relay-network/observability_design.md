# Managed Observability for Hardy BPA

This document defines a portable Kubernetes architecture for collecting Hardy BPA logs, metrics, and traces and delivering them to a managed backend. It starts from the questions operators and developers need to answer, maps each question to a signal, and then describes how the signals are collected with minimal self-operated infrastructure. Grafana Cloud and Google Cloud Observability remain interchangeable backend profiles.

## Decision

Hardy will write newline-delimited structured JSON logs to stderr and export metrics and traces over OTLP to a node-local OpenTelemetry Collector Contrib DaemonSet. The Collector tails Hardy's Container Runtime Interface (CRI) log files, receives Hardy's OTLP metrics and traces, adds Kubernetes infrastructure telemetry for the Hardy Pod, and exports everything directly to the selected managed backend.

Logs use a pull-based local step: the Collector tails files rather than receiving logs over OTLP, and Hardy's OTLP log exporter is disabled to prevent duplicate records. Metrics and traces are pushed by Hardy to the Collector because they have no file representation.

Per-bundle tracing is a first-class signal. Selected bundles carry a trace marker through the BPA, every processing stage of a marked bundle produces a span in one trace whose identity is derived from the bundle ID, and those traces are always retained. Diagnostic function-level tracing remains available as an on-demand developer build.

The Collector DaemonSet is the only self-operated observability component. There is no Collector gateway and no self-hosted Grafana, Loki, Mimir, Tempo, Prometheus, or message queue.

## Scope and assumptions

The deployment runs a single Hardy BPA replica. Cross-node bundle correlation is out of scope for now, but identifiers are chosen so it can be added without changing the data model. Because every span from the single replica reaches the same Collector, tail sampling is possible without a gateway.

Telemetry serves two audiences. Operators need alerting, dashboards, and service-level indicators built mainly from metrics. Developers need to explain individual bundle outcomes and performance problems, using per-bundle traces, diagnostic traces, and detailed logs.

The design must work on conformant Kubernetes distributions without GKE-only APIs, preserve structured fields, keep backend credentials out of Hardy, and recover collection after Hardy or Collector Pod restarts. Collection is limited to Hardy and its directly related workloads rather than every workload in the cluster.

Telemetry is operational, not an audit ledger. Occasional duplicates are acceptable, and records can be lost after node failure, log rotation, queue exhaustion, or a prolonged backend outage. A requirement for provable retention would need a transactional audit path rather than a larger telemetry stack.

Interactive deployments retain readable console logs. Hardy supports explicit `pretty` and `json` console formats; Kubernetes deployments select `json`.

This document describes what can be collected from Hardy's existing instrumentation plus the minimum enabling changes. Instrumentation that Hardy does not yet have is listed under [Instrumentation gaps](#instrumentation-gaps-future-work) as future work.

## Telemetry requirements

Each requirement is a question someone must be able to answer. The signal column names the primary evidence; the status column states whether it is available with existing instrumentation.

| # | Question | Audience | Primary signal | Status |
| --- | --- | --- | --- | --- |
| R1 | Is the BPA running, restarting, or resource-starved? | Operator | Kubernetes probes, restarts, Pod CPU, memory, filesystem, and network | Available through Kubernetes and the Collector |
| R2 | Is the BPA moving bundles? | Operator | `bpa.bundle.received`, `forwarded`, `delivered`, `dropped{reason}`, byte counters | Available |
| R3 | Why are bundles being dropped or refused? | Operator | `bpa.bundle.dropped{reason}`, `forwarding.failed`, filter counters, `tcpclv4.transfers.refused` | Available |
| R4 | Where are bundles accumulating? | Operator | `bpa.bundle.status{state}`, `bpa.mem_store.*`, `bpa.mem_metadata.*` | Available as counts; dwell time is a gap |
| R5 | Is convergence-layer connectivity working? | Operator | `tcpclv4.session.*`, `tcpclv4.transfers.*`, `tcpclv4.pool.*`, `bpa.cla.registered` | Available as counts; durations are a gap |
| R6 | Is routing configured as intended? | Operator | `bpa.rib.*`, `bpa.fib.entries`, `tvr_*` | Available |
| R7 | Is the storage backend healthy? | Operator | Store cache counters, restart recovery counters, backend dependency metrics | Partial; backend operation metrics are a gap |
| R8 | Is the gRPC application, CLA, and service API healthy? | Operator | `bpa.service.registered`, `bpa.cla.registered`, gRPC health service | Partial; request metrics are a gap |
| R9 | Does a bundle reach external DTN peers end to end? | Operator | Active checks against external services | Deferred; designed separately later |
| R10 | What happened to bundle X? | Developer | Per-bundle trace, lifecycle log events correlated by trace ID | Requires per-bundle tracing |
| R11 | Where does a bundle spend its time inside the BPA? | Developer | Per-bundle trace stage and wait spans | Requires per-bundle tracing |
| R12 | Why is the BPA slow or misbehaving under load? | Developer | Diagnostic function spans, debug logs | Available in the `instrument` build |
| R13 | Is the telemetry pipeline itself delivering? | Operator | Collector self-metrics, backend absence alerts | Available through the Collector |

## Telemetry contract

### Logs

A log record preserves its timestamp, severity, tracing target, message, structured event fields, and the trace and span identifiers of any active span. New instrumentation records searchable values as structured fields rather than embedding them only in message text. Multiline messages are encoded within one JSON object so CRI framing and file offsets stay unambiguous.

Only bounded resource attributes such as service, environment, severity, namespace, and component become indexed labels. Bundle IDs, EIDs, peer identifiers, and error text remain structured metadata. Keys, tokens, payload contents, credentials, and raw cryptographic material never enter logs.

Kubernetes Events for the Hardy namespace (scheduling, probe failures, OOM kills, image pulls) are collected as log records alongside Hardy's own logs.

### Metrics

Hardy's existing `metrics` facade instruments are exported over OTLP with cumulative temporality. The current inventory is counters and gauges with bounded labels: `state` has ten values and `reason` maps the RFC 9171 and RFC 9172 reason codes. Bundle IDs, EIDs, and peer addresses must never become metric labels. A Hardy restart resets cumulative series; backends handle this through the series start timestamp.

| Family | Instruments | Answers |
| --- | --- | --- |
| Bundle flow | `bpa.bundle.{received,originated,forwarded,delivered,dropped,reassembled}`, byte and duplicate counters | R2, R3 |
| Bundle state | `bpa.bundle.status{state}` | R4 |
| Storage | `bpa.store.cache.*`, `bpa.mem_store.*`, `bpa.mem_metadata.*`, `bpa.restart.*` | R4, R7 |
| Administrative records | `bpa.status_report.*`, `bpa.admin_record.*` | R3 |
| Filtering | `bpa.filter.{filtered,modified}` | R3 |
| Registries and routing | `bpa.cla.registered`, `bpa.service.registered`, `bpa.rib.*`, `bpa.fib.entries` | R6, R8 |
| TCPCLv4 | `tcpclv4.session.*`, `tcpclv4.transfers.*`, `tcpclv4.segments.*`, `tcpclv4.pool.*` | R5 |
| TVR | `tvr_contacts`, `tvr_sessions`, `tvr_active_routes`, `tvr_timeline_depth`, `tvr_route_*`, `tvr_file_reloads` | R6 |

The Collector adds infrastructure metrics that need no Hardy change:

| Source | Collector component | Answers |
| --- | --- | --- |
| Hardy Pod and container CPU, memory, filesystem, and network | `kubeletstats` receiver, filtered to the Hardy Pod | R1 |
| Container restarts and termination reasons | `k8s_cluster` receiver, scoped to the Hardy namespace | R1 |
| PostgreSQL metadata store, when selected | `postgresql` receiver | R7 |
| Collector receive, queue, export, and drop counts | Collector internal telemetry | R13 |

The metric export interval is set with `OTEL_METRIC_EXPORT_INTERVAL`. The 60-second default is retained until dashboards demonstrate a need for finer resolution, because both backends bill by series and sample volume.

### Health

Hardy already registers the standard gRPC health service on its gRPC listener. Kubernetes uses a native gRPC startup and liveness probe against it, and a TCP readiness probe against the TCPCLv4 listener. The health status is currently set to serving at startup and does not reflect storage or CLA readiness; see the gaps below.

Probes prove process liveness, not that bundles flow. End-to-end checks against external services (R9) will be designed separately and are not part of this architecture.

### Per-bundle traces

Per-bundle tracing answers R10 and R11 for selected bundles with full fidelity instead of sampling everything.

**Selection.** A Classifier in the existing BPA filter pipeline marks bundles for tracing by writing a trace flag into a filter slot through its metadata delta. Selection rules use EID patterns on source and destination, each with a sampling fraction applied deterministically: a matching bundle is selected when a hash of its bundle ID falls below the rule's threshold. The decision is therefore a pure function of the bundle and the configuration, as slot values must be, and re-running the Classifier when a recovered bundle is re-admitted after a restart reaches the same decision, so a trace is not cut short. The flag is persisted with the bundle metadata so tracing continues after a BPA restart.

A global cap bounds the number of newly marked bundles per minute so a broad rule cannot flood the backend. The cap is the only stateful part of selection and applies only to bundles at first ingress or origination; it never removes the flag from a bundle that is already traced. Re-admission after a restart re-derives the flag without the cap, so a bundle that was capped before the restart can start tracing after it and produce a partial trace, which is acceptable for operational telemetry.

**Identity.** The trace ID is derived deterministically from the bundle ID: source EID, creation timestamp, and sequence number. Fragment offset and length are span attributes rather than part of the trace ID, so fragments and the reassembled bundle share one trace. The root span ID is derived from the same input. A restarted BPA, or in future a downstream node, therefore produces spans in the same trace without propagating context in an extension block.

**Span model.** No span remains open while a bundle waits. Each processing stage emits a short span that is a child of the deterministic root span: ingress, filtering, dispatch, storage, forwarding attempt, CLA transfer, delivery, status reporting, and drop. Time spent waiting in a state such as `forward_pending` or `waiting_for_service` is emitted, when the bundle leaves that state, as a wait span with an explicit start timestamp taken from the state-entry time stored in the metadata. Wait time is therefore visible on the trace timeline even when it lasts hours.

**Attributes.** Spans carry the bundle ID components, the bundle state, next hop, CLA name, reason code, and bundle size. Every per-bundle span carries `hardy.bundle.traced=true`. Source and destination EIDs are present and follow the same access and retention classification as logs. Payload content is never recorded.

**Retention.** Marked bundles are sampled at the source and always retained by the Collector. A bundle trace may span longer than any tail-sampling decision window, so retention relies on the per-span marker attribute rather than on a whole-trace decision. Lifecycle log events emitted while a marked bundle is being processed carry its trace and span IDs, so backends link logs to the trace.

### Diagnostic traces

The existing `instrument` cargo feature adds about 120 function-level spans across the BPA, TCPCLv4, storage, and gRPC crates. They are built into a separate image tag that developers deploy temporarily to investigate R12, not into the default image.

Diagnostic traces use parent-based ratio head sampling configured through the standard `OTEL_TRACES_SAMPLER` and `OTEL_TRACES_SAMPLER_ARG` variables. Per-bundle spans remain sampled regardless of the ratio. The Collector applies tail sampling as a second stage: it keeps traces containing errors, traces above a latency threshold, all per-bundle traces, and a small probabilistic baseline.

## Architecture

```mermaid
flowchart LR
    subgraph Node["Node hosting the Hardy BPA Pod"]
        BPA["Hardy BPA Pod"]
        CRI["CRI log files"]
        Kubelet["Pod resource metrics"]
        Agent["OpenTelemetry Collector<br/>DaemonSet Pod"]
        State["Persistent offsets<br/>and export queues"]

        BPA -->|"JSON stderr"| CRI
        BPA -->|"OTLP metrics and traces"| Agent
        CRI -->|"filelog receiver"| Agent
        Kubelet -->|"kubeletstats receiver"| Agent
        Agent <--> State
    end

    API["Kubernetes API<br/>Events, Pod and Job state"] -->|"k8s_cluster and k8sobjects receivers"| Agent
    Agent -->|"OTLP over TLS"| Backend["Grafana Cloud or<br/>Google Cloud Observability"]
```

Kubernetes captures container stdout and stderr in CRI-formatted files and rotates them, so no logging sidecar is added. The Collector runs as a DaemonSet because CRI files and kubelet statistics are local to each node. Collectors on nodes without a Hardy Pod select no files and receive no OTLP traffic, so their export volume is negligible.

Hardy sends OTLP to an internal Kubernetes Service with `internalTrafficPolicy: Local`, so traffic always reaches the Collector on Hardy's own node and is never reachable from outside the cluster.

Cluster-scoped receivers (`k8s_cluster`, `k8sobjects`, and `postgresql`) would produce duplicates if every DaemonSet Pod ran them. They run under the Collector's Kubernetes leader-elector extension so only one Pod collects them. If the selected Collector release does not support leader election for these receivers, a one-replica Collector Deployment with the same exporter overlay hosts them instead.

## Collector pipelines

| Pipeline | Receivers | Processors, in order | Exporter |
| --- | --- | --- | --- |
| Logs | `filelog` (Hardy containers), `k8sobjects` (Events, leader only) | `memory_limiter`, `k8sattributes`, `resource`, `transform` (severity and redaction), `batch` | Backend overlay with persistent queue |
| Metrics | `otlp` (Hardy), `kubeletstats`, `k8s_cluster` and `postgresql` (leader only) | `memory_limiter`, `k8sattributes`, `resource`, `filter` (Hardy workloads only), `batch` | Backend overlay with persistent queue |
| Traces | `otlp` (Hardy) | `memory_limiter`, `k8sattributes`, `resource`, `transform` (redaction), `tail_sampling`, `batch` | Backend overlay with persistent queue |

The Collector's own metrics are exported through its internal telemetry configuration. Because a broken exporter also silences these metrics, operators rely on backend-side absence alerts for Hardy and Collector series.

Tail sampling buffers every span until its decision window closes. Its memory limit and decision window are sized from measured diagnostic trace volume, and the `memory_limiter` protects the Collector if diagnostic traffic exceeds that size.

## Restart recovery and delivery semantics

The Collector uses the `file_storage` extension on a dedicated per-node host path for receiver offsets and all three export queues. This state survives a Collector Pod replacement on the same node. The queues protect restarts and short interruptions but are not sized for a one-hour or 24-hour backend outage.

| Failure | Expected behavior |
| --- | --- |
| Hardy process or Pod restart | The Collector continues reading the CRI file until Kubernetes rotates it. Metrics recorded since the last export and spans buffered in Hardy are lost; cumulative counters restart from zero. Per-bundle traces continue in the same trace after recovery. |
| Collector Pod restart on the same node | Persistent offsets let the new Collector resume log collection; records near the checkpoint can be duplicated. Hardy's OTLP exports fail and retry during the restart, and spans held in tail-sampling buffers are lost. |
| Short backend interruption | Queued exporters retry with backoff. |
| Queue exhaustion or unread file rotation | Records can be lost. |
| Node and local disk loss | Unexported records and Collector state are lost. |
| Lost export acknowledgement | Retried records can be duplicated. |

Collector health is not proof of end-to-end delivery. Operations monitor receiver refusal counts, queue occupancy and capacity, permanent exporter failures, dropped records, state-volume usage, backend ingestion errors, and the absence of expected Hardy series.

## Backend separation

The common Collector configuration owns receivers, processors, resource attributes, filtering, sampling, batching, persistent state, and self-telemetry. A small backend-specific overlay owns only the exporter and its authentication.

| Backend profile | Export path | Authentication |
| --- | --- | --- |
| Grafana Cloud | OTLP endpoint feeding managed Loki, Mimir, and Tempo | Scoped write-only token delivered to Collector Pods as a Kubernetes Secret |
| Google Cloud Observability | Google Telemetry API feeding Cloud Logging, Cloud Monitoring, and Cloud Trace | `googleclientauth` with Workload Identity Federation or another Application Default Credentials source |

Backend neutrality ends at the export contract. Queries, dashboards, alert definitions, retention controls, ingestion exclusions, quotas, and costs remain backend-specific. Each profile must be evaluated on how it bills metric series, log volume, and trace spans, and on how it searches traces by span attribute, since per-bundle lookup depends on finding a trace from a bundle ID. Downloadable GCP service-account keys and Grafana credentials embedded in images or configuration files are not acceptable.

Managed OpenTelemetry for GKE is a valid replacement for the DaemonSet when GKE becomes a committed platform and managed operation is more important than portability. Grafana Alloy is a valid Collector distribution when Grafana-specific support becomes more important than distribution neutrality.

## Signal rollout

### Phase 1: logs and infrastructure

Hardy emits JSON to stderr with every OTLP provider explicitly disabled. Leaving a provider at its default is not acceptable: the OTLP exporter then targets `localhost:4317` inside the Hardy Pod, where nothing listens, and every export fails silently. Until the provider switches listed under [Required Hardy changes](#required-hardy-changes) ship, Phase 1 uses a `bpa-server` image built without the `otel` feature, which installs only the console subscriber. The Collector tails Hardy logs and collects Kubernetes Events, Pod resource metrics, restart state, and its own telemetry. The Hardy Deployment gains gRPC startup and liveness probes and a TCP readiness probe. Operations establish retention, ingestion limits, queries, and alerts for startup failure, restart loops, resource pressure, probe failure, and Collector export failure. This phase answers R1 and R13.

### Phase 2: Hardy metrics

Hardy enables only its OTLP metric provider and sets `OTEL_EXPORTER_OTLP_METRICS_ENDPOINT` to the internal Collector Service. The signal-specific variable is used rather than `OTEL_EXPORTER_OTLP_ENDPOINT` so that enabling metrics never redirects traces or logs. Dashboards and alerts use the existing bounded labels for bundle flow, drop reasons, bundle state, CLA sessions, routing, and storage caches. When PostgreSQL storage is selected, its receiver is enabled. This phase answers R2 through R8 at the level existing instrumentation allows.

### Phase 3: per-bundle tracing

Hardy enables its trace provider and gains the per-bundle tracing filter, deterministic trace identity, and stage and wait spans. Selection starts with narrow operator-defined EID pattern rules and widens under the rate limit as volume is measured. Backend queries are built to find a trace from a bundle ID. This phase answers R10 and R11.

### Phase 4: diagnostic tracing on demand

The `instrument` image is published as a separate tag with documented sampling settings, and the Collector tail-sampling policies are tuned from measured volume. Developers deploy it temporarily to investigate R12. Blanket unsampled diagnostic tracing is unsuitable for a busy BPA.

## Required Hardy changes

These changes enable the phases above. They are prerequisites rather than coverage improvements.

| Phase | Change |
| --- | --- |
| 1 | Console formatting supports explicit `pretty` and newline-delimited `json` modes. |
| 1 | Log, metric, and trace providers are independently enabled or disabled; the console subscriber works when every OTLP provider is disabled; the guard owns and shuts down only the enabled providers. |
| 1 | No exporter is constructed when its signal is disabled, rather than exporting to the default `localhost:4317` and failing silently. |
| 3 | Standard `OTEL_TRACES_SAMPLER` configuration is honored, with per-bundle spans always sampled. |
| 3 | The per-bundle tracing Classifier with hash-based deterministic selection and a first-ingress cap, the persisted trace-flag slot, deterministic trace and root span IDs, stage spans, wait spans with explicit start times, and trace-correlated lifecycle log events. |

OTLP logs remain disabled in every phase to avoid duplicating file-collected events.

## Instrumentation gaps (future work)

Existing instrumentation leaves the following questions only partially answered. Each gap is recorded with the requirement it serves and the proposed instrument; none blocks the rollout above.

| Gap | Requirement | Proposed instrumentation |
| --- | --- | --- |
| No histograms in production code | R4, R5, R7, R12 | Introduce histograms with explicit bucket boundaries suited to DTN timescales, from milliseconds to hours. |
| Dwell time per bundle state is unknown | R4 | Histogram of time spent in each `state`, recorded on state transitions. |
| Age of the oldest waiting bundle is unknown | R4 | Observable gauge of the oldest bundle creation time per waiting state. |
| Backlog per next hop or CLA is unknown | R4, R5 | Gauge of `forward_pending` bundles labelled by CLA name, which is bounded by configuration. |
| Storage backends emit no metrics | R7 | Operation latency histogram and error counter per operation for the sqlite, postgres, localdisk, and s3 backends, plus capacity gauges where the backend can report them. |
| gRPC API emits no request metrics | R8 | Standard RPC server metrics (request count, error status, duration) per gRPC method. |
| TCPCLv4 transfer and session durations are unknown | R5 | Histograms of transfer duration and session lifetime; termination counter labelled by reason code. |
| Planned TVR contacts cannot be compared with actual sessions | R5, R6 | Counter of scheduled contacts that ended without an established session. |
| BPSec outcomes are visible only as drop reasons | R3 | Counters of security operations verified, failed, and skipped, labelled by operation type and key ID, never key material. |
| Health status is static | R1, R8 | Report gRPC health as not serving until storage recovery and CLA registration complete, and when storage becomes unavailable. |
| Push-recorded gauges can export a stale value under concurrency | R4 | Register gauges as OpenTelemetry observable gauges read at export time. |
| Bundle lifecycle events are not consistently structured | R10 | Emit one structured event per lifecycle transition with stable field names for bundle ID, state, reason, and next hop. |
| Log level changes require a restart | R12 | Runtime adjustment of the log filter through the administrative interface. |
| No process or async runtime metrics | R1, R12 | Process memory and file descriptors, and Tokio runtime task and queue metrics. |

## Security and operational consequences

The Collector DaemonSet is a security boundary: it reads node-level container logs, queries the kubelet and the Kubernetes API, and holds backend write credentials. Its service account is limited to the Hardy namespace where possible, the Pod log mount is read-only, only the dedicated state directory is writable, and network policy limits OTLP ingress to Hardy and egress to the backend.

Per-bundle traces and lifecycle logs contain EIDs, peer addresses, and bundle metadata. Access to log bodies and trace attributes is narrower than access to aggregate dashboards, and retention follows the classification of that data. Redaction in the Collector is a second boundary and does not replace safe source instrumentation. Deterministic trace IDs derived from bundle IDs are identifiers, not secrets, and must not be treated as access controls.

Each node exports directly to the backend, so credentials are present in every Collector Pod. This is accepted to avoid a central gateway. GCP deployments use workload identity; Grafana credentials use the existing secret-management path and are rotated without changing Hardy.

## Alternatives considered

| Approach | Principal trade-off | Outcome |
| --- | --- | --- |
| Hardy pushes OTLP logs directly | Fewer file-collection concerns, but application buffers are lost on crash and backend delivery is coupled to Hardy | Rejected for logs |
| Hardy exports directly to the backend | No Collector, but credentials enter Hardy and enrichment, redaction, sampling, and buffering are lost | Rejected |
| Central Collector Deployment only | Cannot tail CRI files or read kubelet statistics on every node | Rejected |
| DaemonSet plus gateway | Centralizes credentials and enables tail sampling across replicas, but doubles Collector infrastructure | Deferred; a single replica allows tail sampling in the DaemonSet |
| Logging sidecar per Hardy Pod | Avoids node-level collection but adds a container and queue to every Pod | Rejected |
| Cluster-wide collection | Reuses one agent for every workload but broadens RBAC, cost, and data exposure | Rejected; Hardy and related workloads only |
| Blanket diagnostic tracing for bundle history | No new Hardy code, but volume is unbounded and wait time between stages is invisible | Rejected in favor of per-bundle tracing |
| Bundle history from logs only | No trace backend needed, but no timeline and manual correlation | Retained as a fallback through trace-correlated lifecycle events |
| Trace context in a bundle extension block | Standard propagation, but changes bundles on the wire and is unnecessary with deterministic IDs | Rejected |
| Self-hosted Grafana LGTM stack | Full control but requires operating several storage and query services | Rejected in favor of managed storage |

## Reconsideration triggers

Add a gateway when Hardy runs more than one replica and tail sampling is still required, or when centralized egress, credential isolation, tenant routing, or measured Collector scale requires it. Extend per-bundle tracing across nodes when several Hardy nodes forward to each other; the deterministic trace ID already supports this. Increase persistent buffering only after measured volume and an explicit outage recovery objective justify the node storage and replay load. Replace operational telemetry with a transactional audit path if records require provable, non-duplicated retention. Select Managed OpenTelemetry for GKE when GKE portability is no longer required.

## Sources

- [Hardy OpenTelemetry design](../../otel/docs/design.md) and [`hardy_otel::init()`](../../otel/src/lib.rs) describe the current three-signal OTLP integration, the `instrument` feature, and the per-bundle tracing intent.
- [Kubernetes logging architecture](https://kubernetes.io/docs/concepts/cluster-administration/logging/) documents CRI log capture, rotation, node agents, sidecars, and direct application push.
- [Kubernetes probes](https://kubernetes.io/docs/concepts/configuration/liveness-readiness-startup-probes/) document native gRPC and TCP probes.
- [OpenTelemetry Collector components for Kubernetes](https://opentelemetry.io/docs/platforms/kubernetes/collector/components/) documents the `filelog`, `kubeletstats`, `k8s_cluster`, `k8sobjects`, and `k8sattributes` components and their deployment patterns.
- [OpenTelemetry Collector agent deployment](https://opentelemetry.io/docs/collector/deployment/agent/) documents the node-local agent pattern.
- [OpenTelemetry Collector resiliency](https://opentelemetry.io/docs/collector/resiliency/) documents queues, retries, persistent `file_storage`, and remaining loss modes.
- [OpenTelemetry tail sampling](https://opentelemetry.io/docs/concepts/sampling/#tail-sampling) documents tail-sampling policies and the requirement that all spans of a trace reach one Collector.
- [OpenTelemetry SDK environment variables](https://opentelemetry.io/docs/specs/otel/configuration/sdk-environment-variables/) document `OTEL_TRACES_SAMPLER` and `OTEL_METRIC_EXPORT_INTERVAL`.
- [Grafana Cloud OTLP ingestion](https://grafana.com/docs/grafana-cloud/send-data/otlp/send-data-otlp/) documents its Collector-based production architecture and three-signal endpoint.
- [Google Cloud OTLP support](https://cloud.google.com/stackdriver/docs/otlp/overview) documents Telemetry API ingestion into Cloud Logging, Cloud Monitoring, and Cloud Trace.
- [Managed OpenTelemetry for GKE](https://cloud.google.com/kubernetes-engine/docs/concepts/managed-otel-gke) documents Google's managed in-cluster OTLP endpoint and its platform trade-off.
