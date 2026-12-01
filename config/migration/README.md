# Bharat Vistaar migration rehearsal

This directory renders manually synced Argo CD Applications for the shared PostgreSQL, standalone Temporal and Qdrant releases, Knowledge Provider, and Photon. It reuses the existing Photon and OpenBao secrets charts and the upstream CNPG cluster chart. The remaining candidate workloads are listed with their known Service ports. Use a local `*.local.yaml` overlay for approved non-secret deployment settings.

| Entry point | Purpose |
|---|---|
| `values.yaml` | Application names, target namespaces, and initial wiring |
| `bv-dev-rehearsal.example.yaml` | Copyable non-secret overlay for the first rehearsal |
| [Fresh-cluster rehearsal](fresh-cluster.md) | DHI platform charts and independent releases for Redis, Temporal, and Qdrant |
| [Application rehearsal](workloads.md) | Manual Argo Applications and environment templates for the Mausamgram profile |
| `database-candidates.yaml` | Source-to-target data inventory and decisions needed per database |
| `workload-candidates.yaml` | Service and dependency decisions still needed |
| `database-roles.yaml` and `database-grants.sql` | Rehearsal roles, database creation, and access grants |
| `../../scripts/provision-bv-rehearsal-db.sh` | Rerunnable database provisioning on the isolated rehearsal cluster |
| `../../scripts/migrate-postgres.sh` | Logical dump and restore into an empty, pre-provisioned database |
| `../../scripts/migrate-docker-env.py` | Name-only Docker environment inventory and optional OpenBao import |

## Render an Application

For the separately provisioned rehearsal cluster, use `scripts/deploy-bv-rehearsal.sh` to render or apply one release from the local checkout.

Copy `bv-dev-rehearsal.example.yaml` to `bv-dev.local.yaml` before filling in the rehearsal inputs. Publish the reviewed commit to the source repository before asking Argo CD to render it. Set `revision` to that full commit SHA. The default renders zero Applications. Enable each Application in the overlay you intend to review. Check the child chart with the same `valuesObject` as well as the parent Application. The PostgreSQL Application uses the official CNPG `cluster` chart at version 0.9.0 with a pinned DHI image. The cluster release owns instance infrastructure and TLS. The provisioning command owns workload database creation and privileges.

```bash
helm template rehearsal config/migration -f config/migration/bv-dev.local.yaml
```

The parent output never autosyncs or adds a cascading finalizer. For a local Helm install, set `localRelease` to the name of an enabled release. This renders the chart source, namespace, and child Helm values without an Argo Application or Git revision requirement. The rehearsal deployment namespaces are `bv-migration-db`, `bv-migration-kp`, `bv-migration-geo`, `bv-migration-services`, and `bv-migration-telemetry`. The disabled raw-manifest entries for the Bharat API, OAN UI and mocks target existing namespaces. Enable those entries only in a separate adoption review that compares the checked-in manifest with live desired state and verifies DHI image provenance.

Qualify all workload and init images, then pin their digests. For the shared database, verify the PostgreSQL major version, `pgvector`, UID/GID, registry authentication, PVC permissions, and PostgreSQL executables with the installed CNPG operator. The rehearsal Application requires a PostgreSQL 18 image digest. The upstream chart creates a namespaced `ImageCatalog`. Treat the initial CPU, memory and disk values as rehearsal settings. Set backup and WAL archiving against an existing Barman `ObjectStore` where available and verify an independent restore before moving state.

## Prepare credentials and data

1. From the repository root, list the names available from a specific Docker container. Review each key and its consumer. Mounted credentials, Compose secrets, and host cron inputs need their own inventory.
   ```bash
   scripts/migrate-docker-env.py keys CONTAINER --env-example
   ```
2. After authorizing the import, run `migrate-docker-env.py import` with one `--key` for each reviewed credential. Use `--key SOURCE=TARGET` to rename a key at import and `--path oan/dev/bv-migration/SECRET_NAME` for the existing dev store and verify the actual store policy first. The import is create-only on KV v2. Record endpoint and port overrides in non-secret values. Keep the source environment files and sensitive URLs off Git.
3. Provision new database credentials with `username` and `password` fields. The username must match the declared role. Sync the ExternalSecrets Application in `external-secrets` and verify readiness and reflection into the target namespaces. Use a dedicated rehearsal bucket, Qdrant, and identity client. Use a fresh Temporal schema for isolated testing unless the migration specifically needs to exercise restored workflows.
4. Sync the shared database after confirming EBS and CNPG capacity. Run the provisioning command against the ready rehearsal cluster. It applies the DatabaseRoles, waits for CloudNativePG to reconcile passwords from the basic-auth Secrets, then creates any missing databases and applies the access grants over the primary's local PostgreSQL socket. Reruns preserve database ownership and data.
   ```bash
   scripts/provision-bv-rehearsal-db.sh /Users/ravimula/.kube/bv-dev.kubeconfig
   ```
   Check that approved logins work over TLS and cross-workload or cleartext connections fail. Apply additional SQL grants separately when an application needs a read-only role. Run application-owned schema migrations, including the existing Flyway chart where applicable, after provisioning.
