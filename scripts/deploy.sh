#!/usr/bin/env bash
#
# Bring an environment up through Argo CD, and do the steps Argo CD cannot.
#
#   ./scripts/deploy.sh -e dev              # everything below, in order
#   ./scripts/deploy.sh -e dev --skip-seed  # stop after pushing secrets
#   ./scripts/deploy.sh -e dev --dry-run    # show the Applications, touch nothing
#
#   1. checks    the kubectl context (confirmed), Argo CD, cert-manager and CNPG CRDs
#   2. apply     render config/ with config/<env>/argocd.yaml and apply one Argo CD
#                Application per service; drop the ones no longer rendered
#   3. openbao   secrets.sh setup: unseal key, init, configure (skipped once done)
#   4. secrets   no file: generate it (empty store) or pull it (store has values);
#                then push whatever changed
#   4b. converge wait for every ExternalSecret and Reflector mirror, re-reconcile
#                this environment's CNPG roles/databases, restart its pods stuck on
#                a mirrored Secret they reference; anything still failing is
#                listed at the end and the run exits 1
#   5. seed      wait for registry-seed, then secrets.sh key-ids (keyId, push, restart)
#
# config/<env>/ is local (gitignored), so it reaches the cluster only through
# this script: re-run it after changing it. Safe to re-run: every step checks
# before it acts. Chart changes still deploy by merge, at argocd.targetRevision.
#
# Options: -y (no confirmation)  --skip-secrets  --skip-seed  --timeout SECONDS
set -euo pipefail

cd "$(dirname "$0")/.."

die() { echo "ERROR: $*" >&2; exit 1; }
info() { echo; echo "==> $*"; }
usage() { sed -n '3,22p' "$0" | cut -c3-; exit "${1:-0}"; }

environment="" assume_yes=false dry_run=false skip_secrets=false skip_seed=false timeout=1800
while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes) assume_yes=true; shift ;;
    --dry-run) dry_run=true; shift ;;
    --skip-secrets) skip_secrets=true; shift ;;
    --skip-seed) skip_seed=true; shift ;;
    --timeout) timeout="${2:?--timeout needs seconds}"; shift 2 ;;
    -e|--env) environment="${2:?-e needs an environment}"; shift 2 ;;
    -h|--help) usage ;;
    -*) die "unknown option: $1" ;;
    *) die "unexpected argument '$1'; pass the environment with -e ENV (e.g. -e dev)" ;;
  esac
done
[[ -n "$environment" ]] || usage 1
settings="config/$environment/argocd.yaml"
[[ -f "$settings" ]] || die "no $settings (copy config/example to config/$environment)"
for cmd in kubectl yq helm; do command -v "$cmd" >/dev/null || die "$cmd is not on PATH"; done
secrets() { ./scripts/secrets.sh "$@" -e "$environment"; }
# Not `// true`: yq's // treats false as missing, so every service read as on.
app_on() { [[ "$(A="$1" yq '.applications[strenv(A)] == false' "$settings")" != true ]]; }

# What converge could not put right; printed at the end, and the run exits 1.
unresolved=()
note_unresolved() { echo "WARNING: $*"; unresolved+=("$*"); }

