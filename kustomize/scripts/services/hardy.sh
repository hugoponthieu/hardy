# Hardy BPA: waits for External Secrets Operator to sync its Secrets from Vault, then for the Deployment to roll out.

HARDY_DEPLOYMENT=hardy-bpa
HARDY_SELECTOR=app=hardy-bpa
HARDY_REPLICAS=1
HARDY_SECRET_STORE=vault
HARDY_EXTERNAL_SECRETS=(hardy-bpa-jwks hardy-bpa-s3 hardy-bpa-postgres)

# --- Setup --------------------------------------------------------------------

hardy_setup() {
  log "scaling ${HARDY_DEPLOYMENT} to ${HARDY_REPLICAS}"
  k scale deployment "$HARDY_DEPLOYMENT" --replicas="$HARDY_REPLICAS" >/dev/null

  log "waiting for the SecretStore and ExternalSecrets"
  hardy_force_sync
  k wait --for=condition=Ready "secretstore/${HARDY_SECRET_STORE}" --timeout="${TIMEOUT_SECONDS}s" >/dev/null
  k wait --for=condition=Ready "${HARDY_EXTERNAL_SECRETS[@]/#/externalsecret/}" \
    --timeout="${TIMEOUT_SECONDS}s" >/dev/null

  hardy_replace_pending_pods

  log "waiting for the rollout"
  k rollout status "deployment/${HARDY_DEPLOYMENT}" --timeout="${TIMEOUT_SECONDS}s" >/dev/null
  log "Hardy BPA running"
}

# Makes External Secrets Operator reconcile now instead of after its retry backoff.
hardy_force_sync() {
  local now
  now=$(date +%s)
  k annotate --overwrite "secretstore/${HARDY_SECRET_STORE}" "force-sync=${now}" >/dev/null
  k annotate --overwrite "${HARDY_EXTERNAL_SECRETS[@]/#/externalsecret/}" "force-sync=${now}" >/dev/null
}

# A Pod created before its Secrets existed sits in ContainerCreating behind the kubelet's mount backoff; replacing it starts the BPA right away.
hardy_replace_pending_pods() {
  if [[ -n $(k get pod --selector="$HARDY_SELECTOR" --field-selector=status.phase=Pending --output=name) ]]; then
    log "replacing Pods created before their Secrets"
    k delete pod --selector="$HARDY_SELECTOR" --field-selector=status.phase=Pending --wait=false >/dev/null
  fi
}

# --- Check --------------------------------------------------------------------

hardy_check() {
  local CHECK_FAILED=0 name
  check "SecretStore ${HARDY_SECRET_STORE} ready" condition_true "secretstore/${HARDY_SECRET_STORE}"
  for name in "${HARDY_EXTERNAL_SECRETS[@]}"; do
    check "ExternalSecret ${name} synced" condition_true "externalsecret/${name}"
  done
  check "Deployment ${HARDY_DEPLOYMENT} available" condition_true "deployment/${HARDY_DEPLOYMENT}" Available
  check "Hardy BPA Pods ready" pods_ready "$HARDY_SELECTOR"
  check "Hardy BPA containers never restarted" hardy_no_restarts
  return "$CHECK_FAILED"
}

hardy_no_restarts() {
  local counts
  counts=$(k get pod --selector="$HARDY_SELECTOR" \
    --output=jsonpath='{.items[*].status.containerStatuses[*].restartCount}')
  [[ -n $counts && -z ${counts//[0 ]/} ]]
}

# --- Teardown -----------------------------------------------------------------

# Stops the BPA so nothing writes to PostgreSQL or RustFS while they are wiped.
hardy_teardown() {
  log "scaling ${HARDY_DEPLOYMENT} to 0"
  k scale deployment "$HARDY_DEPLOYMENT" --replicas=0 >/dev/null
  retry pods_absent "$HARDY_SELECTOR" || die "Hardy BPA Pods still present after ${TIMEOUT_SECONDS}s"
  log "Hardy BPA stopped"
}
