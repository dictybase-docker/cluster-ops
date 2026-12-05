# Filestash File Manager Deploy

The `filestash/` Pulumi project deploys **Filestash** (`machines/filestash`), a web file manager, in front of the cluster MinIO. This guide covers cluster setup, backups, public routing, upgrades, and verification. For day-to-day sharing, collaborator links, and file publishing after setup, go to [Filestash Sharing and File Management](filestash-sharing.md).
→ [Design](plans/2026-11-17-filestash-design.md) · [Glossary](../GLOSSARY.md)

**Two Pulumi projects make the service.** `filestash/` runs Filestash and holds the admin password hash, `CONFIG_SECRET`, and the MinIO user keys as KMS-encrypted stack values. `filestash-backup/` makes a `restic` snapshot of the Filestash state every 4 hours to `gs://restic-filestash-backup-<project-id>`. Velero does not make a backup of the Filestash state, because a disk snapshot of a live SQLite file is not consistent.
→ [ADR 0001](adr/0001-filestash-state-backup-with-restic.md) · [Backup and restore](reference/filestash/backup-restore.md)

**Each cluster uses its own routing stack.** Do every first rollout on `experiments`, then on `dcr-kube1`. On another cluster, select Gateway or nginx Ingress to match the cluster ingress controller.
→ [First rollout order](reference/filestash/first-run.md)

**Prerequisites.** Before you start, confirm these items:

- A cluster shell from `just cluster-env --env <env> --cluster <cluster>`.
- A deployed [MinIO](minio-deploy.md) service in the target namespace.
- An active ingress controller: nginx Ingress on `experiments`, or [Gateway](gateway-deploy.md) on `dcr-kube1`.
- DNS write access to add the `A` record for the Filestash host.
- Backup manager key at `credentials/<project>/sa-manager.json`.
- Local operator tools: `kubectl`, `mc`, `yq`, `jq`, `htpasswd`, `sqlite3`, and `restic`.

> [!NOTE]
> **DEV — `experiments` (nginx Ingress, namespace `dev`)**
> Public route lives in `filestash/Pulumi.experiments.yaml` (`ingress.*`). Direct file host: `storage.dictybase.dev`.

> [!WARNING]
> **PROD — `dcr-kube1` (Gateway, namespace `prod`)**
> Public route lives in `gateway/Pulumi.dcr-kube1.yaml` (`routes.filestash.*`). Direct file host: `storage.dictycr.org`.

