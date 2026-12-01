#!/usr/bin/env bash
# Application databases and credentials are separate from the CNPG Helm release.
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo 'Usage: provision-bv-rehearsal-db.sh KUBECONFIG [CONTEXT]' >&2
  exit 2
fi
kubeconfig="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
context=${2-bv-dev}
if [[ -z $context || $(kubectl --kubeconfig "$kubeconfig" config current-context) != "$context" ]]; then
  printf 'Select the requested context (%s) before provisioning the rehearsal database.\n' "$context" >&2
  exit 1
fi

cd "$(dirname "$0")/.."
namespace=bv-migration-db
cluster=oan-shared-postgres
kube=(kubectl --kubeconfig "$kubeconfig" --context "$context" --namespace "$namespace")

"${kube[@]}" wait --for=condition=Ready "cluster.postgresql.cnpg.io/$cluster" --timeout=180s

primary=$("${kube[@]}" get "cluster.postgresql.cnpg.io/$cluster" -o 'jsonpath={.status.currentPrimary}')
if [[ -z $primary ]]; then
  echo 'CloudNativePG has no primary for the explicitly selected rehearsal cluster.' >&2
  exit 1
fi

# The operator reconciles the password from the existing basic-auth Secret.
# The shell and psql never fetch or pass the password.
"${kube[@]}" apply --server-side --field-manager=bv-rehearsal-provisioner \
  -f config/migration/database-roles.yaml

psql=("${kube[@]}" exec "$primary" -c postgres -- psql --no-password -X -U postgres -d postgres -v ON_ERROR_STOP=1)
role_count="SELECT count(*) FROM pg_authid
  WHERE rolname IN ('knowledge_provider', 'temporal')
    AND rolcanlogin AND NOT (rolsuper OR rolcreatedb OR rolcreaterole)
    AND rolpassword IS NOT NULL"
for ((attempt=0; attempt<30; attempt++)); do
  if [[ $("${psql[@]}" -Atc "$role_count") == 2 ]]; then
    "${kube[@]}" exec -i "$primary" -c postgres -- \
      psql --no-password -X -U postgres -d postgres -v ON_ERROR_STOP=1 \
      < config/migration/database-grants.sql
    exit 0
  fi
  sleep 2
done

echo 'The required role logins are not ready. Verify the rehearsal Secrets and DatabaseRoles.' >&2
exit 1
