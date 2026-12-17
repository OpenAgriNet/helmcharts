# Standalone manifests

Reusable releases live under `charts/`. Deploy them with Helm during a local rehearsal or from a Helm-source Argo CD Application. A service-specific override lives with the rollout profile. A recurring workload uses a CronJob, which can be rendered from its owning chart.

For a one-time operation that needs GitOps ownership, put the Kubernetes Job in `manifests/jobs/<operation>/` and its Argo CD Application in `manifests/argocd/<operation>.yaml`. Point the Application's directory source at the Job folder and pin its reviewed Git revision. Use manual sync, a dedicated service account if required, and a fixed job name for the operation. Review retries and completion before approving another run. Keep working files and filled Secrets in the protected operator location.

For a local rehearsal, an approved one-time operation can use its Job manifest or the documented operator command directly with the selected Kubernetes context. Existing standalone manifests keep their paths for ownership adoption.
