# Shared helpers for the post-deploy scripts. Sourced by main.sh; not executable on its own.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SECRETS_DIR="${ROOT}/.secrets"
NAMESPACE="${NAMESPACE:-default}"
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-180}"

if [[ -t 1 ]]; then
  C_RESET=$'\e[0m' C_DIM=$'\e[2m' C_RED=$'\e[31m' C_GREEN=$'\e[32m' C_YELLOW=$'\e[33m'
else
  C_RESET='' C_DIM='' C_RED='' C_GREEN='' C_YELLOW=''
fi

# --- Logging ------------------------------------------------------------------

log()  { printf '%s%s%s %s\n' "$C_DIM" "$(date +%T)" "$C_RESET" "$*"; }
warn() { printf '%s%s%s %s%s%s\n' "$C_DIM" "$(date +%T)" "$C_RESET" "$C_YELLOW" "$*" "$C_RESET"; }
err()  { printf '%s%s%s %s%s%s\n' "$C_DIM" "$(date +%T)" "$C_RESET" "$C_RED" "$*" "$C_RESET" >&2; }
die()  { err "$*"; exit 1; }

# --- Parallelism --------------------------------------------------------------

# Prefixes every line read from stdin with a label.
prefix() {
  local line
  while IFS= read -r line; do
    printf '[%s] %s\n' "$1" "$line"
  done
}

# Runs each named function in the background, labelling its output with the function name, and waits for all of them. Fails if any of them failed. Calls may nest. Never call it from a condition (`if`, `&&`, `||`): Bash then ignores `set -e` inside the jobs, and a failing step would not stop its job.
run_parallel() {
  local -a pids=() names=()
  local fn i failed=0
  for fn in "$@"; do
    ( "$fn" 2>&1 | prefix "$fn" ) &
    pids+=("$!")
    names+=("$fn")
  done
  for i in "${!pids[@]}"; do
    if ! wait "${pids[i]}"; then
      err "${names[i]} failed"
      failed=1
    fi
  done
  return "$failed"
}

# --- Checks -------------------------------------------------------------------

# Runs one assertion and prints its outcome without aborting; on failure, the command's output is shown indented below it. Callers declare `local CHECK_FAILED=0` and return it once all their checks have run.
check() {
  local description=$1 output
  shift
  if output=$("$@" 2>&1); then
    printf '%s✔%s %s\n' "$C_GREEN" "$C_RESET" "$description"
  else
    printf '%s✘%s %s\n' "$C_RED" "$C_RESET" "$description"
    if [[ -n $output ]]; then
      printf '%s\n' "$output" | sed 's/^/    /'
    fi
    CHECK_FAILED=1
  fi
}

# --- Kubernetes ---------------------------------------------------------------

k() { kubectl --namespace "$NAMESPACE" "$@"; }

# Retries a command every 2 seconds until it succeeds or TIMEOUT_SECONDS elapse.
retry() {
  local deadline=$((SECONDS + TIMEOUT_SECONDS))
  until "$@" >/dev/null 2>&1; do
    if ((SECONDS >= deadline)); then
      return 1
    fi
    sleep 2
  done
}

pods_exist()  { [[ -n $(k get pod --selector="$1" --output=name) ]]; }
pods_absent() { [[ -z $(k get pod --selector="$1" --output=name) ]]; }

# Succeeds when at least one Pod matches the selector and every matching Pod is Ready.
pods_ready() {
  local statuses
  statuses=$(k get pod --selector="$1" \
    --output=jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}')
  [[ -n $statuses && $statuses != *False* ]]
}

# Succeeds when at least one Pod matches the selector and none of its containers ever restarted.
pods_never_restarted() {
  local counts
  counts=$(k get pod --selector="$1" \
    --output=jsonpath='{.items[*].status.containerStatuses[*].restartCount}')
  [[ -n $counts && -z ${counts//[0 ]/} ]]
}

# Succeeds when the resource reports the given condition (default Ready) as True.
condition_true() {
  [[ $(k get "$1" --output=jsonpath="{.status.conditions[?(@.type==\"${2:-Ready}\")].status}") == True ]]
}

# Waits until Pods matching the selector exist and are all Ready.
wait_pods_ready() {
  retry pods_exist "$1" || die "no Pod matches $1 after ${TIMEOUT_SECONDS}s"
  k wait --for=condition=Ready pod --selector="$1" --timeout="${TIMEOUT_SECONDS}s" >/dev/null
}

# GETs an HTTP path from a Service port through the API server proxy, so no Pod or port-forward is needed: svc_get <service> <port> <path?query>.
svc_get() {
  k get --raw "/api/v1/namespaces/${NAMESPACE}/services/http:$1:$2/proxy/${3#/}"
}

# Percent-encodes a string for use in a URL query.
uri_encode() {
  jq --raw-output --null-input --arg value "$1" '$value | @uri'
}

# Deletes the volume of a single-replica StatefulSet: scales it to zero, deletes the PVC, and scales it back up with an empty volume.
reset_statefulset_volume() {
  local statefulset=$1 pvc=$2
  k scale statefulset "$statefulset" --replicas=0 >/dev/null
  k wait --for=delete "pod/${statefulset}-0" --timeout="${TIMEOUT_SECONDS}s" >/dev/null 2>&1 || true
  k delete pvc "$pvc" --ignore-not-found --timeout="${TIMEOUT_SECONDS}s" >/dev/null
  k scale statefulset "$statefulset" --replicas=1 >/dev/null
}

# --- Secrets ------------------------------------------------------------------

# Sources and exports a .secrets/.env.* file into the current (sub)shell.
load_env() {
  set -a
  # shellcheck disable=SC1090
  . "${SECRETS_DIR}/$1"
  set +a
}
