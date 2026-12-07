#!/usr/bin/env bash
# Entry point for the Hardy dev stack: post-deploy setup, checks, and teardown of the services, plus the day-to-day commands (see ../README.md).
set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "${SCRIPTS_DIR}/lib/common.sh"
for service_file in "${SCRIPTS_DIR}"/services/*.sh; do
  # shellcheck disable=SC1090
  . "$service_file"
done
# shellcheck source=commands/dev.sh
. "${SCRIPTS_DIR}/commands/dev.sh"

SERVICES=(vault rustfs postgres mimir loki tempo grafana otel_collector hardy)

usage() {
  cat <<EOF
Usage: $(basename "$0") <setup|check|teardown> [service...]
       $(basename "$0") <command> [args...]

  setup     Configure the deployed stack: initialize and unseal Vault, store the
            application secrets, create the PKI, create the bucket, wait for the
            observability stack, and wait for the BPA certificate and the Hardy
            BPA.
  check     Verify every service and report all failures. The Hardy telemetry
            checks need the BPA to have run for at least a minute.
  teardown  Reset the stack to its freshly deployed state: stop the BPA, wipe
            Vault and its PKI, delete the bucket, empty the database, and delete stored
            metrics, logs, and traces. The deployed stack stays in place.

Services: ${SERVICES[*]} (default: all, ordered by their dependencies)

Commands:
$(dev_usage)

Environment: NAMESPACE (default: default), TIMEOUT_SECONDS (default: 180),
             OVERLAY (default: overlays/dev-fullstack), ECHO_EID (default: ipn:1.7)
EOF
}

# --- Phases: the dependency order between services ----------------------------

# Hardy starts last: it needs its Secrets from Vault, its storage, and a Collector to export to.
setup_all() {
  run_parallel vault_setup rustfs_setup postgres_setup \
    mimir_setup loki_setup tempo_setup grafana_setup otel_collector_setup
  hardy_setup
}

check_all() {
  run_parallel vault_check rustfs_check postgres_check \
    mimir_check loki_check tempo_check grafana_check otel_collector_check hardy_check
}

# Hardy stops first so nothing writes while its dependencies are wiped.
teardown_all() {
  hardy_teardown
  run_parallel vault_teardown rustfs_teardown postgres_teardown \
    mimir_teardown loki_teardown tempo_teardown
}

# --- Preconditions ------------------------------------------------------------

require_tools() {
  local tool
  for tool in kubectl jq openssl; do
    command -v "$tool" >/dev/null || die "${tool} is required"
  done
  k get namespace "$NAMESPACE" >/dev/null || die "cannot reach namespace ${NAMESPACE} in the current cluster"
}

require_secrets() {
  local file
  for file in .env.s3.secret .env.postgres.secret keys.jwks; do
    [[ -s ${SECRETS_DIR}/${file} ]] || die "missing ${SECRETS_DIR}/${file} (see README step 0)"
  done
}

# --- Entry point --------------------------------------------------------------

# Runs the action for the named services only, in parallel.
run_services() {
  local action=$1 service
  shift
  local -a functions=()
  for service in "$@"; do
    [[ " ${SERVICES[*]} " == *" ${service} "* ]] || die "unknown service: ${service}"
    functions+=("${service}_${action}")
  done
  run_parallel "${functions[@]}"
}

main() {
  local action=${1:-}
  case $action in
    setup | check | teardown) shift ;;
    -h | --help | help) usage; exit 0 ;;
    *)
      if [[ -n $action ]] && is_dev_command "$action"; then
        shift
        require_tools
        "cmd_${action}" "$@"
        return
      fi
      usage >&2
      exit 2
      ;;
  esac

  require_tools
  require_secrets
  log "${action} on context $(kubectl config current-context), namespace ${NAMESPACE}"

  if (($# == 0)); then
    "${action}_all"
  else
    run_services "$action" "$@"
  fi
  log "${action} complete"
}

main "$@"
