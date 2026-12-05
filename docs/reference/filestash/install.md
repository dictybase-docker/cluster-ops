# Filestash Install Details

Back to: [Filestash Deploy Guide](../../filestash-deploy.md)

## Table of Contents

- [Resources](#resources)
- [Stack Keys](#stack-keys)
- [Stack Values to Set](#stack-values-to-set)
- [State Disk Size](#state-disk-size)
- [Initialize or Scaffold the Stacks](#initialize-or-scaffold-the-stacks)
- [just gcp-pulumi new-stack](#just-gcp-pulumi-new-stack)
- [just gcp-pulumi scaffold-filestash-stack](#just-gcp-pulumi-scaffold-filestash-stack)
- [just filestash create-secret](#just-filestash-create-secret)
- [just filestash check](#just-filestash-check)
- [just filestash deploy](#just-filestash-deploy)

## Resources

The stack creates these resources in `properties.namespace`. Each has the label `app.kubernetes.io/name=filestash`.

| Kind | Name | Notes |
|---|---|---|
| Deployment | `filestash` | One replica, strategy `Recreate`, user 1000. Init containers `plugins`, then `seed`. |
| Service | `filestash` | ClusterIP, port `8334`. |
| PersistentVolumeClaim | `filestash-state` | `/app/data/state`: `config.json`, SQLite files, plugins, logs. Label `velero.io/exclude-from-backup=true`. |
| ConfigMap | `filestash-seed` | First-start `config.json`. |
| Secret | `filestash` | `ADMIN_PASSWORD`, `CONFIG_SECRET`, from the encrypted stack values. |
| Secret | `filestash-users` | `<role>AccessKey`, `<role>SecretKey` for the four roles, from the encrypted stack values. |
| Ingress | `filestash`, `filestash-admin-block` | Only when `ingress.enabled` is `true`. |

The `seed` init container copies `filestash-seed` to `config/config.json` only when that file does not exist. After the first start, the admin console owns `config.json`. The seed has one S3 connection with pinned `type`, `label`, `endpoint`, and `region`, and no keys. A login form with a changed endpoint fails. The seed also sets `general.force_ssl=true` (`https://` share links), `features.server.console_enable=false`, `features.search.explore_timeout=5`, and `log.telemetry=false`.

`/app/data/cache` is an `emptyDir` with the limit `cacheSizeLimit`.

## Stack Keys

Key prefix: `filestash:properties`.

| Key | Required | Default | Notes |
|---|---|---|---|
| `namespace` | Yes | none | From `config/clusters/<cluster>.yaml`. |
| `applicationURL` | Yes | none | `https://<filestash-host>`. Filestash builds share URLs from it. The deployment gives Filestash only the host in `APPLICATION_URL`, because Filestash adds the scheme itself. |
| `image.name` / `image.tag` / `image.digest` | tag, digest | `machines/filestash` | The vendor publishes only `latest`. The digest is the pin. |
| `name` | No | `filestash` | Validation rejects any other value: the recipes and manifests use the fixed names. |
| `secretName` | No | `filestash` | Keys `ADMIN_PASSWORD`, `CONFIG_SECRET`. Validation rejects any other value. |
| `storage.size` | Yes | none | At least `1Gi`. Refer to [State Disk Size](#state-disk-size). |
| `storage.storageClass` | No | `dictycr-balanced` | |
| `cacheSizeLimit` | No | `2Gi` | |
| `s3.endpoint` / `s3.region` / `s3.label` | endpoint | `us-east-1`, `dictycr-minio` | `http://minio.<namespace>.svc.cluster.local:9000`. |
| `ingress.enabled` | No | `false` | Set `true` at the route step, only on a cluster with no Gateway stack. |
| `ingress.hosts` / `ingress.tlsSecret` / `ingress.label` | When enabled | class `nginx` | The kcert label `kcert.dev/ingress: managed` issues the certificate. |
| `plugins.image.name` / `.tag` / `.digest` | Yes | none | From `just filestash build-plugins`. |
| `backup.maxAgeHours` | Yes | none | Recovery point target in hours. `verify` fails when the newest successful snapshot is older. |
| `secrets.adminPasswordHash` / `secrets.configSecret` | Yes | none | Encrypted. Set by `create-secret`. |
| `users.<role>.accessKey` / `users.<role>.secretKey` | Yes | none | For `intake`, `public`, `operator`, `publisher`. The secret key is encrypted. Set by `create-users`. |
| `previousImage.*` | No | none | Written by `upgrade`, read by `rollback`. |

Validation reports `<...>` placeholders first, then invalid values. The error names each field.

## Stack Values to Set

The committed stack files hold `<...>` placeholders and `backup.maxAgeHours: 0`.
Validation reports the placeholders first, for example
`filestash:properties contains placeholder in applicationURL, plugins.image.tag, plugins.image.digest`.
Then it reports invalid values, for example
`filestash:properties is invalid in backup.maxAgeHours`.

Set each value with
`just gcp-pulumi set-config --folder <folder> --key properties.<key> --value <value>`.
If the backend stack is not in GCS, run `just gcp-pulumi new-stack --folder filestash` first.
Without the backend stack, `set-config` fails with
`error: no stack named '<stack>' found`.
Commit the stack file after each change.

| Folder and key | Committed value | Set it to | When |
|---|---|---|---|
| `filestash` `applicationURL` | `https://<filestash-host>` | `https://` and the public Filestash host. Filestash builds share URLs from it. | Before the first `deploy` |
| `filestash` `backup.maxAgeHours` | `0` | Hours, larger than the 4-hour schedule, for example `6` | Before the first `deploy` |
| `filestash` `plugins.image.tag` | `<plugins-tag>` | The tag that `build-plugins` prints | Before the first `deploy` |
| `filestash` `plugins.image.digest` | `<plugins-digest>` | The `sha256:` digest that `build-plugins` prints | Before the first `deploy` |
| `filestash` `ingress.hosts.0` | `<filestash-host>` (`experiments` only) | The public Filestash host | Route step, together with `ingress.enabled=true` |
| `gateway` `routes.filestash.hosts.0` | `<filestash-host>` (`dcr-kube1` only) | The public Filestash host | Route step, together with `routes.filestash.enabled=true` |

Validation ignores the two route hosts while their route is off. With the
route on, a placeholder host stops the deploy. On a new cluster,
`scaffold-filestash-stack --host` writes the host into `applicationURL` and
`ingress.hosts`.

`create-secret` and `create-users` set the encrypted values. Never edit them by hand.

## State Disk Size

The stack file sets `storage.size`. The code has no default. The values are `5Gi` on `dcr-kube1` and `2Gi` on `experiments`. MinIO holds the uploaded and published files, not this PVC. The PVC holds the plugin ZIP files (approximately 100 MB without `office`), the SQLite files, and the logs.

`verify` fails when the PVC is more than 80% full. To increase the PVC size, run `just filestash resize-state --size <quantity>`. A PVC cannot decrease in size.

## Initialize or Scaffold the Stacks

A Pulumi stack has two parts:

- **Stack configuration files in Git:** `filestash/Pulumi.<stack>.yaml` and `filestash-backup/Pulumi.<stack>.yaml`. They hold the keys and KMS-encrypted values for the cluster.
- **Backend stacks in GCS:** state records in `gs://pulumi-state-<project-id>` (from `pulumi_state` in `config/clusters/<cluster>.yaml`).

`just gcp-pulumi set-config` selects the backend stack before it writes a key. If the stack file is in Git but the backend stack is not in GCS, `set-config` fails with `error: no stack named '<stack>' found`.

Select the recipe for your cluster from this table:

| Cluster | Stack files in Git | Recipe to run |
|---|---|---|
| `experiments`, `dcr-kube1` | Committed in `filestash/` and `filestash-backup/` | `just gcp-pulumi new-stack --folder filestash` and `just gcp-pulumi new-stack --folder filestash-backup` |
| New cluster | None | `just gcp-pulumi scaffold-filestash-stack --state-size <quantity> --host <filestash-host>` |

Do not run `scaffold-filestash-stack` to initialize backend stacks on `experiments` or `dcr-kube1`. When a stack file has a `config:` block, `scaffold-filestash-stack` keeps the file and stops. It does not run `pulumi stack init`.

## just gcp-pulumi new-stack

### What It Does

Initializes a Pulumi stack in the GCS backend for a project folder that has `Pulumi.<stack>.yaml` in Git. The recipe keeps all keys in the file. Run it for the two projects on `experiments` and `dcr-kube1` before `set-config`:

```bash
just gcp-pulumi new-stack --folder filestash
just gcp-pulumi new-stack --folder filestash-backup
```

### Behavior

1. Resolves the stack name from `--stack`, or from `$PULUMI_STACK` in the `cluster-env` shell (or `dev`).
2. Reads the GCS backend URL (`pulumi_state`) and KMS secrets provider (`kms_secrets_provider`) from the entry in `config/clusters/<cluster>.yaml` with the same `stack`. If the stack is not in the cluster registry, the recipe uses `PULUMI_BACKEND_URL` and `PULUMI_SECRET_PROVIDER`.
3. Creates the stack in the GCS backend with the KMS secrets provider. If the stack is in the backend, the recipe selects it.
4. Keeps all keys in `Pulumi.<stack>.yaml`. You can safely run `new-stack` again on an initialized stack. The recipe prints `stack <stack> ready in <folder>`.

### Flags

| Flag | Required | Default | Notes |
|---|---|---|---|
| `--folder` (`-f`) | Yes | none | Pulumi project folder: `filestash` or `filestash-backup`. |
| `--stack` (`-s`) | No | `$PULUMI_STACK` (or `dev`) | The recipe reads the entry with the same `stack` in `config/clusters/`. If there is no entry, it uses `PULUMI_BACKEND_URL` and `PULUMI_SECRET_PROVIDER`. |

## just gcp-pulumi scaffold-filestash-stack

### What It Does

Writes `filestash/Pulumi.<stack>.yaml` and `filestash-backup/Pulumi.<stack>.yaml` from `config/templates/filestash-stack.yaml.tmpl`, `config/templates/filestash-backup-stack.yaml.tmpl`, and the cluster registry. It also initializes the two stacks with the registry KMS secrets provider. Use it only for a new cluster that has no committed stack files.

### Behavior

1. Resolves the stack, and fails without `--state-size`.
2. Reads `namespace`, `kms_secrets_provider`, and `gcp_project` from the registry entry with the same `stack`.
3. Examines each stack file for a `config:` block. If a file has a `config:` block, the recipe keeps the file and does not run `pulumi stack init` for it.
4. Writes `ingress.enabled: false` on each cluster. It prints the public route mode: a Gateway route if the repository has `gateway/Pulumi.<stack>.yaml`, or the nginx Ingress. The route step sets the route to ON.
5. Writes the backup bucket `restic-filestash-backup-<gcp_project>`.
6. Runs `pulumi stack init` with the KMS provider for each new file that the recipe writes. Step 3 keeps committed files and does not initialize their stacks. To initialize backend stacks on `experiments` and `dcr-kube1`, run [`just gcp-pulumi new-stack`](#just-gcp-pulumi-new-stack).

### Flags

| Flag | Required | Default | Notes |
|---|---|---|---|
| `--state-size` | Yes | none | `Mi`, `Gi`, or `Ti`. |
| `--host` | No | `<filestash-host>` | Sets `applicationURL` and `ingress.hosts`. |
| `--stack` | No | `$PULUMI_STACK` | Must equal the `stack` of an entry in `config/clusters/`. |

## just filestash create-secret

### What It Does

Stores `secrets.configSecret` and `secrets.adminPasswordHash` as KMS-encrypted values in `filestash/Pulumi.<stack>.yaml`. `deploy` makes Secret `filestash` from them.

### Behavior

1. Selects the stack, or creates it with the registry KMS secrets provider. No encrypted value goes into a stack without that provider.
2. Keeps `secrets.configSecret` when the stack has it. When it is missing but `pvc/filestash-state` exists, the recipe stops. Restore the stack file from Git in that case. Otherwise the recipe stores a random 32-character value.
3. Reads the admin password from a hidden prompt. It needs at least 12 characters.
4. Makes a bcrypt hash with `htpasswd -niBC 10`. Filestash rejects a plaintext `ADMIN_PASSWORD`.
5. Stores the hash. Each value goes to Pulumi on standard input, never in the process arguments.

**Do not change `CONFIG_SECRET`.** It encrypts the secret fields in `config.json`. A new value breaks them. Commit the stack file after the run.

### Flags

| Flag | Required | Default | Notes |
|---|---|---|---|
| `--stack` | No | `$PULUMI_STACK` | |
| `--namespace` | No | `properties.namespace` | A value that differs from the stack file stops the recipe. |

## just filestash check

### What It Does

Read-only preflight. `deploy` runs it first.

### Behavior

1. Makes sure that the namespace is in the cluster.
2. Makes sure that the stack file has `secrets.adminPasswordHash` and `secrets.configSecret`. If not, it prints `run: just filestash create-secret`.
3. Makes sure that the stack file has the secret key of each of the four roles. If not, it prints `run: just filestash create-users`.
4. Makes sure that Secret `minio-root` and Service `minio` are in the namespace.

### Flags

| Flag | Required | Default | Notes |
|---|---|---|---|
| `--stack` | No | `$PULUMI_STACK` | |
| `--namespace` | No | `properties.namespace` | A value that differs from the stack file stops the recipe. |

## just filestash deploy

### What It Does

Deploys the `filestash` stack and waits for the rollout.

### Behavior

1. Runs `check`.
2. Selects the stack, or initializes it from the committed file.
3. Runs `pulumi up` on `filestash/`. Validation stops a stack file with placeholders or invalid values.
4. Waits for `deployment/filestash`.

### Flags

| Flag | Required | Default | Notes |
|---|---|---|---|
| `--timeout` | No | `300s` | Rollout wait. |
| `--stack` | No | `$PULUMI_STACK` | |
| `--namespace` | No | `properties.namespace` | A value that differs from the stack file stops the recipe. |
