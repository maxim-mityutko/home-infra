# Recyclarr v9 migration

This app now runs one persistent server instead of a Kubernetes CronJob. The
image entrypoint starts the server; do not override it with `recyclarr sync`.
The existing Sonarr/Radarr configuration and keys remain unchanged.

## Schedule and storage

- `settings.yml` schedules daily syncs at 08:00 Europe/Amsterdam. The old CronJob
  had no explicit timezone; its 2026-12-01 execution was 07:00 UTC. Setting `TZ`
  explicitly preserves the observed local schedule, including daylight saving.
- The server serializes syncs and skips a scheduled run if one is already queued
  or running, replacing the CronJob's `Forbid` concurrency policy.
- A 1Gi `openebs-hostpath` PVC stores sync state and the new SQLite job database.
  This is node-local, not replicated storage: a pod can restart with the same
  state, but cannot fail over with that data if its node is unavailable. Back up
  the state volume separately. The PVC is excluded from automatic ArgoCD pruning
  so rollback does not discard it. Do not delete it during rollback.
- Guide downloads and temporary files use `emptyDir`; a recreated pod downloads
  the guides again. Console logs remain available through cluster log collection.
- One replica and `Recreate` prevent two servers from opening the same state.
- The old CronJob had no persistent state, so there is no old PVC to migrate.
  Inspect the first preview for v9's automatic adoption of existing resources.

## API credential prerequisite

The existing `media/recyclarr` Secret must also contain `RECYCLARR_API_KEY`, a
random key of at least 32 characters, encrypted in `secret.yaml` with the cluster's
Sealed Secrets certificate. Do not commit a plaintext key. The server reads it
from a Secret volume through `RECYCLARR_API_KEY_FILE`; no Service or Ingress is
created. CLI commands inside the pod use the same key file.

## Cutover and verification

Merge/deployment is a separate action from preparing this PR. Before deployment,
ensure the API credential is provisioned and no old Recyclarr Job is running.
ArgoCD's existing prune policy removes the old CronJob when it reconciles the
Deployment; verify that no old Job survives to overlap the new scheduler.

1. Check the state PVC binds and `deployment/recyclarr` becomes Ready.
2. Check startup logs for config/provider errors. The startup probe allows
   `150 * 2s = 300s` for the initial guide download; readiness is `/readyz` and
   liveness is `/livez` on management port 7983.
3. Run `kubectl -n media exec deploy/recyclarr -- recyclarr sync --preview` and
   inspect the proposed Sonarr/Radarr changes before requesting a real sync.
4. Observe the next scheduled 08:00 Europe/Amsterdam sync, including both
   instances, and check memory/restarts. Requests are 100m/256Mi and limits are
   500m/512Mi, replacing the old one-shot 100Mi memory limit with headroom for the
   server and guide download.
5. Verify the state survives a later normal pod replacement.

Rollback: revert the migration through GitOps, restoring the v8 CronJob and
removing the v9 Deployment. Ensure the server is stopped before the old scheduler
resumes. Keep the v9 state PVC for investigation; do not point v8 at its database.

References: [v9 upgrade guide](https://recyclarr.dev/guide/upgrade-guide/v9.0/),
[Kubernetes deployment contract](https://recyclarr.dev/guide/installation/kubernetes/).
