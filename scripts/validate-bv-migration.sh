#!/usr/bin/env bash
# Render every rehearsal application type and replay its actual valuesObject.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

helm dependency build charts/knowledge-provider >/dev/null
helm dependency build charts/photon >/dev/null
[[ -z $(helm template rehearsal config/migration) ]]
if helm template rehearsal config/migration --set applications.bv-knowledge-provider.enabled=true >/dev/null 2>&1; then
  echo 'Enabled Application accepted a missing revision.' >&2
  exit 1
fi
helm template rehearsal config/migration -f config/migration/ci/rehearsal-values.yaml > "$tmp/apps"
for name in bv-migration-secrets bv-shared-postgresql bv-knowledge-provider bv-photon bharat-oan-api; do
  export REHEARSAL_APP="$name"
  yq 'select(.metadata.name == strenv(REHEARSAL_APP))' "$tmp/apps" > "$tmp/app"
  [[ $(yq '.kind' "$tmp/app") == Application ]]
  [[ $(yq '.spec.syncPolicy.automated == null and .metadata.finalizers == null' "$tmp/app") == true ]]
  path=$(yq '.spec.source.path' "$tmp/app")
  namespace=$(yq '.spec.destination.namespace' "$tmp/app")
  if [[ $name == bharat-oan-api ]]; then
    [[ $(yq '.spec.source.directory.include' "$tmp/app") == bharat-oan-api.yaml ]]
    [[ -f "$path/bharat-oan-api.yaml" ]]
    continue
  fi
  yq '.spec.source.helm.valuesObject' "$tmp/app" > "$tmp/values"
  if [[ $(yq '.spec.source.chart' "$tmp/app") != null ]]; then
    helm template "$name" "$(yq '.spec.source.chart' "$tmp/app")" \
      --repo "$(yq '.spec.source.repoURL' "$tmp/app")" --version "$(yq '.spec.source.targetRevision' "$tmp/app")" \
      -n "$namespace" -f "$tmp/values" > "$tmp/$name"
  else
    helm template "$name" "$path" -n "$namespace" -f "$tmp/values" > "$tmp/$name"
  fi
done

db="$tmp/bv-shared-postgresql"
kp="$tmp/bv-knowledge-provider"
secrets="$tmp/bv-migration-secrets"
[[ $(yq -N 'select(.kind == "Cluster") | .spec.instances' "$db") == 1 ]]
[[ $(yq -N 'select(.kind == "Cluster") | .spec.bootstrap.initdb.database' "$db") == app ]]
[[ $(yq -N 'select(.kind == "DatabaseRole") | .spec.createdb' config/migration/database-roles.yaml | sort -u) == false ]]
[[ -z $(yq -N 'select(.kind == "DatabaseRole" or .kind == "Database") | .kind' "$db") ]]
[[ $(yq -N 'select(.kind == "Cluster") | .spec.postgresql.pg_hba[0]' "$db") == 'hostnossl all all all reject' ]]
[[ $(yq -N 'select(.kind == "ExternalSecret" and .metadata.name == "kp-rehearsal-db") | .spec.target.template.type' "$secrets") == kubernetes.io/basic-auth ]]
[[ $(yq -N 'select(.kind == "Deployment") | .spec.replicas' "$kp" | sort -u) == 0 ]]
[[ $(yq -N 'select(.kind == "Deployment") | .metadata.name' "$kp" | sort) == $'knowledge-provider-api\nknowledge-provider-ui\nknowledge-provider-worker' ]]
backend_images=$(yq -N 'select(.kind == "Deployment" and (.metadata.name == "knowledge-provider-api" or .metadata.name == "knowledge-provider-worker")) | .spec.template.spec.containers[0].image' "$kp" | sort -u)
[[ "$backend_images" =~ ^ghcr[.]io/openagrinet/knowledge-provider@sha256:[a-f0-9]{64}$ ]]
[[ $(yq -N 'select(.kind == "Deployment" and .metadata.name == "knowledge-provider-worker") | .spec.template.spec.containers[0].command | join(" ")' "$kp") == 'python -m pipeline.worker' ]]

