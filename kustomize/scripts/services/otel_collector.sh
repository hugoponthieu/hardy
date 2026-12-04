# OpenTelemetry Collector: the node-local DaemonSet that receives Hardy's OTLP, tails the namespace's logs, collects Kubernetes telemetry, and exports to Mimir, Loki, and Tempo. Its configuration is all in the chart values.

OTEL_COLLECTOR_DAEMONSET=otel-collector-agent
OTEL_COLLECTOR_SELECTOR=app.kubernetes.io/instance=otel-collector

# --- Setup --------------------------------------------------------------------

otel_collector_setup() {
  log "waiting for the Collector DaemonSet"
  k rollout status "daemonset/${OTEL_COLLECTOR_DAEMONSET}" --timeout="${TIMEOUT_SECONDS}s" >/dev/null
  log "Collector running"
}

# --- Check --------------------------------------------------------------------

otel_collector_check() {
  local CHECK_FAILED=0
  check "Collector Pods ready" pods_ready "$OTEL_COLLECTOR_SELECTOR"
  check "Collector containers never restarted" pods_never_restarted "$OTEL_COLLECTOR_SELECTOR"
  return "$CHECK_FAILED"
}

# --- Teardown -----------------------------------------------------------------

otel_collector_teardown() {
  log "the Collector keeps only log offsets; nothing to reset"
}
