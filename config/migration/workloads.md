# Bharat Vistaar application rehearsal

Use [the fresh-cluster runbook](fresh-cluster.md) to prepare Argo CD and the platform services. Apply `workloads.example.yaml` after the fresh-cluster overlay and before your local overrides. The example enables zero Applications. The Applications use manual sync and their Deployments start at zero replicas. Job Applications create suspended CronJobs.

## Weather and location

Bharat API's legacy district-agromet tool sends a farm location to `POST /resolver/v1/resolve` and waits for `POST /resolver/on_resolve`. The callback stores the returned location keys in Redis so the tool can query the legacy advisory database. The saved production endpoint is `10.128.188.11:8010`. The source repository listens on 8001. SSH and HTTP to the VM timed out during this check, so the VM's current image and binding remain unverified. [Bharat API caller](https://github.com/OpenAgriNet/bharat-oan-api/blob/bh-main/agents/tools/imd_advisory.py) · [Resolver v2 contract](https://github.com/OpenAgriNet/Resolver/blob/main/v2/resolver.py)

Mausamgram provides the forecast through the weather tool. The profile omits Resolver, the legacy advisory database, and the IMD scraper. It keeps Photon for Bharat API and Voice geocoding. Agromet ingestion is a separate decision. Use Knowledge Provider as the candidate owner for that work. The fresh Bharat API explicitly clears legacy Resolver and IMD endpoints and mounts a skill manifest that removes `weather.agromet` from chat. The manifest keeps `weather.forecast` and `location.resolve`. [Bharat API forecast tool](https://github.com/OpenAgriNet/bharat-oan-api/blob/bh-main/agents/tools/weather.py)

Generate the skill manifest from the exact Bharat API source commit that produced the image. Ensure the release uses the skill catalog at `/app/assets/prompts/manifest.yaml`.

```bash
scripts/render-bv-mausamgram-skills.sh "$BH_API_REPO" "$BH_API_COMMIT" > "$REHEARSAL_WORK_DIR/manifest.yaml"
kubectl --kubeconfig "$REHEARSAL_KUBECONFIG" --context "$REHEARSAL_CONTEXT" \
  -n bv-migration-services create configmap bv-bharat-mausamgram-skills \
  --from-file=manifest.yaml="$REHEARSAL_WORK_DIR/manifest.yaml"
```

Point `BAP_ENDPOINT`, `BAP_ID`, `BAP_URI`, `BPP_ID` and `BPP_URI` at the approved Mausamgram-capable Beckn route. When the Bharat API source commit changes, regenerate the skills ConfigMap and replace the pod after updating it. Confirm a Mausamgram forecast, a location search, and the absence of the retired advisory skill in the test session. Confirm other VM consumers before retiring the existing Resolver host.

## Prepare images and environments

1. Pin a qualified image digest per Application. Set `applications.<name>.values.image.digest` to the registry's `sha256:` reference. You can override the image registry, repository and pull Secret to use an approved GAR artifact. Confirm the container listener before using a different build.
2. The env examples under `env/` use names from the sanitized Docker inventory. Keep the filled env file in the protected private inventory or the operator’s approved local Secret store. Use rehearsal configuration and credentials for its destination. For each workload with an env Secret, create it in the Application namespace. Use the exact Secret name in its `envFromSecrets` list.
   ```bash
   kubectl --kubeconfig "$REHEARSAL_KUBECONFIG" --context "$REHEARSAL_CONTEXT" \
     -n "$WORKLOAD_NAMESPACE" create secret generic "$WORKLOAD_ENV_SECRET" \
     --from-env-file="$APPROVED_TARGET_ENV"
   ```
   Retain the captured VM env files in the protected inventory. Supply multiline keys and credentials using the workload's documented format and a Secret mechanism that preserves their bytes. Browser-facing UI build inputs belong in the image build and must contain public configuration only.
3. Supply the rehearsal JWT pair in `bv-bharat-oan-api-keys` and the same public key in `bv-bharat-voice-keys`. The key names are `private_key.pem` and `jwt_public_key.pem`. Verify that each namespace also has its approved registry pull Secret. Add an application model override through local Helm values if required.
4. Keep Bharat API and Voice at zero replicas until an approved build passes the authenticated Redis smoke test. Their checked general cache constructors receive host, port, and database only. Set database connection values after provisioning and testing each confirmed role. Validate outgoing telemetry and notification destinations before starting scheduled components. [Bharat API cache](https://github.com/OpenAgriNet/bharat-oan-api/blob/57f48971216470219446d1f58a3e100b448ca823/app/core/cache.py) · [Voice cache](https://github.com/OpenAgriNet/voice-oan-api/blob/16fd7ba71a205441aca9be95c74c6a129c862070/app/core/cache.py)

## Render and bring up the Applications

```bash
helm template bv-fresh config/migration \
  -f config/migration/fresh-cluster.example.yaml \
  -f config/migration/workloads.example.yaml \
  -f config/migration/fresh-cluster.local.yaml
```

Review the generated Application and sync it manually. Set replicas to one only after reviewing image, Secret, dependency and routing readiness. For browser UIs, verify the public rehearsal routes in the image. For telemetry, test ingest and an authenticated dashboard query. The processor Service uses 3333 with listener 3000. The query Service uses 3332 with listener 4000.

The Langfuse report calls `node index.js` for one previous-day report. Supply an approved schedule, run a single test against test data, and inspect the output before unsuspending. The archive Application requires its own confirmed image, one-shot command and schedule. Keep it disabled while storage-maintenance ownership is unresolved.

The Network Health, Notification, telemetry ingest, and Langfuse report workflows are prepared on their local source review branches. Pull requests build without publishing. Each workflow accepts a manual release-branch run that records a commit-tagged GHCR image and its digest. Make the workflow available on the repository default branch for manual dispatch. Run it on the approved release branch and record its digest before selecting the image in Argo.