5. Use PostgreSQL 18 client tools, protected libpq service definitions, and a protected archive directory. Prove the source and target endpoints and pre-create matching target extensions. Use the source read-only where possible. Example from repository root:
   ```bash
   scripts/migrate-postgres.sh dump kp-source knowledge_provider /secure/rehearsal/kp.dump
   scripts/migrate-postgres.sh restore kp-rehearsal knowledge_provider knowledge_provider /secure/rehearsal/kp.dump --confirm-empty-rehearsal-target
   ```
   Run one restore per target at a time and keep application workloads stopped. The restore refuses application tables, sequences, views, and custom schemas on the target. It uses one transaction and the configured owner. It skips source role grants and extension entries, so compare source and target extension versions, schema privileges, counts, indexes, and representative reads before starting the workload. Preserve the original archives until the recovery window closes.
6. Restore both Temporal databases together only after quiescing Temporal and its writers. Provision both databases and their role before starting a clean rehearsal. The standalone DHI Temporal release applies its schemas over TLS through the chart hook and registers the rehearsal namespace after startup.

## Copy Knowledge Provider state

For a fresh functional rehearsal, start with an empty bucket and vector collection and upload test documents. For a restored-state rehearsal, record the source PostgreSQL snapshot, object prefix, Qdrant collection, and Temporal scope as one copy set.

1. Copy the document objects to the dedicated rehearsal bucket with the storage owner's copy tool. Start with a dry run. Verify representative original objects and derived artifacts against the restored metadata, including object keys, sizes, and checksums. Keep the legacy bucket available for rollback.
2. Restore the chosen dev Qdrant collection from a snapshot supported by the pinned versions or reindex the restored reviewed documents. Verify vector dimensions, point counts and representative searches. Confirm the separate production promotion target remains outside the rehearsal.
3. Import Temporal persistence only for a restored-workflow exercise. Verify both databases were captured during the same writer freeze. Check namespaces, task queues, and workflow states before starting the restored worker. Keep external write destinations isolated so a resumed exercise cannot resend notifications or publish to the live network.
4. Run a final copy and record changed objects and documents after the source writer freeze. Compare the application state before opening the new route.

## Rehearse and cut over

1. Sync Photon with a qualified DHI Java runtime and a DHI Python download image with TLS and bzip2 support in the standard library. Pin the jar and India index URLs and SHA-256 values. Scale the rehearsal deployment to one. Test `/api?q=Pune&limit=1` and representative reverse geocoding. Keep the old proxy route until the new service passes.
2. Sync Knowledge Provider at zero replicas. The release deploys API, worker, and UI in `bv-migration-kp`. Temporal and Qdrant use separate releases and namespaces in both profiles. Verify the API and worker use the same target database, bucket and vector store. A private test ingress can be added after confirming the UI bundle's build-time routes and the identity client's redirect URI.
3. Start Qdrant and Temporal, then API and UI. Start the worker after verifying its isolated task queue, object store, provider credentials, and output destinations. Run sign-in, upload, processing, search, and indexing smoke tests. Keep notification delivery and scheduled jobs paused until their ownership and destinations are verified.
4. For a routed cutover, first verify a recoverable backup and capture the old desired replicas, traffic routes, and app revisions. Quiesce source writers and scheduled jobs, set the old app replicas to zero through their Argo desired values, and complete the final copy. Rehearsal syncs and final traffic switching should be separate operations. CNPG databases need a valid instance count. Leave the old clusters online through the rollback window. Hibernate through CloudNativePG after the rollback window only if the operator approves it.
5. If the new release fails before taking writes, stop it and restore the old desired replicas and routes. After the new cluster takes writes, reconcile those changes back to the source before switching back. Escalate DB restore and role issues to the PostgreSQL owner and chart ownership or traffic issues to the platform operator.

## Move the remaining database consumers

Move one consumer at a time after a restored-data test. Change its own Argo values and sync separately from the shared PostgreSQL Application. Each namespace needs only the credentials for its assigned database.

| Consumer | Values or configuration to change | Required check |
|---|---|---|
| Discovery | `database.host`, `database.name`, `database.user`, `database.sslMode`, `database.passwordSecret`. If `database.urlSecret.name` is set, replace its whole DSN instead. | Confirm the `vector` extension and source-to-target vector index queries. |
| Registry | `database.host`, `database.name`, `database.user`, `database.sslMode`, `database.passwordSecret`. | The current registry chart documents a Java 8 TLS incompatibility and defaults to cleartext. Qualify a TLS-capable DHI application build before moving it to the shared cluster. Verify the registry seed and key IDs afterward. |
| Keycloak | Confirm the deployed KeycloakX values and both source database consumers. Use a TLS-enabled JDBC connection and the appropriate namespace-local Secret. | Compare realms, clients, redirects, token issuers and authentication across the two existing database names. |
| Langfuse | `postgresCluster.enabled: false`, external `postgresql.host`, `postgresql.auth`, TLS connection args and migration connection settings. | Confirm Prisma migration behavior with restricted roles. Keep ClickHouse, Valkey and object storage independent. |
| Vistaar telemetry | Set `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, and `DB_PASSWORD` for the verified readers and writers, and configure TLS per app. | Trace API ingest through the processor to the query API and dashboard. |
| Legacy district agromet | The Mausamgram rehearsal excludes this database, its scraper and Resolver. | Confirm other consumers before any legacy database retirement. |

## Acceptance evidence

Record the rendered resource diff, image digests, Secret readiness, role isolation, measured restore times, dataset integrity checks, workflow and geocoding smoke tests, and a successful rollback rehearsal. A successful Helm render validates the manifest shape. Image compatibility, source owner mappings, external integrations, and data recovery still need environment tests.
