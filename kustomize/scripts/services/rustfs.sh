# RustFS: the S3 bucket that holds bundle payloads.

RUSTFS_SELECTOR=app.kubernetes.io/instance=rustfs
RUSTFS_ENDPOINT=http://rustfs-svc:9000
RUSTFS_BUCKET=hardy-bpa

# --- Setup --------------------------------------------------------------------

rustfs_setup() {
  log "waiting for RustFS"
  wait_pods_ready "$RUSTFS_SELECTOR"

  log "ensuring bucket ${RUSTFS_BUCKET}"
  rustfs_aws_sh '
    if aws s3api head-bucket --bucket "$1" 2>/dev/null; then
      echo "bucket $1 already exists"
    else
      aws s3 mb "s3://$1"
    fi' "$RUSTFS_BUCKET"
}

# --- Check --------------------------------------------------------------------

rustfs_check() {
  local CHECK_FAILED=0
  check "RustFS Pod ready" pods_ready "$RUSTFS_SELECTOR"
  check "bucket ${RUSTFS_BUCKET} exists" \
    rustfs_aws_sh 'aws s3api head-bucket --bucket "$1"' "$RUSTFS_BUCKET"
  return "$CHECK_FAILED"
}

# --- Teardown -----------------------------------------------------------------

# Deletes the bucket and every bundle in it.
rustfs_teardown() {
  log "deleting bucket ${RUSTFS_BUCKET}"
  rustfs_aws_sh '
    if aws s3api head-bucket --bucket "$1" 2>/dev/null; then
      aws s3 rb --force "s3://$1" >/dev/null && echo "bucket $1 deleted"
    else
      echo "bucket $1 already absent"
    fi' "$RUSTFS_BUCKET"
}

# --- Helpers ------------------------------------------------------------------

# Runs a shell snippet in a throwaway AWS CLI Pod configured for RustFS; extra arguments become $1, $2, ... The credentials travel on stdin, never on a command line or in the Pod spec.
rustfs_aws_sh() {
  local script=$1
  shift
  load_env .env.s3.secret
  printf '%s\n%s\n' "$S3_ACCESS_KEY" "$S3_SECRET_KEY" |
    k run "aws-cli-$$-${RANDOM}" --rm --stdin --quiet --restart=Never --image=amazon/aws-cli \
      --env=AWS_ENDPOINT_URL="$RUSTFS_ENDPOINT" --env=AWS_DEFAULT_REGION=us-east-1 \
      --command -- sh -c "read -r AWS_ACCESS_KEY_ID && read -r AWS_SECRET_ACCESS_KEY &&
        export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY && ${script}" sh "$@"
}
