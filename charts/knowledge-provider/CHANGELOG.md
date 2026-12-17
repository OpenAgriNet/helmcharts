# Changelog

## [0.4.1] - 2026-12-04

- Accept an image tag as well as a digest for each enabled component. A digest still wins when both are set.
- Roll the API and worker out with the Recreate strategy: their ReadWriteOnce hf-cache volume deadlocked rolling updates across nodes.

## [0.4.0] - 2026-12-01

- Render API, worker, and UI from one chart without workload subcharts. Add shared backend image settings and retain role-specific image overrides and selectors.

## [0.3.0] - 2026-12-01

- Move the API, worker, and UI chart sources under the Knowledge Provider release. Rendered component manifests retain their existing names and settings.
