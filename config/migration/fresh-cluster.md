# Bharat Vistaar fresh-cluster rehearsal

Use this profile on a dedicated test cluster with empty volumes and test data. Every Application starts disabled and requires a manual Argo CD sync. The Knowledge Provider API, worker, and UI start at zero replicas.

## Releases

| Release | Chart and image source | Namespace | Service for callers |
|---|---|---|---|
| Argo CD | DHI Argo CD 10.20.0 | `argocd` | `argocd-server:443` |
| CloudNativePG operator | DHI CloudNativePG 0.29.0 | `cnpg-system` | Operator and webhook |
| Shared PostgreSQL | Upstream CNPG cluster 0.9.0 with pinned DHI PostgreSQL 18.6 and pgvector | `bv-migration-db` | `oan-shared-postgres-rw:5432` |
| Redis | DHI Redis 23.0.7, standalone | `bv-migration-redis` | `bv-redis-master:6379` |
| Temporal | DHI Temporal 1.8.0 | `bv-migration-temporal` | `bv-temporal-frontend:7233` |
| Qdrant | Existing OAN chart with pinned DHI Qdrant | `bv-migration-vector` | `bv-qdrant:6333` |
| Knowledge Provider | OAN chart for API, worker, and UI | `bv-migration-kp` | `knowledge-provider-api:8001` and `knowledge-provider-ui:80` |
| Photon | Existing OAN chart with pinned DHI Python and Temurin | `bv-migration-geo` | `bv-photon:2322` |

The application addresses assume Kubernetes uses `cluster.local`. Adjust them together if the rehearsal cluster uses another domain. Redis in this table is for Bharat Vistaar workloads. Argo CD owns the cache created by its own chart.

## Prepare the cluster

