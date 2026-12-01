#!/usr/bin/env bash
# Render or install one named release from the local fresh-cluster profile.
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
Usage:
  deploy-bv-rehearsal.sh render RELEASE [VALUES]
  deploy-bv-rehearsal.sh apply RELEASE VALUES KUBECONFIG CONTEXT

Use - for VALUES to use the checked-in public values. Supply an explicit
kubeconfig and context for apply. Only put non-secret settings in VALUES.
USAGE
  exit 2
}

[[ $# -ge 2 ]] || usage
mode=$1
requested=$2
values_file=${3:--}
case "$mode" in
  render) [[ $# -le 3 ]] || usage ;;
  apply) [[ $# == 5 ]] || usage ;;
  *) usage ;;
esac
[[ "$requested" =~ ^[a-z][a-z0-9-]*$ ]] || usage

# Canonicalize caller-supplied paths before entering the repository.
if [[ "$values_file" != - ]]; then
  values_file="$(cd "$(dirname "$values_file")" && pwd)/$(basename "$values_file")"
  [[ -f "$values_file" ]] || { printf 'Values file not found: %s\n' "$values_file" >&2; exit 1; }
fi
if [[ "$mode" == apply ]]; then
  kubeconfig="$(cd "$(dirname "$4")" && pwd)/$(basename "$4")"
  context=$5
  [[ -f "$kubeconfig" && -n "$context" ]] || usage
  if [[ "$context" == bv-dev || $(kubectl --kubeconfig "$kubeconfig" config current-context) != "$context" ]]; then
    echo 'Select the dedicated new cluster context in the rehearsal kubeconfig.' >&2
    exit 1
  fi
fi

cd "$(dirname "$0")/.."

if [[ "$requested" == namespaces ]]; then
  [[ "$values_file" == - ]] || usage
  if [[ "$mode" == render ]]; then
    cat manifests/bv-rehearsal-namespaces.yaml
  else
    kubectl --kubeconfig "$kubeconfig" --context "$context" apply -f manifests/bv-rehearsal-namespaces.yaml
  fi
  exit 0
fi
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
chart_args=()

if [[ "$requested" == argocd ]]; then
  release=argocd
  namespace=argocd
  chart=charts/argocd
  expected_version=10.20.0
  child_values=config/migration/fresh-cluster-argocd.values.yaml
else
  profile=(-f config/migration/fresh-cluster.example.yaml -f config/migration/workloads.example.yaml)
  if [[ "$values_file" != - ]]; then profile+=(-f "$values_file"); fi
  helm template bv-local config/migration "${profile[@]}" \
    --set-string "localRelease=$requested" --set "applications.$requested.enabled=true" > "$scratch/plan"
  release=$(yq -er '.release' "$scratch/plan")
  namespace=$(yq -er '.namespace' "$scratch/plan")
  child_values="$scratch/values"
  yq -e '.values' "$scratch/plan" > "$child_values"
  chart=$(yq -r '.path // ""' "$scratch/plan")
  expected_version=$(yq -r '.version // ""' "$scratch/plan")
  if [[ -z "$chart" ]]; then
    chart=$(yq -er '.chart' "$scratch/plan")
    chart_args=(--repo "$(yq -er '.repository' "$scratch/plan")" --version "$expected_version")
    expected_version=
  fi
fi

case "$namespace" in
  argocd|cnpg-system|external-secrets|bv-migration-*) ;;
  *) printf 'Release targets a namespace outside the rehearsal: %s\n' "$namespace" >&2; exit 1 ;;
esac
if [[ -n "$expected_version" ]]; then
  if [[ $(helm show chart "$chart" | yq -er '.version') != "$expected_version" ]]; then
    printf 'Expected chart version %s at %s. Verify the pinned DHI copy.\n' "$expected_version" "$chart" >&2
    exit 1
  fi
elif [[ -d "$chart" ]]; then
  helm dependency build "$chart" >&2
fi

chart_args+=(-n "$namespace" -f "$child_values")
if [[ "$requested" == argocd && "$values_file" != - ]]; then chart_args+=(-f "$values_file"); fi
if [[ "$mode" == render ]]; then
  helm template "$release" "$chart" "${chart_args[@]}" --include-crds
else
  helm upgrade --install "$release" "$chart" "${chart_args[@]}" \
    --kubeconfig "$kubeconfig" --kube-context "$context" --create-namespace --wait --wait-for-jobs --timeout 15m
fi
