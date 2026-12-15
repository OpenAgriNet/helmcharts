#!/usr/bin/env bash
#
# Resolve this network's registry keyId after seeding, and put it where the
# adapters read it. keyId (an osid) is assigned by the registry only when
# registry-seed writes the adapter's public key, so it cannot exist until then.
#
#   ./scripts/resolve-key-ids.sh -e dev
#   ./scripts/resolve-key-ids.sh -e dev --dry-run
#
# MUST RUN AFTER OPENBAO IS INITIALISED. The keyIds are pushed to OpenBao, and
# the push needs an operator token, which comes from OpenBao's Kubernetes auth --
# nothing to export: secrets.sh mints a short-lived one from the openbao-operator
# ServiceAccount. That auth role only exists once `secrets.sh setup` has run, so
# this checks OpenBao is initialised up front and fails clearly if it is not.
#
# This is a thin wrapper: the work lives in `secrets.sh key-ids`, the one place
# that knows the secrets-file layout, how an OpenBao entry is named, and how to
# log in. deploy.sh already runs it as its last step; this is the same thing by
# the name used in the runbooks. Every flag is passed straight through.
set -euo pipefail

cd "$(dirname "$0")/.."

die() { echo "ERROR: $*" >&2; exit 1; }

# Help needs no cluster: show secrets.sh key-ids' own help and stop.
case "${1:-}" in -h|--help) exec ./scripts/secrets.sh key-ids --help ;; esac

bao_ns="${OPENBAO_NAMESPACE:-openbao}"
bao_pod="${OPENBAO_POD:-openbao-0}"

command -v kubectl >/dev/null || die "kubectl is not on PATH"

# OpenBao initialised? Ask the pod directly. `bao status` exits 2 when sealed and
# 0 when unsealed, so read the field rather than trust the exit code.
initialized="$(kubectl -n "$bao_ns" exec "$bao_pod" -c openbao -- \
                 bao status -format=json 2>/dev/null | yq -p=json '.initialized' 2>/dev/null || true)"
[[ "$initialized" == "true" ]] || die "OpenBao is not initialised yet (pod $bao_ns/$bao_pod).
  Run setup first:  ./scripts/secrets.sh setup -e <env>  (deploy.sh does this before seeding)."

exec ./scripts/secrets.sh key-ids "$@"