1. Have the cluster owner supply a dedicated kubeconfig and context. To install from the local checkout, use `scripts/deploy-bv-rehearsal.sh` with the commands in the migration runbook. Use the Argo steps below if the rollout will be managed through Git. Check the exact target with `kubectl --kubeconfig "$REHEARSAL_KUBECONFIG" config current-context`. Prepare amd64 nodes, a `gp3` StorageClass, and connectivity to the chart repositories, image registries, test object store, and identity issuer. Choose the storage and node sizes for a single-Pod database and small test workloads.
2. Precreate the namespaces in the table. Through the approved dev secret mechanism, supply the `dhi-pull-secret` registry Secret in every namespace with DHI images. Supply any Git or application registry credentials separately. Use a test bucket and a dedicated realm and client on the existing Keycloak. Set the Knowledge Provider issuer, audience, redirect URI, and bucket in a local values file. Set one `backendImage.digest` for the Knowledge Provider API and worker and set `ui.image.digest` for its UI.
3. Install the pinned Argo CD chart. Register `dhi.io` as a Helm repository with OCI enabled. It supplies the three DHI charts synced by Argo CD. Use the same kubeconfig and context for Helm and kubectl.
   ```bash
   helm upgrade --install argocd charts/argocd \
     --kubeconfig "$REHEARSAL_KUBECONFIG" --kube-context "$REHEARSAL_CONTEXT" \
     --namespace argocd --values config/migration/fresh-cluster-argocd.values.yaml \
     --wait --timeout 10m
   kubectl --kubeconfig "$REHEARSAL_KUBECONFIG" --context "$REHEARSAL_CONTEXT" apply -f - <<'YAML'
   apiVersion: v1
   kind: Secret
   metadata:
     name: dhi-helm-repository
     namespace: argocd
     labels:
       argocd.argoproj.io/secret-type: repository
   stringData:
     name: dhi
     type: helm
     url: dhi.io
     enableOCI: "true"
   YAML
   ```
   [Docker's Argo CD chart](https://hub.docker.com/hardened-images/catalog/dhi/argocd-chart/guides) · [Argo CD's OCI Helm repository guide](https://argo-cd.readthedocs.io/en/stable/user-guide/private-repositories/)
4. Publish the reviewed branch commit before syncing any Git-backed Application. Set `revision` to its full SHA in `fresh-cluster.local.yaml`. Start that local file with the following non-secret values and add workload settings as needed.
   ```yaml
   revision: ""
   applications:
     bv-dhi-cnpg-operator:
       enabled: true
   ```
   Render and review each Application before applying it to the selected context and syncing in the order below.
   ```bash
   helm template bv-fresh config/migration \
     -f config/migration/fresh-cluster.example.yaml \
     -f config/migration/fresh-cluster.local.yaml
   ```

## Sync and verify

1. Sync `bv-dhi-cnpg-operator`. Wait for the operator and webhook to be ready and confirm that the `databaseroles.postgresql.cnpg.io` CRD is established. Sync `bv-shared-postgresql` and wait for its PVCs and single primary to become ready.
2. Create fresh basic-auth Secrets `kp-rehearsal-db` and `kp-rehearsal-temporal-db` in `bv-migration-db`, with the usernames `knowledge_provider` and `temporal` and their respective passwords. Provide the same `kp-rehearsal-db` to `bv-migration-kp` and the same `kp-rehearsal-temporal-db` to `bv-migration-temporal`. Run the provisioning script against the explicit rehearsal context and verify login isolation and rejection of cleartext database connections.
   ```bash
   scripts/provision-bv-rehearsal-db.sh "$REHEARSAL_KUBECONFIG" "$REHEARSAL_CONTEXT"
   ```
3. Supply `bv-rehearsal-redis` with key `password` in `bv-migration-redis` and sync `bv-dhi-redis`. Test authenticated read/write and persistence across a restart. Give each Redis consumer the password through its own namespace-local Secret when it is onboarded.
4. Sync `bv-dhi-temporal`. Its PreSync job installs schemas in the pre-provisioned `temporal` and `temporal_visibility` databases over TLS. Wait for the PostSync job to register the `default` namespace. Run a test workflow and check visibility and connection usage. This profile is sized for one replica per Temporal component and a fresh schema. Its PostgreSQL connections use TLS without verifying the server certificate. Use a trusted database CA before moving this configuration outside the isolated rehearsal.
5. Provide the same `kp-rehearsal-vector` Secret with key `api-key` in `bv-migration-vector` and `bv-migration-kp`. Sync `bv-dhi-qdrant` and verify an authenticated collection write and query. Supply the remaining Knowledge Provider Secrets named in `values.yaml`, then sync its Application. Bring up the API and UI, then the worker. Check realm sign-in, upload, workflow completion, indexing, and search.
6. Review the pinned Photon JAR and India index checksums. Use an approved immutable mirror if GraphHopper rotates its latest index before the run. Sync Photon and bring it to one replica. Check forward and reverse geocoding. Record the image pulls, PVC status, Argo sync outcomes, test workflow, and the versions used.

## Retire old chart paths

Retire an old chart path after its replacement passes the rehearsal, all consumers point to the replacement Service, and the rollback window closes.

| Current chart | Retirement condition |
|---|---|
| `charts/knowledge-provider-temporal` | Move workflow consumers to DHI Temporal. The consolidated Knowledge Provider chart uses the separate DHI Temporal release in both rehearsal profiles. The existing release continues to resolve the legacy chart on its current Argo source branch. |
| `charts/redis` | Move Redis consumers and verify whether any cache contents or queued work need to be migrated. |
| Legacy `charts/postgresql-cnpg` | Removed from this rehearsal branch. Existing Applications retain their original source revision. Move each consumer after a restore rehearsal and keep the old clusters available for rollback. |
| `charts/knowledge-provider-api`, `-worker`, and `-ui` | Retire the old standalone releases after cutover. The consolidated chart owns these workload templates on the rehearsal branch. |
| `charts/postgresql-migration` | Retain the existing Registry and Keycloak schema migrations. The new provisioning script creates databases, roles, and grants. |
