# Mimir: metrics backend. Needs no configuration, so setup only waits for it.

MIMIR_STATEFULSET=mimir
MIMIR_PVC=storage-mimir-0
MIMIR_SELECTOR=app.kubernetes.io/name=mimir
MIMIR_HARDY_QUERY='count({job="hardy-bpa-server"})'

# --- Setup --------------------------------------------------------------------

mimir_setup() {
  log "waiting for Mimir"
  wait_pods_ready "$MIMIR_SELECTOR"
  log "Mimir ready"
}

# --- Check --------------------------------------------------------------------

mimir_check() {
  local CHECK_FAILED=0
  check "Mimir Pod ready" pods_ready "$MIMIR_SELECTOR"
  check "Mimir ready endpoint" svc_get mimir 8080 /ready
  # Hardy exports metrics every 60 seconds, so this fails during its first minute.
  check "Hardy metrics in Mimir" mimir_has_result "$MIMIR_HARDY_QUERY"
  return "$CHECK_FAILED"
}

# Succeeds when the instant PromQL query returns at least one series.
mimir_has_result() {
  svc_get mimir 8080 "/prometheus/api/v1/query?query=$(uri_encode "$1")" |
    jq --exit-status '.data.result | length > 0' >/dev/null
}

# --- Teardown -----------------------------------------------------------------

# Deletes every stored metric.
mimir_teardown() {
  log "deleting ${MIMIR_PVC}"
  reset_statefulset_volume "$MIMIR_STATEFULSET" "$MIMIR_PVC"
  wait_pods_ready "$MIMIR_SELECTOR"
  log "Mimir emptied"
}