**Status**: Production procedure. Unconfigured stack files hold `<...>` placeholders and `backup.maxAgeHours: 0`. Validation rejects both until you complete [3. Set the Stack Values](#3-set-the-stack-values).

![Filestash Deploy Workflow](reference/filestash/filestash-deploy-workflow.png)

## Table of Contents

- [Quick Reference](#quick-reference)
- [1. Initialize or Scaffold the Stacks](#1-initialize-or-scaffold-the-stacks)
- [2. Build the Plugin Bundle](#2-build-the-plugin-bundle)
- [3. Set the Stack Values](#3-set-the-stack-values)
- [4. Store the Admin Password and CONFIG_SECRET](#4-store-the-admin-password-and-config_secret)
- [5. Create the Buckets and Users](#5-create-the-buckets-and-users)
- [6. Deploy with the Route Off](#6-deploy-with-the-route-off)
- [7. Configure and Deploy the State Backup](#7-configure-and-deploy-the-state-backup)
- [8. Turn On the Public Route](#8-turn-on-the-public-route)
- [9. Configure SMTP in the Admin Console](#9-configure-smtp-in-the-admin-console)
- [10. Make the downloads Bucket Public](#10-make-the-downloads-bucket-public)
- [11. Run the Isolation and Public Tests](#11-run-the-isolation-and-public-tests)
- [12. Do a Restore Test](#12-do-a-restore-test)
- [13. Upgrade and Roll Back](#13-upgrade-and-roll-back)
- [14. Teardown](#14-teardown)
- [15. Verify](#15-verify)
- [16. Next Step: Sharing and Managing Files](#16-next-step-sharing-and-managing-files)
- [17. Troubleshooting](#17-troubleshooting)
- [18. Related Documents](#18-related-documents)

---

## Quick Reference

For experienced users. Full details are in the sections below.

| Intent | Sections |
|---|---|
| First rollout on a cluster | 1 to 12, 15, then [Sharing Guide](filestash-sharing.md) |
| Recover lost or damaged state | 12 (`--in-place yes`) |
| Upgrade Filestash | 13 |
| Day-to-day sharing, upload links, and publishing | [Filestash Sharing and File Management](filestash-sharing.md) |

```bash
# Enter the cluster environment first
just cluster-env --env <env> --cluster <cluster>

# 1. Initialize both backend stacks (experiments and dcr-kube1; use scaffold-filestash-stack on a new cluster)
just gcp-pulumi new-stack --folder filestash
just gcp-pulumi new-stack --folder filestash-backup
# 2. Build and push the plugin bundle once (experiments only; reuse tag and digest on dcr-kube1)
just filestash build-plugins --tag "$(date +%Y.%m.%d)"
# 3. Set the host, recovery point target, and plugin pins from step 2
just gcp-pulumi set-config --folder filestash --key properties.applicationURL --value https://<filestash-host>
just gcp-pulumi set-config --folder filestash --key properties.backup.maxAgeHours --value <hours>
just gcp-pulumi set-config --folder filestash --key properties.plugins.image.tag --value <tag>
just gcp-pulumi set-config --folder filestash --key properties.plugins.image.digest --value sha256:<digest>
# 4. Admin password (hidden prompt) and CONFIG_SECRET, encrypted in the stack file
just filestash create-secret
# 5. Buckets and the four MinIO users
just filestash create-buckets
just filestash create-users
# 6. Deploy (route off)
just filestash deploy
# 7. State backup (configure-backup uses credentials/<project>/sa-manager.json)
just filestash configure-backup
just filestash deploy-backup
just filestash backup-now
# 8a. DEV (experiments): enable nginx Ingress
just gcp-pulumi set-config --folder filestash --key properties.ingress.hosts.0 --value <filestash-host>
just gcp-pulumi set-config --folder filestash --key properties.ingress.enabled --value true
just filestash deploy
# 8b. PROD (dcr-kube1): enable Gateway route
just gcp-pulumi set-config --folder gateway --key properties.routes.filestash.hosts.0 --value <filestash-host>
just gcp-pulumi set-config --folder gateway --key properties.routes.filestash.enabled --value true
just gateway deploy
# 8c. After the DNS A record resolves, from a host outside the cluster
just filestash probe-admin --host <filestash-host>
# 9. Admin console (SMTP setup)
just filestash admin
# 10. Public read on downloads
just filestash publish-bucket
# 11. After creating links and publishing one test file (see Sharing Guide)
just filestash probe-public --host <minio-host> --key <dataset>/<file>
just filestash audit-shares
# 12. Restore test
just filestash restore-state --target-namespace filestash-restore-test
just filestash restore-cleanup --target-namespace filestash-restore-test
# 15. Verify
just filestash verify
```

Optional steps:

```bash
# 1. Scaffold stack files and backend stacks (a new cluster with no Pulumi.<stack>.yaml)
just gcp-pulumi scaffold-filestash-stack --state-size 5Gi --host <filestash-host>
# 12. Disaster recovery (destructive)
just filestash list-snapshots
just filestash restore-state --in-place yes --snapshot <id>
# 13. Upgrade, and roll back
just filestash upgrade --tag <tag> --digest sha256:<digest>
just filestash rollback
# 14. Teardown (destructive: deletes every share link)
just filestash teardown --delete-pvc yes
```

---

**Everything below runs inside the cluster-env sub-shell.**

- Enter it with `just cluster-env --env <env> --cluster <cluster>`. The sub-shell exports `PULUMI_STACK`, `PULUMI_BACKEND_URL`, `PULUMI_GCP_CREDENTIALS`, `PROJECT_ID`, and `KUBECONFIG`.
- Recipes default `--stack` to `$PULUMI_STACK` and `--namespace` to `properties.namespace` in `filestash/Pulumi.<stack>.yaml`.
- Outside the sub-shell, recipes fail with `Error: no stack name`.
- Commit `filestash/Pulumi.<stack>.yaml` and `filestash-backup/Pulumi.<stack>.yaml` after each step that changes them. The encrypted values in them are the only copy.

## 1. Initialize or Scaffold the Stacks

Initialize the two Pulumi stacks in the GCS backend before you run `set-config`. If Git has `Pulumi.<stack>.yaml` (`experiments` and `dcr-kube1`), run `new-stack`. On a new cluster with no stack files, run `scaffold-filestash-stack`.
→ [Stack initialization details](reference/filestash/install.md#initialize-or-scaffold-the-stacks)

```bash
# On experiments and dcr-kube1 (do not run scaffold-filestash-stack)
just gcp-pulumi new-stack --folder filestash
just gcp-pulumi new-stack --folder filestash-backup

# On a new cluster with no Pulumi.<stack>.yaml
just gcp-pulumi scaffold-filestash-stack --state-size 5Gi --host <filestash-host>
```

---

## 2. Build the Plugin Bundle

Build and push the plugin bundle once with today's date as its tag. On `dcr-kube1`, do not run this step again. Reuse the tag and digest from `experiments`.
→ [Plugin bundle details](reference/filestash/plugins.md#just-filestash-build-plugins)

```bash
just filestash build-plugins --tag "$(date +%Y.%m.%d)"
```

---

## 3. Set the Stack Values

Replace each `<...>` placeholder and set the recovery point target (`backup.maxAgeHours`, larger than 4, for example `6`). Use the tag and `sha256:` digest from step 2. The route host comes later, in [8. Turn On the Public Route](#8-turn-on-the-public-route).
→ [Placeholders for each cluster](reference/filestash/install.md#stack-values-to-set)

```bash
just gcp-pulumi set-config --folder filestash --key properties.applicationURL --value https://<filestash-host>
just gcp-pulumi set-config --folder filestash --key properties.backup.maxAgeHours --value <hours>
just gcp-pulumi set-config --folder filestash --key properties.plugins.image.tag --value <tag>
just gcp-pulumi set-config --folder filestash --key properties.plugins.image.digest --value sha256:<digest>
```

---

## 4. Store the Admin Password and CONFIG_SECRET

Store the bcrypt hash of the admin password and a random `CONFIG_SECRET` as encrypted values in the stack file. A second run keeps `CONFIG_SECRET`.
→ [Install details](reference/filestash/install.md#just-filestash-create-secret)

```bash
just filestash create-secret
```

---

## 5. Create the Buckets and Users

Create the private bucket `uploads`, the bucket `downloads`, and the MinIO users `filestash-intake`, `filestash-public`, `filestash-operator`, and `filestash-publisher`. The keys go into the stack file, encrypted.
→ [Users and policies](reference/filestash/users-and-policies.md)

```bash
just filestash create-buckets
just filestash create-users
```

---

## 6. Deploy with the Route Off

Deploy Filestash, its state PVC, and Secrets `filestash` and `filestash-users` from the stack values. The Gateway route and the Ingress stay off until [8. Turn On the Public Route](#8-turn-on-the-public-route).
→ [Install details](reference/filestash/install.md#just-filestash-deploy)

```bash
just filestash deploy
```

---

## 7. Configure and Deploy the State Backup

`configure-backup` makes the backup service account and its key with `credentials/<project>/sa-manager.json`. Then deploy the bucket and CronJob, and make the first snapshot. Filestash stays up during each backup.
→ [Backup and restore](reference/filestash/backup-restore.md)

```bash
just filestash configure-backup
just filestash deploy-backup
just filestash backup-now
```

---

## 8. Turn On the Public Route

Filestash accepts logins and share links only at the `applicationURL` host. Set the route to ON for your cluster. Add the DNS `A` record, wait for TLS, then run `probe-admin` externally. If the probe fails, set the route to OFF.
→ [Admin access and route](reference/filestash/admin-access.md#dns-sequence)

> [!NOTE]
> **DEV — `experiments` (nginx Ingress in the `filestash` stack)**

```bash
just gcp-pulumi set-config --folder filestash --key properties.ingress.hosts.0 --value <filestash-host>
just gcp-pulumi set-config --folder filestash --key properties.ingress.enabled --value true
just filestash deploy
```

---

> [!WARNING]
> **PROD — `dcr-kube1` (Gateway route in the `gateway` stack)**

```bash
just gcp-pulumi set-config --folder gateway --key properties.routes.filestash.hosts.0 --value <filestash-host>
just gcp-pulumi set-config --folder gateway --key properties.routes.filestash.enabled --value true
just gateway deploy
```

---

**On all clusters, after the DNS `A` record resolves, from a host outside the cluster:**

```bash
just filestash probe-admin --host <filestash-host>
```

---

## 9. Configure SMTP in the Admin Console

Open the admin console at `http://localhost:8334/admin` through the port-forward and log in with the admin password from step 4. Set the `email` fields (server, port `587`, username, password, and from) so upload links can send verification codes.
→ [Admin console and SMTP details](reference/filestash/admin-access.md#smtp)

```bash
just filestash admin
```

---

## 10. Make the downloads Bucket Public

Set anonymous `s3:GetObject` on `downloads/*`. Anonymous list stays denied, and `uploads` stays private.
→ [Users and policies](reference/filestash/users-and-policies.md#bucket-policy)

```bash
just filestash publish-bucket
```

---

## 11. Run the Isolation and Public Tests

Follow [Filestash Sharing and File Management](filestash-sharing.md) to make the public link, make two test upload links, upload a test file, and publish it. Do the isolation checks and delete both test links. Then run `probe-public` externally and `audit-shares`.
→ [Isolation tests](reference/filestash/first-run.md#isolation-tests) · [Public probe](reference/filestash/operations.md#just-filestash-probe-public)

> [!NOTE]
> **DEV — `experiments`**: pass `--host storage.dictybase.dev`

> [!WARNING]
> **PROD — `dcr-kube1`**: pass `--host storage.dictycr.org`

```bash
just filestash probe-public --host <minio-host> --key <dataset>/<file>
just filestash audit-shares
```

---

## 12. Do a Restore Test

Restore the newest snapshot into a new namespace with no egress for Filestash. Examine the restored state. Then delete the namespace. For disaster recovery, use `--in-place yes`.
→ [Backup and restore](reference/filestash/backup-restore.md#just-filestash-restore-state)

```bash
just filestash restore-state --target-namespace filestash-restore-test
just filestash restore-cleanup --target-namespace filestash-restore-test
```

---

## 13. Upgrade and Roll Back

**Optional.** Upgrade makes a snapshot first, prints its id, and saves the current image. Run `rollback` only when the new release fails.
→ [Upgrade](reference/filestash/operations.md#just-filestash-upgrade) · [Rollback](reference/filestash/operations.md#just-filestash-rollback)

```bash
just filestash upgrade --tag <tag> --digest sha256:<digest>
just filestash rollback
```

---

## 14. Teardown

**Destructive.** Deletes the state PVC: `config.json` and every share link. The buckets and the restic snapshots stay.
→ [Operations](reference/filestash/operations.md#just-filestash-teardown)

```bash
just filestash teardown --delete-pvc yes
```

---

## 15. Verify

Read-only checks: rollout, PVC use, plugins, browser shell off, and bucket policies. Also snapshot age, the backup Secret, and the Velero label on the state PVC.
→ [Verify details](reference/filestash/verify.md)

```bash
just filestash verify
```

---

## 16. Next Step: Sharing and Managing Files

Cluster setup is complete. Go to [Filestash Sharing and File Management](filestash-sharing.md) to log in, make public and collaborator links, review uploads, publish or remove files, and revoke links.

---

## 17. Troubleshooting

→ [Full troubleshooting table](reference/filestash/troubleshooting.md)

---

## 18. Related Documents

- [Filestash Sharing and File Management](filestash-sharing.md)
- [Design](plans/2026-11-17-filestash-design.md), [implementation plan](plans/2026-11-17-filestash-implementation.md), and [ADR 0001](adr/0001-filestash-state-backup-with-restic.md)
- [Glossary](../GLOSSARY.md)
- [First rollout order](reference/filestash/first-run.md)
- [Install details](reference/filestash/install.md)
- [Users and policies](reference/filestash/users-and-policies.md)
- [Plugin details](reference/filestash/plugins.md)
- [Admin access and route](reference/filestash/admin-access.md)
- [Backup and restore](reference/filestash/backup-restore.md)
- [Operations](reference/filestash/operations.md)
- [Verify details](reference/filestash/verify.md)
- [Image facts](reference/filestash/image-facts.md)
- [MinIO Deploy Guide](minio-deploy.md) and [Gateway Deploy Guide](gateway-deploy.md)
