#!/usr/bin/env bash
#
# Copy each old CNPG database into the unified postgresql cluster, then compare
# exact row counts table by table. The old clusters are only read.
#
#   ./scripts/copy-to-unified-postgres.sh copy   [--only db,db]   dump, restore, verify
#   ./scripts/copy-to-unified-postgres.sh verify [--only db,db]   row counts only
#   ./scripts/copy-to-unified-postgres.sh list                    the mapping below
#
# pg_dump runs in the source pod and pg_restore in the target pod, both as the
# local postgres superuser over the pod's socket, so no passwords are involved.
# The dump streams through kubectl. pg_restore --clean makes a re-run replace the
# earlier copy, and --role makes every restored object owned by the service login.
# PG 16 sources restore into PG 18: pg_restore reads older dump formats.
#
# Expected pg_restore noise: "must be owner of extension" for vector/pg_trgm
# (CNPG created them; the dump's IF NOT EXISTS skips them). The row counts are the check.
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "-> $*" >&2; }

TARGET_NS=postgresql TARGET_CLUSTER=postgresql
# target-db  source-ns  source-cluster  source-db  owner
MAP="
registry            postgres            postgres                        registry            registry
registry_keycloak   postgres            postgres                        keycloak            registry_keycloak
discovery           postgres            discovery-db                    discovery           discovery
keycloak            keycloak            keycloak-postgres               keycloak            keycloak
knowledge_provider  knowledge-provider  knowledge-provider-db           knowledge_provider  knowledge_provider
temporal            knowledge-provider  knowledge-provider-temporal-db  temporal            temporal
temporal_visibility knowledge-provider  knowledge-provider-temporal-db  temporal_visibility temporal
langfuse            langfuse            langfuse-db                     langfuse            langfuse
"

# Exact count per base table, sorted: "schema.table count".
COUNT_SQL="select format('%s.%s %s', table_schema, table_name,
  (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', table_schema, table_name), false, true, '')))[1]::text)
from information_schema.tables
where table_type = 'BASE TABLE' and table_schema not in ('pg_catalog', 'information_schema')
order by 1"

action="${1:-}"; shift || true
only=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --only) only="${2:?--only needs db names}"; shift 2 ;;
    *) die "unknown option: $1" ;;
  esac
done
[[ "$action" =~ ^(copy|verify|list)$ ]] || { sed -n '3,9p' "$0" | cut -c3-; exit 1; }

primary() {
  local p
  p="$(kubectl -n "$1" get cluster "$2" -o jsonpath='{.status.currentPrimary}' 2>/dev/null)" || true
  [[ -n "$p" ]] || die "no primary for cluster $1/$2"
  printf '%s' "$p"
}
counts() { kubectl -n "$1" exec "$2" -c postgres -- psql -U postgres -d "$3" -XAtq -c "$COUNT_SQL"; }

selected() { [[ -z "$only" ]] || [[ ",$only," == *",$1,"* ]]; }

logs="$(mktemp -d)"
target=""
[[ "$action" == list ]] || target="$(primary "$TARGET_NS" "$TARGET_CLUSTER")"
failed=0

while read -r tdb sns scl sdb owner; do
  if [[ -z "$tdb" ]] || ! selected "$tdb"; then continue; fi
  if [[ "$action" == list ]]; then
    printf '%-20s <- %s/%s db %s (owner %s)\n' "$tdb" "$sns" "$scl" "$sdb" "$owner"; continue
  fi
  src="$(primary "$sns" "$scl")"

  if [[ "$action" == copy ]]; then
    info "$sns/$scl:$sdb -> $TARGET_NS/$TARGET_CLUSTER:$tdb (owner $owner)"
    set +e
    kubectl -n "$sns" exec "$src" -c postgres -- pg_dump -U postgres -Fc "$sdb" \
      | kubectl -n "$TARGET_NS" exec -i "$target" -c postgres -- \
          pg_restore -U postgres -d "$tdb" --clean --if-exists --no-owner --no-privileges --role="$owner" \
      2> "$logs/$tdb.log"
    status=("${PIPESTATUS[@]}")
    set -e
    [[ "${status[0]}" -eq 0 ]] || die "pg_dump of $sdb failed"
    if [[ "${status[1]}" -ne 0 ]]; then
      info "pg_restore reported $(grep -c 'error:' "$logs/$tdb.log" || true) error(s), log: $logs/$tdb.log"
      grep 'error:' "$logs/$tdb.log" | grep -v 'must be owner of extension' | head -5 >&2 || true
    fi
  fi

  counts "$sns" "$src" "$sdb" > "$logs/$tdb.old"
  counts "$TARGET_NS" "$target" "$tdb" > "$logs/$tdb.new"
  if diff "$logs/$tdb.old" "$logs/$tdb.new" > "$logs/$tdb.diff"; then
    echo "OK        $tdb ($(wc -l < "$logs/$tdb.new" | tr -d ' ') tables, row counts match)"
  else
    echo "MISMATCH  $tdb (old < > new):"; sed 's/^/    /' "$logs/$tdb.diff" | head -20
    failed=$((failed + 1))
  fi
done <<< "$MAP"

[[ "$action" == list ]] && exit 0
info "logs: $logs"
[[ "$failed" -eq 0 ]] || die "$failed database(s) differ; a live source keeps writing, so re-copy after stopping its writers"
