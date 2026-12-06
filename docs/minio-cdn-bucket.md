# Public CDN Bucket on Production MinIO

Procedure to make a MinIO bucket a public origin for release files that a GitHub workflow publishes. The examples use the `widgets` bucket for `dictyBase/dcr-widgets` on `dcr-kube1`, at `https://storage.dictycr.org`.

**Status**: Production procedure, not in use. We configured the `widgets` bucket on `dcr-kube1` on 2026-12-06 and removed it on the same day. No bucket uses this procedure now.

![MinIO CDN Bucket Workflow](reference/minio/minio-cdn-bucket-workflow.png)

## Table of Contents

- [Quick Reference](#quick-reference)
- [1. Prerequisites](#1-prerequisites)
- [2. Configure the Bucket](#2-configure-the-bucket)
- [3. Rotate the CI Secret Key](#3-rotate-the-ci-secret-key)
- [4. Verify](#4-verify)
- [5. Troubleshooting](#5-troubleshooting)
- [6. Related Documents](#6-related-documents)

---

## Quick Reference

For experienced users. Full details are in the sections below.

```bash
# Enter cluster environment first
just cluster-env --env prod --cluster dcr-kube1

# 2. Configure bucket, policies, CI user, and GitHub variables and secrets
just minio configure-cdn-bucket \
  --bucket widgets \
  --repo dictyBase/dcr-widgets \
  --endpoint https://storage.dictycr.org

# 4. Verify through the public endpoint
just minio verify-cdn-bucket \
  --bucket widgets \
  --repo dictyBase/dcr-widgets \
  --endpoint https://storage.dictycr.org
```

Optional step:
```bash
# 3. Give the CI user a new secret key
just minio configure-cdn-bucket \
  --bucket widgets \
  --repo dictyBase/dcr-widgets \
  --endpoint https://storage.dictycr.org \
  --rotate-secret yes
```

---

**Everything below runs inside the cluster-env sub-shell.**

- Enter it with `just cluster-env --env prod --cluster <prod-cluster>`. The sub-shell exports `PULUMI_STACK` and `KUBECONFIG`.
- The recipes read the namespace from `properties.namespace` in `minio/Pulumi.<stack>.yaml`.
- Outside the sub-shell the recipes fail with `Error: no stack name`.

## 1. Prerequisites

MinIO runs, and the gateway routes the public host to the `minio` Service on port 9000. The `gh` CLI has admin access to the GitHub repository.
→ [Prerequisites](reference/minio/cdn-bucket.md#prerequisites)

```bash
just minio verify
```

---

## 2. Configure the Bucket

Creates the bucket with version history, public object read without list, a write policy for this bucket only, and the CI user. Writes `MINIO_ENDPOINT`, `MINIO_BUCKET`, `MINIO_ACCESS_KEY`, and `MINIO_SECRET_KEY` to the GitHub repository. A rerun keeps the secret key of a CI user that exists.
→ [Configure details](reference/minio/cdn-bucket.md#configure-cdn-bucket) · [dcr-kube1 record](reference/minio/cdn-bucket.md#dcr-kube1-setup-record)

```bash
just minio configure-cdn-bucket \
  --bucket widgets \
  --repo dictyBase/dcr-widgets \
  --endpoint https://storage.dictycr.org
```

---

## 3. Rotate the CI Secret Key

**Optional. Run this step only to replace a lost or exposed key.** The recipe writes the new key to GitHub first, then to MinIO.
→ [Rotation details](reference/minio/cdn-bucket.md#rotation)

```bash
just minio configure-cdn-bucket \
  --bucket widgets \
  --repo dictyBase/dcr-widgets \
  --endpoint https://storage.dictycr.org \
  --rotate-secret yes
```

---

## 4. Verify

Uploads a probe object, checks the public read, content type, CORS answer, list denial, version history, CI user policy, and GitHub settings. Removes the probe object on exit.
→ [Verify details](reference/minio/cdn-bucket.md#verify-cdn-bucket)

```bash
just minio verify-cdn-bucket \
  --bucket widgets \
  --repo dictyBase/dcr-widgets \
  --endpoint https://storage.dictycr.org
```

---

## 5. Troubleshooting

→ [Troubleshooting table](reference/minio/cdn-bucket.md#troubleshooting)

---

## 6. Related Documents

**Reference details for this guide:**
- [CDN bucket details](reference/minio/cdn-bucket.md)

**Other documentation:**
- MinIO install, backup, and restore: [`minio-deploy.md`](minio-deploy.md)
- Gateway route for the public host: [`gateway-deploy.md`](gateway-deploy.md#6-configure-the-minio-route)
