# Vault PKI: the root and intermediate CAs, the role cert-manager signs the Hardy BPA certificate with, and the Kubernetes auth role it logs in with. Sourced by main.sh and called from vault.sh; not a service of its own.

VAULT_PKI_ROOT_MOUNT=pki
VAULT_PKI_INT_MOUNT=pki_int
VAULT_PKI_ROLE=hardy-dtn
VAULT_PKI_SIGNER=hardy-cert-manager
VAULT_PKI_POLICY_FILE="${ROOT}/platform/vault-pki-policy.hcl"

# --- Setup --------------------------------------------------------------------

vault_pki_setup() {
  vault_pki_enable_mount "$VAULT_PKI_ROOT_MOUNT" 87600h
  vault_pki_enable_mount "$VAULT_PKI_INT_MOUNT" 43800h
  vault_pki_generate_root
  vault_pki_generate_intermediate
  run_parallel vault_pki_write_role vault_pki_write_policy
  log "PKI configured"
}

# vault_pki_enable_mount MOUNT MAX_LEASE_TTL
vault_pki_enable_mount() {
  if vault_has_mount secrets "$1/"; then
    log "PKI engine already mounted at $1/"
    return
  fi
  log "enabling PKI at $1/"
  vault_cmd secrets enable -path="$1" -max-lease-ttl="$2" pki >/dev/null
}

vault_pki_generate_root() {
  if vault_pki_has_issuer "$VAULT_PKI_ROOT_MOUNT"; then
    log "root CA already generated"
    return
  fi
  log "generating the root CA"
  vault_cmd write "${VAULT_PKI_ROOT_MOUNT}/root/generate/internal" \
    common_name="Hardy Dev Root CA" \
    issuer_name=hardy-dev-root \
    key_type=ec \
    key_bits=256 \
    ttl=87600h >/dev/null
}

# The intermediate's private key never leaves pki_int/: only its CSR and certificate cross the mounts. set-signed receives the intermediate followed by the root, so every signing response carries the chain up to the root.
vault_pki_generate_intermediate() {
  local csr intermediate root
  if vault_pki_has_issuer "$VAULT_PKI_INT_MOUNT"; then
    log "intermediate CA already generated"
    return
  fi
  log "generating the intermediate CA"
  csr=$(vault_cmd write -format=json "${VAULT_PKI_INT_MOUNT}/intermediate/generate/internal" \
    common_name="Hardy Dev Intermediate CA" \
    key_type=ec \
    key_bits=256 | jq --raw-output '.data.csr')
  intermediate=$(vault_cmd --stdin <(printf '%s\n' "$csr") \
    write -format=json "${VAULT_PKI_ROOT_MOUNT}/root/sign-intermediate" \
    csr=- \
    common_name="Hardy Dev Intermediate CA" \
    format=pem \
    ttl=43800h \
    max_path_length=0 \
    use_csr_values=false | jq --raw-output '.data.certificate')
  root=$(vault_pki_root_certificate)
  vault_cmd --stdin <(printf '%s\n%s\n' "$intermediate" "$root") \
    write "${VAULT_PKI_INT_MOUNT}/intermediate/set-signed" certificate=- >/dev/null
}

# The role is the issuance policy: it limits the names, key type, usages, and lifetime of every certificate cert-manager obtains.
vault_pki_write_role() {
  vault_cmd write "${VAULT_PKI_INT_MOUNT}/roles/${VAULT_PKI_ROLE}" \
    allowed_domains=hardy-bpa,hardy-bpa.default.svc,hardy-bpa.default.svc.cluster.local \
    allow_bare_domains=true \
    allow_subdomains=false \
    allow_localhost=false \
    allow_ip_sans=true \
    enforce_hostnames=true \
    key_type=ec \
    key_bits=256 \
    key_usage=DigitalSignature \
    server_flag=true \
    client_flag=true \
    max_ttl=2160h \
    require_cn=false \
    use_csr_common_name=true \
    use_csr_sans=true >/dev/null
  log "wrote PKI role ${VAULT_PKI_ROLE}"
}

vault_pki_write_policy() {
  vault_cmd --stdin "$VAULT_PKI_POLICY_FILE" policy write "$VAULT_PKI_SIGNER" - >/dev/null
  log "wrote policy ${VAULT_PKI_SIGNER}"
}

# The role's audience must match the one requested by the Issuer in base/issuer.yaml. Called once Kubernetes auth is enabled.
vault_pki_write_auth_role() {
  vault_cmd write "auth/kubernetes/role/${VAULT_PKI_SIGNER}" \
    bound_service_account_names="$VAULT_PKI_SIGNER" \
    bound_service_account_namespaces="$NAMESPACE" \
    audience=vault \
    policies="$VAULT_PKI_SIGNER" \
    ttl=1h >/dev/null
  log "wrote role ${VAULT_PKI_SIGNER}"
}

# --- Check --------------------------------------------------------------------

# Runs the PKI assertions; the caller declares CHECK_FAILED.
vault_pki_check() {
  check "PKI engine mounted at ${VAULT_PKI_ROOT_MOUNT}/" vault_has_mount secrets "${VAULT_PKI_ROOT_MOUNT}/"
  check "PKI engine mounted at ${VAULT_PKI_INT_MOUNT}/" vault_has_mount secrets "${VAULT_PKI_INT_MOUNT}/"
  check "root CA issued" vault_pki_has_issuer "$VAULT_PKI_ROOT_MOUNT"
  check "intermediate CA issued" vault_pki_has_issuer "$VAULT_PKI_INT_MOUNT"
  check "PKI role ${VAULT_PKI_ROLE} exists" vault_cmd read "${VAULT_PKI_INT_MOUNT}/roles/${VAULT_PKI_ROLE}"
  check "policy ${VAULT_PKI_SIGNER} exists" vault_cmd policy read "$VAULT_PKI_SIGNER"
  check "Kubernetes auth role ${VAULT_PKI_SIGNER} exists" vault_cmd read "auth/kubernetes/role/${VAULT_PKI_SIGNER}"
}

# --- Helpers ------------------------------------------------------------------

# `vault list` exits 0 only when the mount holds at least one issuer.
vault_pki_has_issuer() {
  vault_cmd list -format=json "$1/issuers" >/dev/null 2>&1
}

# Prints the root CA certificate in PEM.
vault_pki_root_certificate() {
  vault_cmd read -field=certificate "${VAULT_PKI_ROOT_MOUNT}/cert/ca"
}
