# Redis UniProt Mapping Details

Back to: [Redis Deploy Guide](../../redis-deploy.md)

## What It Does

The `load-uniprot-mapping` Job loads the UniProt to dictyBase gene mappings into Redis. The GraphQL server reads these mappings to find the UniProt ID of a gene. Then it gets the GO annotations of that UniProt ID from QuickGO.

The Job writes two Redis hashes:

| Hash | Field | Value | Approximate size |
|------|-------|-------|------------------|
| `GENE2UNIPROT/gene` | Gene ID or gene symbol | UniProt ID | 16,000 fields |
| `UNIPROT2NAME/uniprot` | UniProt ID | Gene ID | 12,000 fields |

## When to Run It

- Run it one time after you install a new Redis server.
- Run it again after you restore Redis from a snapshot that does not contain the two hashes.
- Run it again when you want the latest UniProt release data.

The Job only sets hash fields. Thus, you can run it again at any time. A new run overwrites the existing fields, but it does not remove mappings that UniProt no longer has.

If the hashes are missing, the GO annotation query of the GraphQL server fails with this error:

```text
no UniProt ID found for gene DDB_G0267382
```

## Command

```bash
just arangodb deploy-loader --folder load-uniprot-mapping
```

The recipe is in the `arangodb` module because it applies all the loader projects. This loader writes to Redis only.

## Behavior

1. The recipe makes sure that `load-uniprot-mapping/Pulumi.<stack>.yaml` exists.
2. The recipe creates or selects the Pulumi stack, shows a preview, and applies it.
3. Pulumi creates the Job `load-uniprot-mapping` in the namespace of the stack config.
4. The Job gets all *Dictyostelium discoideum* entries (taxon `44689`) from `https://rest.uniprot.org`, 500 entries for each page.
5. The Job writes the mappings of each page to the Redis Service `redis` in the same namespace. Kubernetes supplies the Redis address through the `REDIS_SERVICE_HOST` and `REDIS_SERVICE_PORT` variables.
6. Kubernetes deletes the completed Job after 10 minutes. The Job does not retry after a failure.

A full load takes approximately 30 seconds.

## Flags

| Flag | Required | Default | Notes |
|------|----------|---------|-------|
| `--folder` / `-f` | Yes | none | Use `load-uniprot-mapping` |
| `--stack` / `-s` | No | `$PULUMI_STACK` | The recipe stops if `Pulumi.<stack>.yaml` does not exist |
| `--namespace` / `-n` | No | `properties.namespace` of the stack file | A different value stops the recipe before any change |

## Stack Configuration

| Key | `dcr-kube1` | `experiments` |
|-----|-------------|---------------|
| `image.name` | `dictybase/modware-import` | `dictybase/modware-import` |
| `image.tag` | `develop-c84ebd1` | `develop-c84ebd1` |
| `namespace` | `prod` | `dev` |
| `logLevel` | `info` | `debug` |
| `runner.subcommand` | `uniprot-mappings` | `uniprot-mappings` |

## Requirements

- The Redis Service `redis` must be in the namespace of the stack config.
- The cluster must have outbound HTTPS access to `rest.uniprot.org`.
- The GO annotation query also needs outbound HTTPS access to `www.ebi.ac.uk`. EMBL-EBI can block a cluster egress IP. A block shows as `connection reset by peer` in the GraphQL server log.

## Verify

The `verify-uniprot` recipe reads the field count of the two hashes. Each count must be more than zero. The recipe changes nothing.

```bash
just redis verify-uniprot
```

| Flag | Required | Default | Notes |
|------|----------|---------|-------|
| `--stack` / `-s` | No | `$PULUMI_STACK` | Selects `load-uniprot-mapping/Pulumi.<stack>.yaml` |
| `--namespace` / `-n` | No | `properties.namespace` of the stack file | A different value stops the recipe |
| `--name` | No | `redis` | The Redis Deployment |

Then send a GO annotation query to the GraphQL server:

```bash
curl -s -H 'content-type: application/json' \
  -d '{"query":"{ geneOntologyAnnotation(gene:\"DDB_G0267382\"){ id go_term } }"}' \
  https://graphql.dictycr.org/graphql
```

The response must contain annotations and no `errors` field.
