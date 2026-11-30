# ArangoDB Data Import Details

Back to: [ArangoDB Deploy Guide](../../arangodb-deploy.md)

> **Production first load is not a loader.** It is the cross-project restic bootstrap in [deploy guide §4](../../arangodb-deploy.md#4-import-data), which restores a pinned snapshot from another GCP project's bucket through the existing restore Job. This page documents the loader Jobs, which remain the fallback for data that is not available as a restic snapshot — and the exception case where one database was absent from the dump.
>
> Do not run loaders after a successful bootstrap: they would overwrite restored graphs.

## Prerequisites

- Cluster Ready
- Databases created
- Production object storage configured

> **Only `load-uniprot-mapping` has a `Pulumi.dcr-kube1.yaml` in this repo.** The other loaders have only `Pulumi.experiments.yaml` / `Pulumi.dev.yaml` / `Pulumi.staging.yaml`. Author the production stack config first; the recipe refuses to run without it.

## Graph Dumps (arangodb-dataloader)

Imports MinIO `export/chado` → `chado`, `export/cgm_ddb` → `cgm_ddb`.

- Namespace: `prod`
- Host: from [cluster step](cluster.md)
- Prefer `stateless-web` pool; add database toleration only if Job must sit on `stateful-db`

```bash
just arangodb deploy-loader --folder arangodb-dataloader
```

## Content

```bash
just arangodb deploy-loader --folder load-content-from-s3
```

`load-content-from-s3` has no `Pulumi.dcr-kube1.yaml` config.

The same recipe also applies `load-uniprot-mapping`. That loader writes to Redis, not to ArangoDB. Refer to [UniProt mapping details](../redis/uniprot-mapping.md).

## Recipe Behavior

1. Checks `<folder>/Pulumi.yaml` and `<folder>/Pulumi.<stack>.yaml` both exist
2. Reads `properties.namespace` from the stack file. A different `--namespace` stops the recipe before any change
3. Runs `ensure-stack` → `preview` → `create-resource`
4. Lists the Jobs in the namespace of the stack file

### Flags

| Flag | Required | Description |
|------|----------|-------------|
| `--folder` | Yes | Loader project directory |
| `--stack` | No | From `$PULUMI_STACK` or explicit, no `dev` fallback |
| `--namespace` | No | From `properties.namespace` of the stack file. A mismatch fails |

### Current State

Exits with a "does not exist" error because `arangodb-dataloader/Pulumi.dcr-kube1.yaml` does not exist.

### Job Monitoring

Does not wait on import Job — run times vary by dataset:
```bash
kubectl logs -n prod job/<name> -f
```
