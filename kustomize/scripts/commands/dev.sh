# Day-to-day commands for the Hardy dev stack: deploy, inspect, open the UIs, and ping the BPA from the tools Pod. Sourced by main.sh; not executable on its own.

OVERLAY="${OVERLAY:-overlays/dev-fullstack}"
BPA_DEPLOYMENT=hardy-bpa
BPA_PUBLIC_SERVICE=hardy-bpa-tcpcl-public
BPA_TCPCL_PORT=tcpcl
TOOLS_POD=tools
# Where tools-pod.yaml mounts the hardy-dtn-trust ConfigMap.
TOOLS_TRUST_DIR=/etc/hardy-tls/trust
# Cluster-wide operators, deleted in reverse order. They install in parallel, except trust-manager, whose chart holds cert-manager objects and so waits for cert-manager. The platform kustomizations pin them to OPERATOR_NAMESPACE.
OPERATORS=(external-secrets cert-manager trust-manager metallb)
OPERATOR_NAMESPACE=default
# The BPA's node number (admin-endpoints in base/config.yaml) and its built-in echo service.
ECHO_EID="${ECHO_EID:-ipn:1.7}"

DEV_COMMANDS=(operators deploy render delete status logs restart shell bp ping ca grafana vault)

dev_usage() {
  cat <<EOF
  operators [delete]
                    Install the operators once per cluster, before deploy
                    (README step 1): ${OPERATORS[*]},
                    in parallel, trust-manager after cert-manager, waiting
                    for each. With delete, remove them in reverse order, with
                    their CRDs and every object of those kinds.
  deploy            Render ${OVERLAY} with Helm and apply it.
  render [file]     Render ${OVERLAY} to a file (default: rendered.yaml).
  delete            Delete everything ${OVERLAY} deployed.
  status            List the Pods, Services, and ExternalSecrets.
  logs [args...]    Follow the BPA logs; extra args go to kubectl logs.
  restart           Restart the BPA Deployment and wait for the rollout.
  shell             Open a shell in the tools Pod.
  bp [args...]      Run the bp CLI in the tools Pod.
  ping [args...]    Ping the BPA echo service (${ECHO_EID}) over TLS from the
                    tools Pod through the ${BPA_PUBLIC_SERVICE} load
                    balancer IP, which kube-proxy keeps on the node, verifying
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

cmd_operators() {
  case ${1:-} in
    '') operators_install ;;
    delete) operators_delete ;;
    *) die "usage: operators [delete]" ;;
  esac
}

operators_install() {
  run_parallel install_external_secrets install_cert_and_trust_manager install_metallb
  log "operators installed"
}

install_external_secrets() { operator_install external-secrets; }

install_cert_and_trust_manager() {
  operator_install cert-manager
  operator_install trust-manager
}

install_metallb() {
  operator_install metallb
  # The speaker, which answers ARP for load balancer IPs, is a DaemonSet the Deployment wait does not cover.
  log "waiting for the speaker"
  kubectl --namespace "$OPERATOR_NAMESPACE" rollout status daemonset/metallb-speaker \
    --timeout="${TIMEOUT_SECONDS}s" >/dev/null
  log "speaker ready"
}

# operator_install NAME: applies platform/NAME and waits for its Deployments.
operator_install() {
  log "applying $1"
  kubectl kustomize --enable-helm "${ROOT}/platform/$1" | kubectl apply --server-side -f - >/dev/null
  log "waiting for $1"
  kubectl --namespace "$OPERATOR_NAMESPACE" wait --for=condition=Available deployment --all \
    --selector="app.kubernetes.io/instance=$1" --timeout="${TIMEOUT_SECONDS}s" >/dev/null
  log "$1 available"
}

operators_delete() {
  local i
  for ((i = ${#OPERATORS[@]} - 1; i >= 0; i--)); do
    log "deleting ${OPERATORS[i]}"
    kubectl kustomize --enable-helm "${ROOT}/platform/${OPERATORS[i]}" | kubectl delete --ignore-not-found -f - >/dev/null
  done
  log "operators deleted"
}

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

# Prints <load-balancer-ip>:<port> of the BPA's public TCPCLv4 Service.
bpa_tcpcl_address() {
  local ip port
  ip=$(k get service "$BPA_PUBLIC_SERVICE" --output=jsonpath='{.status.loadBalancer.ingress[0].ip}')
  port=$(k get service "$BPA_PUBLIC_SERVICE" \
    --output=jsonpath="{.spec.ports[?(@.name==\"${BPA_TCPCL_PORT}\")].port}")
  [[ -n $ip ]] || die "Service ${BPA_PUBLIC_SERVICE} has no load balancer IP"
  [[ -n $port ]] || die "Service ${BPA_PUBLIC_SERVICE} has no ${BPA_TCPCL_PORT} port"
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
