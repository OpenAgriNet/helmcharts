# Docker Hardened charts

These four top-level chart directories contain the unchanged contents of the reviewed DHI OCI packages. They include the dependencies shipped by Docker. Use the rehearsal values without updating those dependencies. The directories stay with the local checkout.

| Chart directory and version | OCI manifest digest |
|---|---|
| `charts/argocd` 10.20.0 | `sha256:9c4e7a106b2cefe023f3fe1e815b46595cd7459ccfd760eb4023550f291bdb6c` |
| `charts/cloudnative-pg` 0.29.0 | `sha256:06f53b47ac889dbec54ca62ec39e8b377cefca01d43c4c104ff8ab5595345fa4` |
| `charts/dhi-redis` 23.0.7 | `sha256:167d2ff99ab627506129b281fd1e8f5358143acb20aa35ce1bb53b2b3b3f3e50` |
| `charts/temporalio` 1.8.0 | `sha256:05983b03da5f0f6d58959997a0764c75d30bfc002ad40b4ad004426b63b093c9` |

To recover an exact copy, pull the recorded OCI digest with a Helm client that accepts digest references, then extract and rename the directory to match the table. Compare the chart version with the rollout profile before use. The Argo profile continues to use the published chart versions. Verify the OCI digest before a remote sync because a version tag can be republished. [Helm OCI registries](https://helm.sh/docs/topics/registries/)
