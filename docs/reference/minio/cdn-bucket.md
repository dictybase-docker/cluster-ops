# MinIO CDN Bucket Details

Back to: [MinIO CDN Bucket Guide](../../minio-cdn-bucket.md)

## Table of Contents

- [What It Does](#what-it-does)
- [Prerequisites](#prerequisites)
- [configure-cdn-bucket](#configure-cdn-bucket)
- [Rotation](#rotation)
- [verify-cdn-bucket](#verify-cdn-bucket)
- [Access Model](#access-model)
- [dcr-kube1 Setup Record](#dcr-kube1-setup-record)
- [Limits](#limits)
- [Troubleshooting](#troubleshooting)

## What It Does

The two recipes make one MinIO bucket a public origin for release files. A GitHub workflow uploads the files with a CI user. Browsers download the files through the gateway with no credentials.

MinIO is an origin server, not a content delivery network. There is no edge cache. Each browser request goes to the cluster.

## Prerequisites

- The MinIO stack runs and `just minio verify` passes. Refer to the [MinIO Deploy Guide](../../minio-deploy.md).
- The gateway routes the public host to the `minio` Service on port 9000 with a valid TLS certificate. On `dcr-kube1`, the `minio` route in `gateway/Pulumi.dcr-kube1.yaml` lists `storage.dictycr.org`. Refer to the [Gateway Deploy Guide](../../gateway-deploy.md#6-configure-the-minio-route).
- The server CORS setting allows the origins that embed the files. On `dcr-kube1`, `mc admin config get <alias> api` shows `cors_allow_origin=*`. The recipes do not change this setting.
- The `gh` CLI is logged in with an account that can write Actions variables and secrets in the repository.
- The tools `mc`, `gh`, `jq`, `yq`, `curl`, and `openssl` are on `PATH`.

## configure-cdn-bucket

### Command

```bash
just minio configure-cdn-bucket \
  --bucket widgets \
  --repo dictyBase/dcr-widgets \
  --endpoint https://storage.dictycr.org
```

### Behavior

The recipe does all checks before the first change:

1. It checks the flags. The bucket must be a valid S3 name. The repository must be `owner/name`. The endpoint must be `https://<host>` with no path.
2. It reads the namespace from `properties.namespace` in `minio/Pulumi.<stack>.yaml`. A different `--namespace` value stops the recipe.
3. It confirms that `gh` can read the repository.
4. It confirms that `<endpoint>/minio/health/live` answers.
5. It reads the root credentials from Secret `minio-root`.

Then the recipe opens a port-forward to the `minio` Service and makes the changes:

6. It creates the bucket if the bucket does not exist (`mc mb --ignore-existing`).
7. It enables version history on the bucket.
8. It sets the anonymous policy to `s3:GetObject` on `<bucket>/*` only. Refer to [Access Model](#access-model).
9. It creates or replaces the policy `<bucket>-publish`.
10. If the CI user does not exist, it makes a 64-character random secret key. It writes `MINIO_ACCESS_KEY` and `MINIO_SECRET_KEY` to GitHub first, and then adds the user to MinIO.
11. If the CI user exists, it keeps the secret key and does not touch the two GitHub secrets.
12. It attaches `<bucket>-publish` to the CI user if the policy is not attached.
13. It writes the GitHub variables `MINIO_ENDPOINT` and `MINIO_BUCKET`.

The root credentials and the CI secret key go to `mc` and `gh` through the environment or stdin, never through command arguments. The recipe does not print the secret key. The `mc` configuration lives in a temporary directory, and the recipe deletes it on exit.

### Flags

| Flag | Required | Default | Notes |
| --- | --- | --- | --- |
| `--bucket` | Yes | none | Bucket name. It is the first path part of each public URL. |
| `--repo` | Yes | none | GitHub repository that publishes, as `owner/name`. |
| `--endpoint` | Yes | none | Public HTTPS URL of this MinIO. The recipe writes it to `MINIO_ENDPOINT`. |
| `--user` | No | `<bucket>-ci` | MinIO user name. For a MinIO user, the name is also the access key. |
| `--rotate-secret` | No | `no` | `yes` gives a user that exists a new secret key. |
| `--namespace` | No | `properties.namespace` | A value that does not match the stack config stops the recipe. |
| `--stack` | No | `$PULUMI_STACK` | Pulumi stack of the `minio` project. |
| `--secret` | No | `minio-root` | Secret with the root credentials. |

### GitHub Settings

| Name | Kind | Value |
| --- | --- | --- |
| `MINIO_ENDPOINT` | Variable | The `--endpoint` value |
| `MINIO_BUCKET` | Variable | The `--bucket` value |
| `MINIO_ACCESS_KEY` | Secret | The CI user name, for example `widgets-ci` |
| `MINIO_SECRET_KEY` | Secret | The CI secret key. Nobody can read it back from GitHub. |

## Rotation

Run `configure-cdn-bucket` with `--rotate-secret yes`. The recipe writes the new secret key to GitHub first, and then updates the MinIO user. A release that runs between the two steps fails, so do not rotate during a release.

The old secret key stops when MinIO accepts the new key. If you need the key on your computer for a manual upload, rotate it. The recipe does not show the key, so use the MinIO root alias for a manual upload.

## verify-cdn-bucket

### Command

```bash
just minio verify-cdn-bucket \
  --bucket widgets \
  --repo dictyBase/dcr-widgets \
  --endpoint https://storage.dictycr.org
```

### Behavior

1. The recipe uploads `_verify/probe-<UTC time>.js` with the root credentials through the public endpoint.
2. It checks that an anonymous GET of the probe returns 200.
3. It checks the header `content-type: application/javascript`.
4. It sends an `Origin` header and checks for `access-control-allow-origin`.
5. It checks that an anonymous list of the bucket returns 403.
6. It checks that version history is enabled.
7. It checks that the CI user has the policy `<bucket>-publish`.
8. It checks the GitHub variables and that the two GitHub secrets exist.
9. It removes all versions under `_verify/` on exit.

The recipe exits with a non-zero code if one check fails. It does not check gzip compression, the gateway body size limit, or a real release upload.

### Flags

| Flag | Required | Default | Notes |
| --- | --- | --- | --- |
| `--bucket` | Yes | none | Bucket name. |
| `--repo` | Yes | none | GitHub repository, as `owner/name`. |
| `--endpoint` | Yes | none | Public HTTPS URL of this MinIO. |
| `--user` | No | `<bucket>-ci` | MinIO user name. |
| `--namespace` | No | `properties.namespace` | A value that does not match the stack config stops the recipe. |
| `--stack` | No | `$PULUMI_STACK` | Pulumi stack of the `minio` project. |
| `--secret` | No | `minio-root` | Secret with the root credentials. |

## Access Model

| Who | Permission | Scope |
| --- | --- | --- |
| Anonymous | `s3:GetObject` | `<bucket>/*` |
| CI user (`<bucket>-publish`) | `s3:PutObject`, `s3:GetObject`, `s3:DeleteObject` | `<bucket>/*` |
| CI user (`<bucket>-publish`) | `s3:ListBucket`, `s3:GetBucketLocation` | `<bucket>` |

The recipe does not use `mc anonymous set download`. That command also gives anonymous list access, and a list shows each version that you published.

Version history keeps old object versions after an overwrite or a delete. It does not stop an overwrite. The release workflow must refuse a version path that exists.

## dcr-kube1 Setup Record

On 2026-12-06 we configured the `widgets` bucket on `dcr-kube1` with raw `mc` and `gh` commands. The `configure-cdn-bucket` recipe does the same steps. The changes were:

1. We created the bucket `widgets` and enabled version history.
2. We set the anonymous policy to `s3:GetObject` on `widgets/*`.
3. We did not set a bucket CORS rule, because the server setting `cors_allow_origin=*` was already in place.
4. We created the policy `widgets-publish` and the user `widgets-ci`, and attached the policy to the user.
5. We set the four GitHub settings in `dictyBase/dcr-widgets`. `MINIO_ACCESS_KEY` is `widgets-ci`.
6. We uploaded a probe object as `widgets-ci`, checked it, and deleted it.

The secret key of `widgets-ci` went from `openssl` to GitHub and MinIO. The `mc` client kept it for a short time in a temporary configuration directory, and we deleted that directory. Nobody has a copy of the key. Use [Rotation](#rotation) if you need a new key.

Later on 2026-12-06 we removed the setup, because the widgets do not need our own origin. We did these steps:

1. We detached `widgets-publish` from `widgets-ci`, and removed the user and the policy.
2. We removed the bucket `widgets` with all its object versions (`mc rb --force`). The bucket held only probe objects.
3. We deleted `MINIO_ENDPOINT`, `MINIO_BUCKET`, `MINIO_ACCESS_KEY`, and `MINIO_SECRET_KEY` from `dictyBase/dcr-widgets`.

To configure the bucket again, run `configure-cdn-bucket`. The daily MinIO backup copies all buckets, so a new bucket is in the backup automatically. Refer to [Backup details](backup.md).

## Limits

- There is no edge cache and no second origin. If the cluster stops, each page that embeds a file loses the file.
- MinIO does not compress a response. Gzip in the gateway is not configured or verified.
- The workflow uses a static access key. Rotate it when a person who knows it leaves, or when a log shows it.

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| `Error: no stack name` | The shell is outside `just cluster-env`. | Enter the cluster-env sub-shell, or pass `--stack`. |
| `--namespace '<ns>' does not match properties.namespace` | The flag and the stack config differ. | Remove `--namespace`, or correct it. |
| `gh cannot read repository` | `gh` is not logged in, or the name is wrong. | Run `gh auth login`. Check `--repo`. |
| `/minio/health/live does not answer` | The gateway route, DNS, or certificate is not ready. | Refer to the [Gateway Deploy Guide](../../gateway-deploy.md#6-configure-the-minio-route). |
| `FAIL anonymous GET of an object returns 200` | The anonymous policy is missing. | Run `configure-cdn-bucket` again. |
| `FAIL anonymous list of the bucket returns 403` | Somebody set `mc anonymous set download` or `public`. | Run `configure-cdn-bucket` again. It replaces the anonymous policy. |
| `FAIL CORS answer has access-control-allow-origin` | The server CORS setting is missing. | Set `cors_allow_origin` with `mc admin config set <alias> api`, then restart MinIO. |
| `FAIL user <name> has policy <bucket>-publish` | The user or the policy attachment is missing. | Run `configure-cdn-bucket` again. |
| `FAIL GitHub secrets ... exist` | Somebody deleted a GitHub secret. | Run `configure-cdn-bucket` with `--rotate-secret yes`. |
| The release workflow fails with `SignatureDoesNotMatch` | The GitHub secret key and the MinIO key differ. | Run `configure-cdn-bucket` with `--rotate-secret yes`. |
