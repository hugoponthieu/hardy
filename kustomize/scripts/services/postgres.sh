# PostgreSQL: bundle metadata. The chart creates the user and database, so setup only waits for the server.

POSTGRES_SELECTOR=app.kubernetes.io/instance=postgres
POSTGRES_POD=postgres-postgresql-0
POSTGRES_DATABASE=hardy-bpa

# --- Setup --------------------------------------------------------------------

postgres_setup() {
  log "waiting for PostgreSQL"
  wait_pods_ready "$POSTGRES_SELECTOR"
  postgres_psql --command='SELECT 1' >/dev/null
  log "PostgreSQL accepts the application credentials"
}

# --- Check --------------------------------------------------------------------

postgres_check() {
  local CHECK_FAILED=0
  load_env .env.postgres.secret
  check "PostgreSQL Pod ready" pods_ready "$POSTGRES_SELECTOR"
  # The container user has no passwd entry, so pg_isready needs an explicit user to make an attempt.
  check "PostgreSQL accepts connections" k exec "$POSTGRES_POD" -- \
    pg_isready --host=localhost --username="$POSTGRES_USERNAME" --dbname="$POSTGRES_DATABASE"
  check "database ${POSTGRES_DATABASE} reachable with application credentials" \
    postgres_psql --command='SELECT 1'
  return "$CHECK_FAILED"
}

# --- Teardown -----------------------------------------------------------------

# Drops every object the application user owns (the BPA tables and its migration history), keeping the user and the database.
postgres_teardown() {
  log "dropping the BPA tables in ${POSTGRES_DATABASE}"
  postgres_psql --command='DROP OWNED BY CURRENT_USER' >/dev/null
  log "database ${POSTGRES_DATABASE} emptied"
}

# --- Helpers ------------------------------------------------------------------

# Runs psql in the PostgreSQL Pod as the application user. The password travels on stdin, never on a command line.
postgres_psql() {
  load_env .env.postgres.secret
  printf '%s\n' "$POSTGRES_PASSWORD" |
    k exec --stdin "$POSTGRES_POD" -- \
      sh -c 'read -r PGPASSWORD && export PGPASSWORD && exec psql "$@"' psql \
      --no-psqlrc --quiet --set=ON_ERROR_STOP=1 \
      --host=localhost --username="$POSTGRES_USERNAME" --dbname="$POSTGRES_DATABASE" "$@"
}
