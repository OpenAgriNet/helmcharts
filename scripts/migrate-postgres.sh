#!/usr/bin/env bash
# Run from an operator host with PostgreSQL 18 client tools and libpq services.
# Source connection and password material stay in libpq-managed files.
set -euo pipefail
umask 077

usage() {
  echo 'Usage: migrate-postgres.sh dump SERVICE DATABASE NEW_ARCHIVE' >&2
  echo '       migrate-postgres.sh restore SERVICE DATABASE OWNER ARCHIVE --confirm-empty-rehearsal-target' >&2
  exit 2
}

[[ $# -ge 4 ]] || usage
mode=$1
service=$2
database=$3
[[ $service =~ ^[a-zA-Z0-9_-]+$ && $database =~ ^[a-zA-Z0-9_]+$ ]] || usage
export PGSERVICE="$service"
export PGDATABASE="$database"
export PGCONNECT_TIMEOUT=10
unset PGOPTIONS
# Connection fields in pg_service.conf take precedence over environment values.
# Always supply the database explicitly and verify the connected identity.
connected_database=$(psql -XAtw -d "$database" -v ON_ERROR_STOP=1 -c 'SELECT current_database()')
[[ $connected_database == "$database" ]] || {
  echo 'Connected database differs from the requested database.' >&2
  exit 1
}

case "$mode" in
  dump)
    [[ $# -eq 4 ]] || usage
    archive=$4
    # noclobber and a single redirect make reserving the archive atomic.
    (
      set -o noclobber
      pg_dump -w -d "$database" --format=custom --no-owner --no-privileges > "$archive"
    )
    pg_restore --list "$archive" >/dev/null
    echo 'Archive created. A failed dump can leave an incomplete archive at the requested path.'
    ;;
  restore)
    [[ $# -eq 6 && $6 == --confirm-empty-rehearsal-target ]] || usage
    owner=$4
    archive=$5
    [[ $owner =~ ^[a-zA-Z0-9_]+$ && -f $archive ]] || usage
    identity=$(psql -XAtw -d "$database" -v ON_ERROR_STOP=1 -c \
      "SELECT current_user || ':' || pg_get_userbyid(datdba) || ':' || pg_is_in_recovery()
       FROM pg_database WHERE datname = current_database()")
    [[ $identity == "$owner:$owner:false" ]] || {
      echo 'Use the expected database owner against the writable rehearsal target.' >&2
      exit 1
    }
    has_objects=$(psql -XAtw -d "$database" -v ON_ERROR_STOP=1 \
      -c "SELECT EXISTS (
      SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
      WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
        AND n.nspname NOT LIKE 'pg_toast%'
        AND n.nspname NOT LIKE 'pg_temp%'
        AND c.relkind IN ('r', 'p', 'm', 'S', 'v', 'f')
        AND NOT EXISTS (SELECT 1 FROM pg_depend d
          WHERE d.classid='pg_class'::regclass AND d.objid=c.oid AND d.deptype='e')
      UNION ALL
      SELECT 1 FROM pg_namespace n
      WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'public')
        AND n.nspname NOT LIKE 'pg_toast%' AND n.nspname NOT LIKE 'pg_temp%'
        AND NOT EXISTS (SELECT 1 FROM pg_depend d
          WHERE d.classid='pg_namespace'::regclass AND d.objid=n.oid AND d.deptype='e')
      )")
    [[ $has_objects == f ]] || {
      echo 'The target already has application objects. Use a fresh database.' >&2
      exit 1
    }
    toc=$(mktemp)
    trap 'rm -f "$toc"' EXIT
    # Keep extension creation and extension ownership with the target
    # administrator. The operator must pre-create and compare extensions.
    pg_restore --list "$archive" | awk '!/^[0-9]+; [0-9]+ [0-9]+ (EXTENSION |COMMENT - EXTENSION )/' > "$toc"
    pg_restore -w -d "$database" --use-list="$toc" --single-transaction \
      --exit-on-error --no-owner --no-privileges "$archive"
    echo 'Restore committed. Verify row counts, extensions, indexes and representative application reads.'
    ;;
  *) usage ;;
esac
