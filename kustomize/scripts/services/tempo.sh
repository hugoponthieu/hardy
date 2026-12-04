# Tempo: traces backend. Needs no configuration, so setup only waits for it.
# There is no Hardy trace check: the default Hardy image creates no spans (they come with the `instrument` build).

TEMPO_STATEFULSET=tempo
TEMPO_PVC=storage-tempo-0
TEMPO_SELECTOR=app.kubernetes.io/instance=tempo

# --- Setup --------------------------------------------------------------------

tempo_setup() {
  log "waiting for Tempo"
  wait_pods_ready "$TEMPO_SELECTOR"
  log "Tempo ready"
}

# --- Check --------------------------------------------------------------------

tempo_check() {
  local CHECK_FAILED=0
  check "Tempo Pod ready" pods_ready "$TEMPO_SELECTOR"
  check "Tempo ready endpoint" svc_get tempo 3200 /ready
  return "$CHECK_FAILED"
}

# --- Teardown -----------------------------------------------------------------

# Deletes every stored trace.
tempo_teardown() {
  log "deleting ${TEMPO_PVC}"
  reset_statefulset_volume "$TEMPO_STATEFULSET" "$TEMPO_PVC"
  wait_pods_ready "$TEMPO_SELECTOR"
  log "Tempo emptied"
}
