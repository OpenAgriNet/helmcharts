# Knowledge Provider

One Helm chart renders the API, Temporal worker, and UI as independent Deployments. The templates live in `templates/api/`, `templates/worker/`, and `templates/ui/`. There are no workload subcharts. Shared PostgreSQL, Temporal, Qdrant, and Keycloak have independent release and data lifecycles.

Set one `backendImage.tag` (or `backendImage.digest` to pin an exact build) for the API and worker. The API starts the image's Uvicorn entry point and the worker overrides the container command to run `pipeline.worker`. Use `ui.image.tag` (or `ui.image.digest`) for the separately built Vite and NGINX UI. Existing `api.image` and `worker.image` settings are supported as component overrides.

Run these commands from the repository root to validate the chart.

```bash
helm dependency build charts/knowledge-provider
helm lint --strict charts/knowledge-provider -f charts/knowledge-provider/ci/lint-values.yaml
```

The rehearsal profile wires the platform Services and references namespace-local Secrets. Enable each component using its `api`, `worker`, or `ui` values. Set the backend and UI image tags (or digests), prepare their dependencies, and start the release at zero replicas before enabling traffic. [Application values](../../config/migration/values.yaml)
