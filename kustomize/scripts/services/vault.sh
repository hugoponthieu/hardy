# Vault: initialization, unsealing, application secrets, and the Kubernetes auth role used by External Secrets Operator.

VAULT_STATEFULSET=vault
VAULT_POD=vault-0
VAULT_PVC=data-vault-0
VAULT_INIT_FILE="${SECRETS_DIR}/.vault-init.json"
VAULT_POLICY_FILE="${ROOT}/platform/vault-policy.hcl"
VAULT_ROLE=hardy-external-secrets
VAULT_SECRETS=(jwks s3 postgres)

# --- Setup --------------------------------------------------------------------

vault_setup() {
  log "waiting for Vault to answer"
  retry vault_reachable || die "Vault is unreachable after ${TIMEOUT_SECONDS}s"

  vault_init
  vault_unseal
  vault_enable_kv
  run_parallel vault_store_secrets vault_write_policy vault_configure_kubernetes_auth
  log "Vault configured"
}

vault_init() {
  local initialized
  initialized=$(vault_status_field initialized)
  if [[ $initialized == true ]]; then
    [[ -s $VAULT_INIT_FILE ]] ||
      die "Vault is initialized but ${VAULT_INIT_FILE} is missing; run 'main.sh teardown vault' to reset it"
    log "already initialized"
    return
  fi

  log "initializing"
  (
    umask 077
    k exec "$VAULT_POD" -- vault operator init -key-shares=1 -key-threshold=1 -format=json \
      >"${VAULT_INIT_FILE}.tmp"
  )
  mv "${VAULT_INIT_FILE}.tmp" "$VAULT_INIT_FILE"
}

vault_unseal() {
  local sealed
  sealed=$(vault_status_field sealed)
  if [[ $sealed == false ]]; then
    log "already unsealed"
    return
  fi

  log "unsealing"
  jq --raw-output '.unseal_keys_b64[0]' "$VAULT_INIT_FILE" |
    k exec --stdin "$VAULT_POD" -- sh -c 'read -r key && exec vault operator unseal "$key"' >/dev/null
}

vault_enable_kv() {
  if vault_has_mount secrets secret/; then
    log "KV engine already mounted at secret/"
    return
  fi
  log "enabling KV v2 at secret/"
  vault_cmd secrets enable -path=secret kv-v2 >/dev/null
}

vault_store_secrets() {
  run_parallel vault_put_jwks vault_put_s3 vault_put_postgres
}

vault_put_jwks() {
  vault_cmd --stdin "${SECRETS_DIR}/keys.jwks" kv put -mount=secret hardy/jwks value=- >/dev/null
  log "stored hardy/jwks"
}

vault_put_s3() {
  load_env .env.s3.secret
  vault_cmd --stdin <(jq --null-input '{accessKey: env.S3_ACCESS_KEY, secretKey: env.S3_SECRET_KEY}') \
    kv put -mount=secret hardy/s3 - >/dev/null
  log "stored hardy/s3"
}

vault_put_postgres() {
  load_env .env.postgres.secret
  vault_cmd --stdin <(jq --null-input '{username: env.POSTGRES_USERNAME, password: env.POSTGRES_PASSWORD}') \
    kv put -mount=secret hardy/postgres - >/dev/null
  log "stored hardy/postgres"
}

vault_write_policy() {
  vault_cmd --stdin "$VAULT_POLICY_FILE" policy write "$VAULT_ROLE" - >/dev/null
  log "wrote policy ${VAULT_ROLE}"
}

# The role's audience must match the one requested by base/secret-store.yaml.
vault_configure_kubernetes_auth() {
  if vault_has_mount auth kubernetes/; then
    log "Kubernetes auth already enabled"
  else
    vault_cmd auth enable kubernetes >/dev/null
    log "enabled Kubernetes auth"
  fi

  vault_cmd write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc >/dev/null
  vault_cmd write "auth/kubernetes/role/${VAULT_ROLE}" \
    bound_service_account_names="$VAULT_ROLE" \
    bound_service_account_namespaces="$NAMESPACE" \
    audience=vault \
    policies="$VAULT_ROLE" \
    ttl=1h >/dev/null
  log "wrote role ${VAULT_ROLE}"
}

# --- Check --------------------------------------------------------------------

vault_check() {
  local CHECK_FAILED=0 name
  check "Vault init file present" test -s "$VAULT_INIT_FILE"
  check "Vault initialized" vault_status_is initialized true
  check "Vault unsealed" vault_status_is sealed false
  check "KV engine mounted at secret/" vault_has_mount secrets secret/
  for name in "${VAULT_SECRETS[@]}"; do
    check "secret hardy/${name} readable" vault_cmd kv get -mount=secret "hardy/${name}"
  done
  check "policy ${VAULT_ROLE} exists" vault_cmd policy read "$VAULT_ROLE"
  check "Kubernetes auth role ${VAULT_ROLE} exists" vault_cmd read "auth/kubernetes/role/${VAULT_ROLE}"
  return "$CHECK_FAILED"
}

# --- Teardown -----------------------------------------------------------------

# Wipes Vault's storage so it comes back uninitialized. The StatefulSet is scaled down first so the claim is not in use while it is deleted.
vault_teardown() {
  log "scaling Vault down"
  k scale statefulset "$VAULT_STATEFULSET" --replicas=0 >/dev/null
  k wait --for=delete "pod/${VAULT_POD}" --timeout="${TIMEOUT_SECONDS}s" >/dev/null 2>&1 || true

  log "deleting ${VAULT_PVC}"
  k delete pvc "$VAULT_PVC" --ignore-not-found --timeout="${TIMEOUT_SECONDS}s" >/dev/null
  rm -f "$VAULT_INIT_FILE"

  log "scaling Vault up"
  k scale statefulset "$VAULT_STATEFULSET" --replicas=1 >/dev/null
  retry vault_reachable || die "Vault is unreachable after ${TIMEOUT_SECONDS}s"
  log "Vault reset (uninitialized)"
}

# --- Helpers ------------------------------------------------------------------

# Runs `vault ARGS...` in the Vault Pod with the root token. The token travels on stdin, never on a command line. With --stdin FILE, the file's content follows the token, for arguments such as `value=-` or `-`.
vault_cmd() {
  local input=/dev/null
  if [[ $1 == --stdin ]]; then
    input=$2
    shift 2
  fi
  { jq --raw-output '.root_token' "$VAULT_INIT_FILE"; cat "$input"; } |
    k exec --stdin "$VAULT_POD" -- \
      sh -c 'read -r VAULT_TOKEN && export VAULT_TOKEN && exec vault "$@"' vault "$@"
}

# `vault status` exits 0 when unsealed, 2 when sealed, and 1 on error.
vault_reachable() {
  local rc=0
  k exec "$VAULT_POD" -- vault status >/dev/null 2>&1 || rc=$?
  ((rc != 1))
}

vault_status_field() {
  local status
  status=$(k exec "$VAULT_POD" -- vault status -format=json 2>/dev/null || true)
  [[ -n $status ]] || die "cannot read Vault status"
  jq --raw-output ".$1" <<<"$status"
}

vault_status_is() { [[ $(vault_status_field "$1") == "$2" ]]; }

# vault_has_mount secrets|auth PATH/
vault_has_mount() {
  vault_cmd "$1" list -format=json | jq --exit-status --arg path "$2" 'has($path)' >/dev/null
}
