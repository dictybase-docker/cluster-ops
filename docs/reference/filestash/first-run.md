# Filestash First Rollout Order

Back to: [Filestash Deploy Guide](../../filestash-deploy.md)

Do the first rollout on `experiments`. Start `dcr-kube1` only after every
step on `experiments` passes. This includes the isolation tests, the restore
test, and the [release tests](../../plans/2026-11-17-filestash-implementation.md).
The public route goes on before the links and the isolation tests. Filestash
accepts user logins and share links only at the `applicationURL` host. The
port-forward of `just filestash admin` serves only `/admin`. Refer to
[Admin access and route](admin-access.md#rules).

## Table of Contents

- [Differences Between the Clusters](#differences-between-the-clusters)
- [Order on experiments](#order-on-experiments)
- [Order on dcr-kube1](#order-on-dcr-kube1)
- [Isolation Tests](#isolation-tests)
- [Values to Decide Before the First Rollout](#values-to-decide-before-the-first-rollout)

## Differences Between the Clusters

| Item | `experiments` | `dcr-kube1` |
|---|---|---|
| Namespace | `dev` | `prod` |
| Public route | nginx Ingress in the `filestash` stack, off until step 7 | Gateway route `filestash` in the `gateway` stack, off until step 7 |
| Route keys to set at step 7 | `ingress.hosts.0`, `ingress.enabled` in `filestash/Pulumi.experiments.yaml` | `routes.filestash.hosts.0`, `routes.filestash.enabled` in `gateway/Pulumi.dcr-kube1.yaml` |
| Admin block | Ingress `filestash-admin-block` | Gateway rule on `/admin` |
| TLS | kcert, Secret `filestash-tls-secret` | Gateway listener, Secret `filestash-tls` |
| Direct file URL host (`probe-public --host`) | `storage.dictybase.dev` | `storage.dictycr.org` |
| State PVC size | `2Gi` | `5Gi` |
| `sa-manager` key for `configure-backup` | `credentials/dcr-experiments/sa-manager.json` | `credentials/dcr-kube1/sa-manager.json` |
| Backup bucket | `restic-filestash-backup-dcr-experiments` | `restic-filestash-backup-dcr-kube1` |

## Order on experiments

Each step names the recipe. The guide section with the same recipe has the command.

1. Initialize the two backend stacks in GCS with [`new-stack --folder filestash` and `new-stack --folder filestash-backup`](install.md#just-gcp-pulumi-new-stack). Do this step before `set-config`. Git holds the two `Pulumi.experiments.yaml` files. Do not run `scaffold-filestash-stack`.
2. Run [`build-plugins`](plugins.md#just-filestash-build-plugins) once for both clusters.
3. Set `applicationURL`, `backup.maxAgeHours`, and the plugin pins with `set-config`. Refer to [Stack Values to Set](install.md#stack-values-to-set). The Ingress stays off (`ingress.enabled: false`).
4. `create-secret`, `create-buckets`, `create-users`. Then commit `filestash/Pulumi.experiments.yaml`.
5. `deploy`.
6. `configure-backup`, `deploy-backup`, `backup-now`. Then commit `filestash-backup/Pulumi.experiments.yaml`.
7. Set `ingress.hosts.0` to the real host and `ingress.enabled` to `true`. Run `deploy` and commit the stack file. Add the DNS record. Then run `probe-admin` from outside the cluster.
8. Run `admin` and set SMTP at `http://localhost:8334/admin`.
9. Run `publish-bucket`.
10. Follow [Filestash Sharing and File Management](../../filestash-sharing.md) to make the public link, make test upload links (Alice and Bob), upload a test file, and `publish` it. Run `probe-public` with the key of the test file from outside the cluster. Complete the [isolation tests](#isolation-tests) and run `audit-shares`.
11. `restore-state --target-namespace filestash-restore-test`, then `restore-cleanup --target-namespace filestash-restore-test`.
12. `verify`.

## Order on dcr-kube1

Do the same steps, with these changes:

- Step 1: run `just gcp-pulumi new-stack --folder filestash` and `just gcp-pulumi new-stack --folder filestash-backup` in the `dcr-kube1` cluster shell before step 3. Git holds the two `Pulumi.dcr-kube1.yaml` files. Do not run `scaffold-filestash-stack`.
- Step 2: do not run this step. Use the same plugin bundle tag and digest as `experiments`.
- Step 6: `configure-backup` uses `credentials/dcr-kube1/sa-manager.json`.
- Step 7: the Ingress stays off (`ingress.enabled: false`).
- Step 7: set `routes.filestash.hosts.0` and `routes.filestash.enabled` in the `gateway` stack. Then run `just gateway deploy` and commit `gateway/Pulumi.dcr-kube1.yaml`.
- Step 10: the `probe-public` host is `storage.dictycr.org`.

## Isolation Tests

Do these tests on each cluster, after `probe-admin` passes. The
[design test table](../../plans/2026-11-17-filestash-design.md#11-tests-release-blockers)
gives each test and its expected result. A failed test is a release blocker.

1. Follow [Filestash Sharing and File Management](../../filestash-sharing.md#create-an-upload-link-for-a-collaborator) to make one upload link on `/uploads/alice/` for the Alice address with an expiry date.
2. Make one upload link on `/uploads/bob/` for the Bob address with an expiry date.
3. Open each link at `https://<filestash-host>/s/<id>`.
4. Do each test in the "Isolation tests" table of the design. Record each result.
5. Do the tests of the public link that use the Filestash link only. `probe-public` does the direct URL tests.
6. Delete the two test links. Then run `just filestash audit-shares`.

When a test fails, set the route to OFF and deploy again. Record the result
and ask for a security review.

## Values to Decide Before the First Rollout

| Value | Where |
|---|---|
| Filestash host for each cluster | `applicationURL`, and the Ingress or Gateway host |
| SMTP server, port, user, password, and sender | Admin console |
| Two test email addresses (Alice and Bob) | [Isolation Tests](#isolation-tests) |
| `backup.maxAgeHours` (recovery point target) | `filestash/Pulumi.<stack>.yaml` |
| Retention period for `uploads` | `purge-uploads --older-than` |
| Plugin ZIP URLs and checksums | `filestash/plugins/plugins.lock.yaml` |
| Owner and frequency of `just filestash verify` | Team runbook |
