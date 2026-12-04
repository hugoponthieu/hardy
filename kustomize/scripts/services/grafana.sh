# Grafana: the UI over Mimir, Loki, and Tempo. Its datasources are provisioned by the chart and it keeps no state.

GRAFANA_SELECTOR=app.kubernetes.io/name=grafana,app.kubernetes.io/instance=grafana
GRAFANA_DATASOURCES=(mimir loki tempo)
GRAFANA_DASHBOARDS=(hardy-metrics hardy-logs hardy-traces)

# --- Setup --------------------------------------------------------------------

grafana_setup() {
  log "waiting for Grafana"
  wait_pods_ready "$GRAFANA_SELECTOR"
  log "Grafana ready"
}

# --- Check --------------------------------------------------------------------

grafana_check() {
  local CHECK_FAILED=0 uid
  check "Grafana Pod ready" pods_ready "$GRAFANA_SELECTOR"
  check "Grafana health endpoint" svc_get grafana 80 /api/health
  for uid in "${GRAFANA_DATASOURCES[@]}"; do
    check "Grafana datasource ${uid} healthy" grafana_datasource_healthy "$uid"
  done
  for uid in "${GRAFANA_DASHBOARDS[@]}"; do
    check "Grafana dashboard ${uid} provisioned" svc_get grafana 80 "/api/dashboards/uid/${uid}"
  done
  return "$CHECK_FAILED"
}

# Asks Grafana to test the datasource against its backend; anonymous users are Admin in the local values.
grafana_datasource_healthy() {
  svc_get grafana 80 "/api/datasources/uid/$1/health" | jq --exit-status '.status == "OK"' >/dev/null
}

# --- Teardown -----------------------------------------------------------------

grafana_teardown() {
  log "Grafana keeps no state; nothing to reset"
}
