#!/usr/bin/env bash
# Post-deploy setup for the Hardy dev stack: run after overlays/dev-fullstack is applied (see ../README.md).
set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "${SCRIPTS_DIR}/lib/common.sh"
for service_file in "${SCRIPTS_DIR}"/services/*.sh; do
  # shellcheck disable=SC1090
  . "$service_file"
done

SERVICES=(vault rustfs postgres hardy)

usage() {
  cat <<EOF
Usage: $(basename "$0") <setup|check|teardown> [service...]

  setup     Configure the deployed stack: initialize and unseal Vault, store the
            application secrets, create the bucket, and wait for the Hardy BPA.
  check     Verify every service and report all failures.
  teardown  Reset what setup did: stop the BPA, wipe Vault, delete the bucket,
            and empty the database. The deployed stack stays in place.

Services: ${SERVICES[*]} (default: all, ordered by their dependencies)

Environment: NAMESPACE (default: default), TIMEOUT_SECONDS (default: 180)
EOF
}

# --- Phases: the dependency order between services ----------------------------

setup_all() {
  run_parallel vault_setup rustfs_setup postgres_setup
  hardy_setup
}

check_all() {
  run_parallel vault_check rustfs_check postgres_check hardy_check
}

teardown_all() {
  hardy_teardown
  run_parallel vault_teardown rustfs_teardown postgres_teardown
}

# --- Preconditions ------------------------------------------------------------

require_tools() {
  local tool
  for tool in kubectl jq; do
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
    *) usage >&2; exit 2 ;;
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
