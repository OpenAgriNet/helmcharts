# Knowledge Provider

One Helm release runs the API, Temporal worker, and UI. Their templates and values are in `components/`. Shared PostgreSQL, Temporal, Qdrant, and Keycloak have independent release and data lifecycles.

Run these commands from the repository root to validate the chart.

```bash
helm dependency build charts/knowledge-provider
helm lint --strict charts/knowledge-provider -f charts/knowledge-provider/ci/lint-values.yaml
```

The rehearsal profile wires the platform Services and references namespace-local Secrets. Enable each component using its `api`, `worker`, or `ui` values. Pin the images by digest, prepare their dependencies, and start the release at zero replicas before enabling traffic. [Application values](../../config/migration/values.yaml)
