# Day-to-day commands for the Hardy dev stack: deploy, inspect, open the UIs, and ping the BPA from the tools Pod. Sourced by main.sh; not executable on its own.

OVERLAY="${OVERLAY:-overlays/dev-fullstack}"
BPA_DEPLOYMENT=hardy-bpa
BPA_SERVICE=hardy-bpa
BPA_TCPCL_PORT=tcpcl
TOOLS_POD=tools
# Where tools-pod.yaml mounts the hardy-dtn-trust ConfigMap.
TOOLS_TRUST_DIR=/etc/hardy-tls/trust
# The BPA's node number (admin-endpoints in base/config.yaml) and its built-in echo service.
ECHO_EID="${ECHO_EID:-ipn:1.7}"

DEV_COMMANDS=(deploy render delete status logs restart shell bp ping ca grafana vault)

dev_usage() {
  cat <<EOF
  deploy            Render ${OVERLAY} with Helm and apply it.
  render [file]     Render ${OVERLAY} to a file (default: rendered.yaml).
  delete            Delete everything ${OVERLAY} deployed.
  status            List the Pods, Services, and ExternalSecrets.
  logs [args...]    Follow the BPA logs; extra args go to kubectl logs.
  restart           Restart the BPA Deployment and wait for the rollout.
  shell             Open a shell in the tools Pod.
  bp [args...]      Run the bp CLI in the tools Pod.
  ping [args...]    Ping the BPA echo service (${ECHO_EID}) over TLS from the
                    tools Pod through the ${BPA_SERVICE} Service IP, verifying
                    the BPA certificate against hardy-dtn-trust. Extra args go
                    to bp ping (default: -c 5).
  ca                Print the Vault root CA certificate, the file external
                    peers trust, and its SHA-256 fingerprint.
  grafana           Port-forward Grafana to http://localhost:3000.
  vault             Port-forward Vault to http://localhost:8200.
EOF
}

is_dev_command() { [[ " ${DEV_COMMANDS[*]} " == *" $1 "* ]]; }

# --- Stack --------------------------------------------------------------------

render() { kubectl kustomize --enable-helm "${ROOT}/${OVERLAY}"; }

cmd_deploy() { render | k apply --server-side -f -; }

cmd_render() {
  local file=${1:-${ROOT}/rendered.yaml}
  render >"$file"
  log "rendered ${OVERLAY} to ${file}"
}

cmd_delete() { render | k delete --ignore-not-found -f -; }

cmd_status() {
  k get pods --output=wide
  echo
  k get services
  echo
  k get secretstores,externalsecrets,issuers,certificates
  echo
  k get bundles
}

# --- BPA ----------------------------------------------------------------------

cmd_logs() { k logs --follow "deployment/${BPA_DEPLOYMENT}" "$@"; }

cmd_restart() {
  k rollout restart "deployment/${BPA_DEPLOYMENT}"
  k rollout status "deployment/${BPA_DEPLOYMENT}" --timeout="${TIMEOUT_SECONDS}s"
}

# --- Tools Pod ----------------------------------------------------------------

wait_tools_ready() {
  k wait --for=condition=Ready "pod/${TOOLS_POD}" --timeout="${TIMEOUT_SECONDS}s" >/dev/null \
    || die "tools Pod not ready after ${TIMEOUT_SECONDS}s (is overlays/dev deployed?)"
}

# Runs a command in the tools Pod, with a TTY when this terminal has one.
tools_exec() {
  local -a flags=(--stdin)
  if [[ -t 0 && -t 1 ]]; then
    flags+=(--tty)
  fi
  wait_tools_ready
  k exec "${flags[@]}" "$TOOLS_POD" -- "$@"
}

cmd_shell() { tools_exec bash; }

cmd_bp() { tools_exec bp "$@"; }

# Prints <cluster-ip>:<port> of the BPA's TCPCLv4 Service port.
bpa_tcpcl_address() {
  local ip port
  ip=$(k get service "$BPA_SERVICE" --output=jsonpath='{.spec.clusterIP}')
  port=$(k get service "$BPA_SERVICE" \
    --output=jsonpath="{.spec.ports[?(@.name==\"${BPA_TCPCL_PORT}\")].port}")
  [[ -n $ip && $ip != None ]] || die "Service ${BPA_SERVICE} has no cluster IP"
  [[ -n $port ]] || die "Service ${BPA_SERVICE} has no ${BPA_TCPCL_PORT} port"
  # Bracket IPv6 addresses so host:port stays unambiguous.
  if [[ $ip == *:* ]]; then
    ip="[${ip}]"
  fi
  printf '%s:%s\n' "$ip" "$port"
}

cmd_ping() {
  local peer
  peer=$(bpa_tcpcl_address)
  (($# > 0)) || set -- -c 5
  log "pinging ${ECHO_EID} at ${peer}"
  tools_exec bp ping --tls-ca "$TOOLS_TRUST_DIR" "$@" "$ECHO_EID" "$peer"
}

# --- PKI ----------------------------------------------------------------------

# Prints the root CA certificate on stdout and its fingerprint on stderr. Peers outside the cluster add the certificate to their trust store after confirming the fingerprint over a second, authenticated channel.
cmd_ca() {
  local root
  root=$(vault_pki_root_certificate)
  printf '%s\n' "$root"
  log "SHA-256 fingerprint: $(openssl x509 -noout -fingerprint -sha256 <<<"$root")" >&2
}

# --- Local access -------------------------------------------------------------

cmd_grafana() {
  log "Grafana at http://localhost:3000 (Ctrl+C to stop)"
  k port-forward service/grafana 3000:80
}

cmd_vault() {
  log "Vault at http://localhost:8200 (Ctrl+C to stop)"
  k port-forward service/vault 8200:8200
}
