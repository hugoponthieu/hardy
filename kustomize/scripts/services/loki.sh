# Loki: logs backend. Needs no configuration, so setup only waits for it.

LOKI_STATEFULSET=loki
LOKI_PVC=storage-loki-0
LOKI_SELECTOR=app.kubernetes.io/instance=loki
LOKI_HARDY_QUERY='{service_name="hardy-bpa-server"}'

# --- Setup --------------------------------------------------------------------

loki_setup() {
  log "waiting for Loki"
  wait_pods_ready "$LOKI_SELECTOR"
  log "Loki ready"
}

# --- Check --------------------------------------------------------------------

loki_check() {
  local CHECK_FAILED=0
  check "Loki Pod ready" pods_ready "$LOKI_SELECTOR"
  check "Loki ready endpoint" svc_get loki 3100 /ready
  check "Hardy logs in Loki (last 15 minutes)" loki_has_result "$LOKI_HARDY_QUERY"
  return "$CHECK_FAILED"
}

# Succeeds when the LogQL stream selector matched at least one line in the last 15 minutes.
loki_has_result() {
  svc_get loki 3100 "/loki/api/v1/query_range?query=$(uri_encode "$1")&since=15m&limit=1" |
    jq --exit-status '.data.result | length > 0' >/dev/null
}

# --- Teardown -----------------------------------------------------------------

# Deletes every stored log line.
loki_teardown() {
  log "deleting ${LOKI_PVC}"
  reset_statefulset_volume "$LOKI_STATEFULSET" "$LOKI_PVC"
  wait_pods_ready "$LOKI_SELECTOR"
  log "Loki emptied"
}