# Bring everything that reads an External Secrets Secret back in step once the
# Secrets exist. Argo CD applies a service as soon as its Application exists, but
# its Secret arrives later (secrets.sh push -> ESO sync -> Reflector mirror), and
# some of what read it first never retries: CNPG reads a role password once, and
# pods sit in growing back-off. Waits for every ExternalSecret and Reflector
# mirror, re-reconciles CNPG roles/databases, and restarts stuck pods of this
# environment's Applications that reference a mirrored Secret. Acts only on what
# is failing: on a converged cluster it changes nothing.
# An annotation change is a spec-less update CNPG reconciles on and Argo CD does
# not track, so it causes no drift.
# The items of a `kubectl get -A -o json` list that this environment's
# Applications deployed: Helm's instance label is one of their releases in that
# namespace, or Argo CD's tracking annotation names one of them.
owned_items() {
  # shellcheck disable=SC2016 # $owned, $apps, $key, $app are yq variables
  OWNED="$(xargs <<<"$app_releases")" APPS="$app_names" yq -p json -o json '
    (strenv(OWNED) | split(" ")) as $owned
    | (strenv(APPS) | split(" ")) as $apps
    | [.items[]
       | (.metadata.labels["app.kubernetes.io/instance"] // "") as $rel
       | (.metadata.namespace + "/" + $rel) as $key
       | ((.metadata.annotations["argocd.argoproj.io/tracking-id"] // "") | split(":") | .[0]) as $app
       | select(($rel != "" and ($owned | any_c(. == $key))) or ($app != "" and ($apps | any_c(. == $app))))]'
}
nudge() { kubectl -n "$1" annotate "$2" "$3" "oan.in/reconcile-nudge=$(date +%s)" --overwrite >/dev/null; }
converge() {
  local budget="${1:-180}" deadline
  kubectl get crd externalsecrets.external-secrets.io >/dev/null 2>&1 \
    || { echo "External Secrets is not installed; nothing to converge"; return 0; }

  info "waiting for ExternalSecrets to be Ready (up to ${budget}s)"
  kubectl wait externalsecret --all -A --for=condition=Ready --timeout="${budget}s" >/dev/null 2>&1 \
    || note_unresolved "not every ExternalSecret is Ready: kubectl get externalsecret -A"

  # "secret ns1,ns2" per ExternalSecret that Reflector mirrors; each namespace is
  # anchored (^name$), and anything that is not a plain name is skipped.
  local mirrors existing consumers="" missing="" affected=""
  # shellcheck disable=SC2016 # $ns is a yq variable
  mirrors="$(kubectl get externalsecret -A -o json | yq -p json '.items[]
    | (.spec.target.template.metadata.annotations["reflector.v1.k8s.emberstack.com/reflection-auto-namespaces"] // "") as $ns
    | select($ns != "")
    | (.spec.target.name // .metadata.name) + " " + $ns')"
  existing=" $(kubectl get ns -o jsonpath='{.items[*].metadata.name}') "

  info "waiting for Reflector mirrors"
  deadline=$((SECONDS + budget))
  while read -r secret targets; do
    [[ -n "${secret:-}" ]] || continue
    for ns in $(echo "$targets" | tr ',' ' '); do
      ns="${ns#^}"; ns="${ns%\$}"
      [[ "$ns" =~ ^[a-z0-9-]+$ ]] || continue
      [[ "$existing" == *" $ns "* ]] || continue
      [[ " $consumers " == *" $ns "* ]] || consumers="$consumers $ns"
      affected="$affected $ns/$secret"
      until kubectl -n "$ns" get secret "$secret" >/dev/null 2>&1; do
        (( SECONDS < deadline )) || { missing="$missing $ns/$secret"; continue 2; }
        sleep 2
      done
    done
  done <<<"$mirrors"
  if [[ -n "$missing" ]]; then
    note_unresolved "not mirrored after ${budget}s:$missing (kubectl -n reflector logs deploy/reflector)"
  else
    echo "every mirror is in place"
  fi

  if kubectl get crd clusters.postgresql.cnpg.io >/dev/null 2>&1; then
    info "CloudNativePG roles and databases"
    # Only this environment's Clusters and Databases: another environment's are
    # neither nudged nor counted.
    failed_roles() {
      kubectl get cluster -A -o json | owned_items | yq -p json '.[]
        | select(.status.managedRolesStatus.cannotReconcile != null)
        | .metadata.namespace + "/" + .metadata.name'
    }
    local clusters
    clusters="$(failed_roles)"
    for c in $clusters; do
      echo "roles could not reconcile on $c: re-reconciling"
      nudge "${c%/*}" cluster "${c#*/}"
    done
    if [[ -n "$clusters" ]]; then
      deadline=$((SECONDS + budget))
      while [[ -n "$(failed_roles)" ]] && (( SECONDS < deadline )); do sleep 3; done
      [[ -z "$(failed_roles)" ]] \
        || note_unresolved "CNPG roles still failing on $(failed_roles | xargs): kubectl -n <ns> get cluster <name> -o yaml"
    fi
    [[ -z "$clusters" ]] && echo "every role reconciled"
    if kubectl get crd databases.postgresql.cnpg.io >/dev/null 2>&1; then
      unapplied() { kubectl get database -A -o json | owned_items | yq -p json '.[] | select(.status.applied != true) | .metadata.namespace + "/" + .metadata.name'; }
      local dbs
      dbs="$(unapplied)"
      for d in $dbs; do
        echo "database $d not applied: re-reconciling"
        nudge "${d%/*}" database "${d#*/}"
      done
      if [[ -n "$dbs" ]]; then
        deadline=$((SECONDS + budget))
        while [[ -n "$(unapplied)" ]] && (( SECONDS < deadline )); do sleep 3; done
        [[ -z "$(unapplied)" ]] \
          || note_unresolved "CNPG databases not applied: $(unapplied | xargs) (kubectl -n <ns> get database <name> -o yaml)"
      fi
    fi
  fi

  # Delete pods stuck on a mirrored Secret so their controller recreates them
  # without the back-off. Only pods that reference that Secret (env, envFrom,
  # volume, imagePullSecrets) and belong to one of this environment's releases;
  # any other stuck pod that references it is reported, not touched. Job pods
  # are left alone (a Job counts a deletion as a failure).
  info "restarting pods stuck on a mirrored Secret"
  local stuck_total=0 stuck secrets releases
  for ns in $consumers; do
    secrets="$(tr ' ' '\n' <<<"$affected" | sed -n "s|^$ns/||p" | xargs)"
    releases="$(sed -n "s|^$ns/||p" <<<"$app_releases" | xargs)"
    # shellcheck disable=SC2016 # $p, $refs, $why, ... are yq variables
    stuck="$(kubectl get pods -n "$ns" -o json | SECRETS="$secrets" RELEASES="$releases" yq -p json '
      (strenv(SECRETS) | split(" ")) as $secrets
      | (strenv(RELEASES) | split(" ")) as $releases
      | .items[]
      | select(.metadata.ownerReferences != null and .metadata.ownerReferences[0].kind != "Job")
      | . as $p
      | (($p.spec.initContainers // []) + ($p.spec.containers // [])) as $c
      | ([($p.spec.volumes // [])[] | .secret.secretName // ""]
         + [($p.spec.volumes // [])[] | (.projected.sources // [])[] | .secret.name // ""]
         + [$c[] | (.env // [])[] | .valueFrom.secretKeyRef.name // ""]
         + [$c[] | (.envFrom // [])[] | .secretRef.name // ""]
         + [($p.spec.imagePullSecrets // [])[] | .name // ""]) as $refs
      | select([$refs[] | . as $r | select($secrets | any_c(. == $r))] | length > 0)
      | [(($p.status.initContainerStatuses // []) + ($p.status.containerStatuses // []))[] | .state.waiting.reason // ""
          | select(. == "CreateContainerConfigError" or . == "ErrImagePull" or . == "ImagePullBackOff" or . == "CrashLoopBackOff")] as $why
      | select(($why | length) > 0)
      | ($p.metadata.labels["app.kubernetes.io/instance"] // "") as $rel
      | $p.metadata.name + " " + $why[0] + " " + ([$releases[] | select(. == $rel and . != "")] | length > 0 | tostring)')"
    while read -r pod why ours; do
      [[ -n "${pod:-}" ]] || continue
      if [[ "$ours" == true ]]; then
        echo "$ns/$pod ($why): deleting so its controller recreates it"
        kubectl -n "$ns" delete pod "$pod" --wait=false >/dev/null
        stuck_total=$((stuck_total + 1))
      else
        note_unresolved "$ns/$pod ($why) reads a mirrored Secret but is not from this environment's Applications; left for an operator"
      fi
    done <<<"$stuck"
  done
  (( stuck_total > 0 )) || echo "no pod of ours is stuck"
}
revision="$(yq '.argocd.targetRevision // "main"' "$settings")"

# The Applications, rendered from the local config/<env>/ files.
rendered="$(mktemp)"
trap 'rm -f "$rendered"' EXIT
helm template oan config -f "$settings" > "$rendered" || die "config/$environment does not render (see above)"
# "namespace/release" per Application: the pods converge may restart.
app_releases="$(yq 'select(.kind == "Application") | .spec.destination.namespace + "/" + (.spec.source.helm.releaseName // .metadata.name)' "$rendered" | grep -v '^---' || true)"
app_names="$(yq 'select(.kind == "Application") | .metadata.name' "$rendered" | grep -v '^---' | xargs || true)"

if [[ "$dry_run" == true ]]; then
  yq 'select(.kind == "Application") | .metadata.annotations["argocd.argoproj.io/sync-wave"] + "  " + .metadata.name' "$rendered" \
    | grep -v '^---'
  echo "(dry run: the Applications Argo CD would create for $environment; nothing applied)"
  exit 0
fi

# ---------------------------------------------------------------- 1. checks
context="$(kubectl config current-context 2>/dev/null)" || die "no current kubectl context"
echo "environment  $environment"
echo "context      $context"
echo "revision     $revision"
# Before anything is applied or pruned: a run that will fail must change nothing.
if [[ "$skip_secrets" == false ]]; then
  app_on openbao || die "openbao is off in $settings; secrets cannot be stored (--skip-secrets to skip)"
fi
if [[ "$assume_yes" == false ]]; then
  read -rp "Deploy $environment to this context? [y/N] " reply
  [[ "$reply" =~ ^[Yy]$ ]] || die "aborted"
fi

kubectl get crd applications.argoproj.io >/dev/null 2>&1 \
  || die "Argo CD is not installed on this cluster (no applications.argoproj.io CRD)"
# Too large for client-side apply, so applied once, server side, outside Argo CD.
kubectl get crd certificates.cert-manager.io >/dev/null 2>&1 \
  || die "cert-manager CRDs are missing. Apply once:
  kubectl apply --server-side -f https://github.com/cert-manager/cert-manager/releases/download/v1.21.2/cert-manager.crds.yaml"
kubectl get crd clusters.postgresql.cnpg.io >/dev/null 2>&1 \
  || die "CloudNativePG CRDs are missing. Apply once, server side, from the cloudnative-pg chart version in config/$environment/service-values.yaml"
if app_on langfuse && ! kubectl get crd clickhouseclusters.clickhouse.com >/dev/null 2>&1; then
  die "ClickHouse operator CRDs are missing (langfuse needs them). Apply once:
  helm template ch charts/langfuse/charts/clickhouse-operator-helm \\
    --show-only templates/crd/clickhouseclusters.clickhouse.com.yaml \\
    --show-only templates/crd/keeperclusters.clickhouse.com.yaml | kubectl apply --server-side -f -"
fi

# ----------------------------------------------------------------- 2. apply
# --prune deletes this environment's Applications that are no longer rendered
# (switched off or removed); their finalizer then deletes what they created.
info "applying $(grep -c '^kind: Application' "$rendered") Applications"
kubectl apply -n argocd -f "$rendered" --prune \
  -l "app.kubernetes.io/managed-by=oan-config,oan.in/environment=$environment" \
  --prune-allowlist=argoproj.io/v1alpha1/Application

# ---------------------------------------------------------------- 3. openbao
if [[ "$skip_secrets" == false ]]; then
  info "waiting for Argo CD to create the openbao Application"
  for _ in $(seq 1 60); do
    kubectl -n argocd get application openbao >/dev/null 2>&1 && break
    sleep 5
  done
  kubectl -n argocd get application openbao >/dev/null 2>&1 \
    || die "no openbao Application after 5 minutes: kubectl -n argocd get applications"

  info "OpenBao"
  secrets setup

  # ------------------------------------------------------------- 4. secrets
  info "secrets"
  if [[ ! -f "secrets/secrets-$environment.yaml" ]]; then
    if secrets list 2>&1 | grep -q '^-> nothing under'; then
      echo "empty store: generating a new secrets file"
      secrets generate
    else
      echo "the store already has values: pulling them (never regenerated over a live store)"
      secrets pull
    fi
  fi
  secrets push
  kubectl -n external-secrets annotate externalsecret --all "force-sync=$(date +%s)" --overwrite >/dev/null 2>&1 || true

  # ----------------------------------------------------------- 4b. converge
  # Step 2 applied every service before step 4 pushed its secrets, so anything
  # new read its Secret before it existed. CNPG and back-off pods do not all
  # recover on their own; this waits for the Secrets and puts them right.
  info "converging on the secrets"
  converge "$(( timeout < 300 ? timeout : 300 ))"
fi

# ------------------------------------------------------------------- 5. seed
if [[ "$skip_seed" == false && "$skip_secrets" == false ]]; then
  if app_on registry-seed; then
    info "waiting for registry-seed (up to ${timeout}s); the registry and its database come first"
    for _ in $(seq 1 $((timeout / 10))); do
      kubectl -n registry get jobs -l app.kubernetes.io/name=registry-seed -o name 2>/dev/null | grep -q . && break
      sleep 10
    done
    secrets key-ids --timeout "$timeout"
  else
    echo "registry-seed is off in $settings; no keyId to resolve"
  fi
fi

cat <<EOF

Done. Argo CD keeps each service in step with its chart at $revision. After
changing config/$environment/, run this again to apply it.

  kubectl -n argocd get applications

If this run created them, move these into the password manager and delete them here:
  ~/openbao-$environment-unseal.key   the unseal key
  ~/openbao-$environment-init.json    the root token and recovery keys
EOF

if (( ${#unresolved[@]} > 0 )); then
  echo
  echo "NOT CONVERGED: these are still unavailable or need an operator:"
  printf '  - %s\n' "${unresolved[@]}"
  exit 1
fi