[[ $(yq -N 'select(.kind == "Deployment" and .metadata.name == "knowledge-provider-api") | .spec.template.spec.containers[0].env[] | select(.name == "PGPASSWORD") | .valueFrom.secretKeyRef.name' "$kp") == kp-rehearsal-db ]]
[[ $(yq -N 'select(.kind == "Deployment") | .spec.replicas' "$tmp/bv-photon") == 0 ]]
# The fresh profile must keep platform dependencies outside the application.
fresh=config/migration/fresh-cluster.example.yaml
[[ -z $(helm template fresh config/migration -f "$fresh") ]]
helm template fresh config/migration -f config/migration/ci/rehearsal-values.yaml -f "$fresh" > "$tmp/fresh-apps"
yq 'select(.metadata.name == "bv-knowledge-provider") | .spec.source.helm.valuesObject' \
  "$tmp/fresh-apps" > "$tmp/fresh-kp-values"
helm template bv-knowledge-provider charts/knowledge-provider -n bv-migration-kp \
  -f "$tmp/fresh-kp-values" > "$tmp/fresh-kp"
[[ $(yq -N 'select(.kind == "Deployment") | .metadata.name' "$tmp/fresh-kp" | sort) == $'knowledge-provider-api\nknowledge-provider-ui\nknowledge-provider-worker' ]]
for component in knowledge-provider-api knowledge-provider-worker; do
  export KP_COMPONENT="$component"
  env_values=$(yq -N 'select(.kind == "Deployment" and .metadata.name == strenv(KP_COMPONENT)) | .spec.template.spec.containers[0].env[] | select(.name == "TEMPORAL_HOST" or .name == "VECTOR_DB_URL") | .value' "$tmp/fresh-kp")
  [[ $env_values == $'bv-temporal-frontend.bv-migration-temporal.svc.cluster.local:7233\nhttp://bv-qdrant.bv-migration-vector.svc.cluster.local:6333' ]]
done
workloads=config/migration/workloads.example.yaml
helm dependency build charts/template >/dev/null
[[ -z $(helm template workloads config/migration -f "$workloads") ]]
if helm template workloads config/migration -f "$workloads" \
  --set applications.bv-network-health.enabled=true > "$tmp/unpinned" 2>&1; then
  echo 'An enabled workload accepted an unpinned image.' >&2
  exit 1
