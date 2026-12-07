# Hardy BPA: waits for External Secrets Operator to sync its Secrets from Vault and for cert-manager and trust-manager to deliver its certificate and trust bundle, then for the Deployment to roll out.

HARDY_DEPLOYMENT=hardy-bpa
HARDY_SELECTOR=app=hardy-bpa
HARDY_REPLICAS=1
HARDY_SECRET_STORE=vault
HARDY_EXTERNAL_SECRETS=(hardy-bpa-jwks hardy-bpa-s3 hardy-bpa-postgres)
HARDY_ISSUER=vault-pki
HARDY_CERTIFICATE=hardy-bpa
HARDY_TLS_SECRET=hardy-bpa-tls
HARDY_TRUST_BUNDLE=hardy-dtn-trust
HARDY_PUBLIC_SERVICE=hardy-bpa-tcpcl-public

# --- Setup --------------------------------------------------------------------

hardy_setup() {
  log "scaling ${HARDY_DEPLOYMENT} to ${HARDY_REPLICAS}"
  k scale deployment "$HARDY_DEPLOYMENT" --replicas="$HARDY_REPLICAS" >/dev/null

  log "waiting for the SecretStore and ExternalSecrets"
  hardy_force_sync
  k wait --for=condition=Ready "secretstore/${HARDY_SECRET_STORE}" --timeout="${TIMEOUT_SECONDS}s" >/dev/null
  k wait --for=condition=Ready "${HARDY_EXTERNAL_SECRETS[@]/#/externalsecret/}" \
    --timeout="${TIMEOUT_SECONDS}s" >/dev/null

  log "waiting for the certificate and the trust bundle"
  k annotate --overwrite "issuer/${HARDY_ISSUER}" "force-sync=$(date +%s)" >/dev/null
  k wait --for=condition=Ready "issuer/${HARDY_ISSUER}" --timeout="${TIMEOUT_SECONDS}s" >/dev/null
  hardy_retry_issuance
  k wait --for=condition=Ready "certificate/${HARDY_CERTIFICATE}" --timeout="${TIMEOUT_SECONDS}s" >/dev/null
  k wait --for=condition=Synced "bundle/${HARDY_TRUST_BUNDLE}" --timeout="${TIMEOUT_SECONDS}s" >/dev/null

  hardy_roll_on_new_certificate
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

# Makes cert-manager retry a failed issuance now instead of after its backoff, with the same status change as `cmctl renew`.
hardy_retry_issuance() {
  if condition_true "certificate/${HARDY_CERTIFICATE}"; then
    return
  fi
  k patch "certificate/${HARDY_CERTIFICATE}" --subresource=status --type=merge --patch="$(
    jq --compact-output --null-input --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{status: {conditions: [{type: "Issuing", status: "True", reason: "ManuallyTriggered", message: "Issuance retried by main.sh setup", lastTransitionTime: $now}]}}'
  )" >/dev/null
}

# The BPA reads its certificate only at startup. Recording the serial in the Pod template rolls the Deployment whenever cert-manager issued a new certificate, for example after `teardown vault`, and does nothing otherwise.
hardy_roll_on_new_certificate() {
  local serial
  serial=$(k get secret "$HARDY_TLS_SECRET" --output=jsonpath='{.data.tls\.crt}' |
    base64 --decode | openssl x509 -noout -serial)
  serial=${serial#serial=}
  if [[ $(k get deployment "$HARDY_DEPLOYMENT" --output=json |
    jq --raw-output '.spec.template.metadata.annotations["hardy/certificate-serial"] // ""') == "$serial" ]]; then
    return
  fi
  log "rolling ${HARDY_DEPLOYMENT} onto certificate ${serial}"
  k patch deployment "$HARDY_DEPLOYMENT" --type=merge --patch="$(
    jq --compact-output --null-input --arg serial "$serial" \
      '{spec: {template: {metadata: {annotations: {"hardy/certificate-serial": $serial}}}}}'
  )" >/dev/null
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
  check "Issuer ${HARDY_ISSUER} ready" condition_true "issuer/${HARDY_ISSUER}"
  check "Certificate ${HARDY_CERTIFICATE} ready" condition_true "certificate/${HARDY_CERTIFICATE}"
  check "Bundle ${HARDY_TRUST_BUNDLE} synced" condition_true "bundle/${HARDY_TRUST_BUNDLE}" Synced
  check "${HARDY_TLS_SECRET} ca.crt is the Vault root CA" hardy_ca_is_vault_root
  check "Deployment ${HARDY_DEPLOYMENT} available" condition_true "deployment/${HARDY_DEPLOYMENT}" Available
  check "Hardy BPA Pods ready" pods_ready "$HARDY_SELECTOR"
  check "Hardy BPA containers never restarted" pods_never_restarted "$HARDY_SELECTOR"
  check "Service ${HARDY_PUBLIC_SERVICE} has its requested load balancer IP" hardy_public_ip_assigned
  return "$CHECK_FAILED"
}

# Succeeds when the CA certificate cert-manager stored next to the BPA certificate is the Vault root CA, the trust bundle's only source.
hardy_ca_is_vault_root() {
  local secret_fingerprint root_fingerprint
  secret_fingerprint=$(k get secret "$HARDY_TLS_SECRET" --output=jsonpath='{.data.ca\.crt}' |
    base64 --decode | openssl x509 -noout -fingerprint -sha256)
  root_fingerprint=$(vault_pki_root_certificate | openssl x509 -noout -fingerprint -sha256)
  [[ -n $secret_fingerprint && $secret_fingerprint == "$root_fingerprint" ]]
}

# Succeeds when the public Service's load balancer IP is the one it requested, the IP the BPA certificate names.
hardy_public_ip_assigned() {
  local requested assigned
  requested=$(k get service "$HARDY_PUBLIC_SERVICE" --output=jsonpath='{.spec.loadBalancerIP}')
  assigned=$(k get service "$HARDY_PUBLIC_SERVICE" --output=jsonpath='{.status.loadBalancer.ingress[0].ip}')
  [[ -n $assigned && $assigned == "$requested" ]] ||
    { printf 'requested %s, assigned %s\n' "$requested" "${assigned:-none}"; return 1; }
}

# --- Teardown -----------------------------------------------------------------

# Stops the BPA so nothing writes to PostgreSQL or RustFS while they are wiped.
hardy_teardown() {
  log "scaling ${HARDY_DEPLOYMENT} to 0"
  k scale deployment "$HARDY_DEPLOYMENT" --replicas=0 >/dev/null
  retry pods_absent "$HARDY_SELECTOR" || die "Hardy BPA Pods still present after ${TIMEOUT_SECONDS}s"
  log "Hardy BPA stopped"
}