fi
grep -q 'needs an image repository and a qualified sha256 digest' "$tmp/unpinned"
# Replay the parent output through the child chart with synthetic digests and schedules.
yq '.revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" |
  .applications[] |= (.enabled = true |
    .values.image.digest = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa") |
  .applications."bv-langfuse-tool-report".values.cronJob.schedule = "30 6 * * *" |
  .applications."bv-langfuse-archive".values.image.repository = "fixtures/archive" |
  .applications."bv-langfuse-archive".values.command = ["run-once"] |
  .applications."bv-langfuse-archive".values.cronJob.schedule = "0 2 * * *"' "$workloads" > "$tmp/workloads-values"
helm template workloads config/migration -f "$tmp/workloads-values" > "$tmp/workload-apps"
[[ $(yq -N 'select(.kind == "Application") | .metadata.name' "$tmp/workload-apps" | wc -l | tr -d ' ') == 12 ]]
[[ -z $(yq -N 'select(.kind == "Application" and (.metadata.name == "bv-imd-scraper" or .metadata.name == "bv-location-resolver")) | .metadata.name' "$tmp/workload-apps") ]]
for name in $(yq -N 'select(.kind == "Application") | .metadata.name' "$tmp/workload-apps"); do
  export REHEARSAL_APP="$name"
  yq 'select(.metadata.name == strenv(REHEARSAL_APP))' "$tmp/workload-apps" > "$tmp/workload"
  [[ $(yq '.spec.syncPolicy.automated == null' "$tmp/workload") == true ]]
  yq '.spec.source.helm.valuesObject' "$tmp/workload" > "$tmp/workload-values"
  helm template "$name" charts/template -n "$(yq '.spec.destination.namespace' "$tmp/workload")" \
    -f "$tmp/workload-values" > "$tmp/$name"
  if [[ $(yq '.cronJob.enabled' "$tmp/workload-values") == true ]]; then
    [[ $(yq -N 'select(.kind == "CronJob") | .spec.suspend' "$tmp/$name") == true ]]
    [[ -z $(yq -N 'select(.kind == "Service" or .kind == "Deployment") | .kind' "$tmp/$name") ]]
  else
    [[ $(yq -N 'select(.kind == "Deployment") | .metadata.name + "/" + (.spec.replicas | tostring)' "$tmp/$name") == "$name/0" ]]
    [[ $(yq -N 'select(.kind == "Service") | .metadata.name' "$tmp/$name") == "$name" ]]
  fi
done
[[ $(yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].ports[0].containerPort' "$tmp/bv-telemetry-processor") == 3000 ]]
[[ $(yq -N 'select(.kind == "Service") | .spec.ports[0].port' "$tmp/bv-telemetry-processor") == 3333 ]]
[[ $(yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].ports[0].containerPort' "$tmp/bv-telemetry-query") == 4000 ]]
[[ $(yq -N 'select(.kind == "Service") | .spec.ports[0].port' "$tmp/bv-telemetry-query") == 3332 ]]
[[ $(yq -N 'select(.kind == "Deployment") | .spec.template.spec.volumes[] | select(.name == "mausamgram-skills") | .configMap.name' "$tmp/bv-bharat-oan-api") == bv-bharat-mausamgram-skills ]]
[[ $(yq -N 'select(.kind == "Deployment") | .spec.template.spec.volumes[] | select(.name == "jwt-public-key") | .secret.secretName' "$tmp/bv-bharat-voice") == bv-bharat-voice-keys ]]
# A local release reuses the same values without creating an Argo Application.
helm template rehearsal config/migration -f config/migration/ci/rehearsal-values.yaml \
  --set-string localRelease=bv-knowledge-provider --set-string revision= > "$tmp/local-plan"
[[ $(yq '.release + "/" + .namespace' "$tmp/local-plan") == bv-knowledge-provider/bv-migration-kp ]]
[[ $(yq '.kind == null and .apiVersion == null' "$tmp/local-plan") == true ]]
diff -u <(yq '.values' "$tmp/local-plan") "$tmp/fresh-kp-values"
if helm template legacy-bundle charts/knowledge-provider --set orchestration.enabled=true > "$tmp/legacy-bundle" 2>&1; then
  echo 'The consolidated chart accepted bundled Temporal.' >&2
  exit 1
fi
grep -q 'Deploy Temporal as a separate release' "$tmp/legacy-bundle"
# Refuse an unverified Photon bundle when the deployment can start fetching it.
if helm template fresh config/migration -f "$fresh" \
  --set-string localRelease=bv-photon --set applications.bv-photon.enabled=true \
  --set applications.bv-photon.values.replicaCount=1 \
  --set-string applications.bv-photon.values.photon.indexSha256= > "$tmp/photon-pin" 2>&1; then
  echo 'Photon accepted a running deployment without a pinned index.' >&2
  exit 1
fi
grep -q 'needs approved JAR and index checksums' "$tmp/photon-pin"

# The extracted DHI copies are local-only. Validate them if the checkout has them.
if [[ -d charts/argocd || -d charts/cloudnative-pg || -d charts/dhi-redis || -d charts/temporalio ]]; then
  helm template argocd charts/argocd -n argocd --include-crds \
    -f config/migration/fresh-cluster-argocd.values.yaml > "$tmp/dhi-argo"
  for name in bv-dhi-cnpg-operator bv-dhi-redis bv-dhi-temporal; do
    helm template fresh config/migration -f "$fresh" --set-string "localRelease=$name" \
      --set "applications.$name.enabled=true" > "$tmp/local-dhi"
    local_chart=$(yq -er '.path' "$tmp/local-dhi")
    [[ $(helm show chart "$local_chart" | yq -er '.version') == "$(yq -er '.version' "$tmp/local-dhi")" ]]
    yq -e '.values' "$tmp/local-dhi" > "$tmp/local-dhi-values"
    helm template "$name" "$local_chart" -n "$(yq -er '.namespace' "$tmp/local-dhi")" \
      --include-crds -f "$tmp/local-dhi-values" > "$tmp/$name"
  done
  [[ $(yq -N 'select(.kind == "CustomResourceDefinition" and .metadata.name == "databaseroles.postgresql.cnpg.io") | .spec.names.kind' "$tmp/bv-dhi-cnpg-operator") == DatabaseRole ]]
  [[ $(yq -N 'select(.kind == "Service" and .metadata.name == "bv-redis-master") | .spec.ports[0].port' "$tmp/bv-dhi-redis") == 6379 ]]
  [[ $(yq -N 'select(.kind == "Job" and .metadata.name == "bv-temporal-schema") | .spec.template.spec.initContainers[].name' "$tmp/bv-dhi-temporal") == $'manage-schema-default-store\nmanage-schema-visibility-store' ]]
fi
echo 'Bharat Vistaar rehearsal render checks passed.'
