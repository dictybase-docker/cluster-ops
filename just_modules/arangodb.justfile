# ── private helpers ──────────────────────────────────────────────────────────

# Discovers the arangodb-single-* service name in a namespace
[group('arangodb')]
[no-cd]
_discover-arango-svc namespace="":
    #!/usr/bin/env bash
    set -euo pipefail
    NS={{ quote(namespace) }}
    if [[ -z "$NS" ]]; then
        NS=$(just arangodb _resolve-namespace)
    fi
    SVC=$(kubectl get svc -n "$NS" --no-headers \
        -o custom-columns=":metadata.name" \
        | grep "^arangodb-single-" | head -n1)
    if [[ -z "$SVC" ]]; then
        echo "Error: No service matching 'arangodb-single-*' found in namespace '{{ namespace }}'" >&2
        exit 1
    fi
    echo "$SVC"

# Resolve the Pulumi stack name, or fail. Never falls back to "dev" — every
# production recipe routes through this so a missing cluster env cannot
# silently target the lab stack.
# Usage: STACK=$(just arangodb _require-stack [--stack <name>])
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK)")]
[group('arangodb')]
[no-cd]
_require-stack stack="":
    #!/usr/bin/env bash
    set -euo pipefail
    STACK="{{ stack }}"
    if [[ -z "$STACK" ]]; then
        STACK="${PULUMI_STACK:-}"
    fi
    if [[ -z "$STACK" ]]; then
        echo "Error: no stack name — set PULUMI_STACK (via cluster env) or pass --stack." >&2
        exit 1
    fi
    echo "$STACK"

# Resolve the ArangoDB namespace from properties.namespace of the stack config.
# Checks --folder first if given; otherwise probes arangodb-cluster,
# arangodb-single, arangodb-backup, and create-arangodb-databases in order.
# An explicit --namespace that does not match the stack config fails.
# Usage: NS=$(just arangodb _resolve-namespace [--namespace <ns>] [--stack <name>] [--folder <dir>])
[private]
[arg("namespace", long="namespace", short="n", help="Namespace (defaults to properties.namespace; a mismatch fails)")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK)")]
[arg("folder", long="folder", short="f", help="Pulumi project folder to read properties.namespace from (optional)")]
[no-cd]
_resolve-namespace namespace="" stack="" folder="":
    #!/usr/bin/env bash
    set -euo pipefail
    WANT_NS={{ quote(namespace) }}
    FOLDER={{ quote(folder) }}
    STACK=$(just arangodb _require-stack --stack {{ quote(stack) }})
    CFG=""
    PROJECT=""
    if [[ -n "$FOLDER" ]]; then
        CFG="$FOLDER/Pulumi.$STACK.yaml"
        if [[ ! -f "$CFG" ]]; then
            echo "Error: $CFG does not exist — pass --stack or enter 'just cluster-env'." >&2
            exit 1
        fi
        PROJECT=$(yq -r '.name' "$FOLDER/Pulumi.yaml")
    else
        for cand in arangodb-cluster arangodb-single arangodb-backup create-arangodb-databases; do
            if [[ -f "$cand/Pulumi.$STACK.yaml" ]]; then
                CFG="$cand/Pulumi.$STACK.yaml"
                PROJECT=$(yq -r '.name' "$cand/Pulumi.yaml")
                break
            fi
        done
        if [[ -z "$CFG" ]]; then
            echo "Error: no ArangoDB stack config found for stack '$STACK' — pass --stack or enter 'just cluster-env'." >&2
            exit 1
        fi
    fi
    NS=$(yq -r ".config.\"$PROJECT:properties\".namespace // \"\"" "$CFG")
    if [[ -z "$NS" ]]; then
        echo "Error: properties.namespace is not set in $CFG." >&2
        exit 1
    fi
    if [[ -n "$WANT_NS" && "$WANT_NS" != "$NS" ]]; then
        echo "Error: --namespace '$WANT_NS' does not match properties.namespace '$NS' in $CFG." >&2
        exit 1
    fi
    echo "$NS"

# Wait until at least <count> pods matching a selector are Running with every
# container ready, or time out.
# Usage: just arangodb _wait-ready --namespace <ns> --selector <sel> [--count <n>] [--retries <n>] [--interval <s>]
[arg("namespace", long="namespace", short="n", help="Kubernetes namespace to watch")]
[arg("selector", long="selector", short="l", help="Label selector for the pods")]
[arg("count", long="count", short="c", help="How many ready pods to wait for")]
[arg("retries", long="retries", short="r", help="Probe attempts before failing")]
[arg("interval", long="interval", short="i", help="Seconds between probes")]
[group('arangodb')]
[no-cd]
_wait-ready namespace selector count="1" retries="90" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    RETRIES={{ quote(retries) }}
    INTERVAL={{ quote(interval) }}
    # retries × interval becomes the Go wait budget; CrashLoopBackOff /
    # ImagePullBackOff fail fast with exit 2, timeout exits 1.
    go run ./cmd/cluster-ops wait pods-ready \
        --namespace {{ quote(namespace) }} \
        --selector {{ quote(selector) }} \
        --count {{ quote(count) }} \
        --timeout $(( RETRIES * INTERVAL )) \
        --interval "$INTERVAL"

# Read-only guard: allow replacing queued/terminated Jobs, but never interrupt
# a pod with a running container.
[arg("namespace", long="namespace", short="n", help="Namespace containing Jobs")]
[arg("selector", long="selector", short="l", help="Job label selector")]
[group('arangodb')]
[private]
[no-cd]
_assert-no-running-jobs namespace selector:
    #!/usr/bin/env bash
    set -euo pipefail

    NS={{ quote(namespace) }}
    SELECTOR={{ quote(selector) }}
    jobs=$(kubectl get jobs -n "$NS" -l "$SELECTOR" -o json | jq -r '.items[]?.metadata.name')
    while IFS= read -r job; do
        [[ -z "$job" ]] && continue
        pods=$(kubectl get pods -n "$NS" -l "job-name=$job" -o json)
        running=$(printf '%s\n' "$pods" | jq '[.items[] | .status.initContainerStatuses[]?.state.running, .status.containerStatuses[]?.state.running] | map(select(. != null)) | length > 0')
        if [[ "$running" == "true" ]]; then
            echo "Error: Job '$job' in '$NS' still has a running container; wait before replacing it." >&2
            exit 1
        fi
    done <<< "$jobs"

# Reconcile prior Pulumi Job state, remove only Jobs with no running containers,
# then let the next update create unique per-run Job resource.
[arg("folder", long="folder", short="f", help="Pulumi project folder owning the Job")]
[arg("namespace", long="namespace", short="n", help="Namespace containing matching Jobs")]
[arg("selector", long="selector", short="l", help="Label selector for the Job family")]
[arg("stack", long="stack", short="s", help="Pulumi stack name")]
[group('arangodb')]
[private]
[no-cd]
_refresh-before-job folder namespace selector stack:
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER={{ quote(folder) }}
    NS={{ quote(namespace) }}
    SELECTOR={{ quote(selector) }}
    STACK={{ quote(stack) }}

    if [[ -z "${PULUMI_GCP_CREDENTIALS:-}" || ! -r "$PULUMI_GCP_CREDENTIALS" ]]; then
        echo "Error: PULUMI_GCP_CREDENTIALS must point to a readable credential file." >&2
        exit 1
    fi
    just arangodb _assert-no-running-jobs --namespace "$NS" --selector "$SELECTOR"
    jobs=$(kubectl get jobs -n "$NS" -l "$SELECTOR" -o json | jq -r '.items[]?.metadata.name')
    while IFS= read -r job; do
        [[ -z "$job" ]] && continue
        kubectl delete job -n "$NS" "$job" --wait=true
    done <<< "$jobs"

    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"
    pulumi -C "$FOLDER" refresh --stack "$STACK" --yes

# Wait for a Job to succeed. Fails fast (and tails logs) if the Job fails.
# A Job that disappears after we have already seen it counts as done —
# `reset-root-password` and `create-arangodb-databases` Jobs retain state until
# the next run; restore Jobs retain their TTL cleanup.
# Usage: just arangodb _wait-job --namespace <ns> --job <name> [--retries <n>] [--interval <s>]
[arg("namespace", long="namespace", short="n", help="Kubernetes namespace holding the Job")]
[arg("job", long="job", short="j", help="Job name")]
[arg("retries", long="retries", short="r", help="Probe attempts before failing")]
[arg("interval", long="interval", short="i", help="Seconds between probes")]
[group('arangodb')]
[no-cd]
_wait-job namespace job retries="90" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    RETRIES={{ quote(retries) }}
    INTERVAL={{ quote(interval) }}
    # succeeded → exit 0; status.failed ≥ 1 → exit 2 with pod logs; a Job seen
    # once and then TTL-deleted counts as done.
    go run ./cmd/cluster-ops wait job-complete \
        --namespace {{ quote(namespace) }} \
        --job {{ quote(job) }} \
        --timeout $(( RETRIES * INTERVAL )) \
        --interval "$INTERVAL"

# ── public recipes ────────────────────────────────────────────────────────────

# Dump a remote ArangoDB database to a local compressed file.
# Usage: just arangodb dump-remote-db --db-name <name> [--output-dir <dir>] [--namespace <ns>] [--stack <name>] [--service <svc>] [--image-tag <tag>]
[arg("db_name", long="db-name", short="d", help="Database name")]
[arg("stack", long="stack", help="Pulumi stack name (defaults to PULUMI_STACK)")]
[arg("service", long="service", short="s", help="ArangoDB service name")]
[arg("namespace", long="namespace", short="n", help="Kubernetes namespace")]
[arg("image_tag", long="image-tag", short="t", help="ArangoDB image tag")]
[arg("output_dir", long="output-dir", short="o", help="Output directory")]
[group('arangodb')]
[no-cd]
dump-remote-db db_name output_dir="scratch" namespace="" stack="" service="arangodb" image_tag="3.11.6":
    #!/usr/bin/env bash
    set -euo pipefail

    # Configuration
    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack {{ quote(stack) }})
    REMOTE_PORT=8529
    TIMESTAMP=$(date +%Y%m%d-%H%M%S)
    DUMP_DIR="{{ output_dir }}/{{ db_name }}-${TIMESTAMP}"
    ARCHIVE_FILE="{{ output_dir }}/{{ db_name }}-${TIMESTAMP}.tar.gz"
    KUBECONFIG_FILE=$(mktemp -t kubeconfig-XXXXXX)

    # Fetch kubeconfig for the remote cluster from kops state store
    echo "Fetching kubeconfig from kops state store..."
    kops export kubeconfig --kubeconfig="$KUBECONFIG_FILE" --admin=24h

    # Cleanup function
    cleanup() {
        echo "Removing temporary kubeconfig..."
        rm -f "$KUBECONFIG_FILE"
    }
    trap cleanup EXIT

    # Validation
    echo "Validating kubectl connectivity..."
    if ! KUBECONFIG="$KUBECONFIG_FILE" kubectl cluster-info > /dev/null 2>&1; then
        echo "Error: kubectl is not working or cannot connect to the cluster."
        exit 1
    fi

    # Ensure output directory exists
    mkdir -p "{{ output_dir }}"

    echo "Fetching credentials from secret 'backend'..."
    DB_USER=$(KUBECONFIG="$KUBECONFIG_FILE" kubectl get secret backend -n "$NS" -o jsonpath='{.data.user}' | base64 -d)
    PASSWORD=$(KUBECONFIG="$KUBECONFIG_FILE" kubectl get secret backend -n "$NS" -o jsonpath='{.data.password}' | base64 -d)

    echo "Starting dump of database '{{ db_name }}'..."
    mkdir -p "$DUMP_DIR"

    # The Go forward picks a free local port and exports FORWARD_PORT to the
    # child shell; arangodump reads the password from the environment via the
    # @VAR@ indirection, so no secret ever reaches argv.
    export ARANGODB_PASSWORD="$PASSWORD" DB_USER DB_NAME={{ quote(db_name) }}
    export ARANGO_IMAGE={{ quote(image_tag) }} DUMP_DIR="${PWD}/${DUMP_DIR}"
    # On macOS, Docker runs in a VM, so containers reach the host forward
    # through host.docker.internal.
    export DOCKER_NET_FLAGS="{{ if os() == "macos" { "--add-host=host.docker.internal:host-gateway" } else { "--net=host" } }}"
    export ARANGO_HOST="{{ if os() == "macos" { "host.docker.internal" } else { "127.0.0.1" } }}"
    go run ./cmd/cluster-ops forward run \
        --kubeconfig "$KUBECONFIG_FILE" --ns "$NS" --svc {{ quote(service) }} --remote-port $REMOTE_PORT -- \
        bash -c 'docker run --rm "$DOCKER_NET_FLAGS" \
            -v "${DUMP_DIR}:/dump" \
            -e ARANGODB_PASSWORD \
            "arangodb:${ARANGO_IMAGE}" \
            arangodump \
            --server.endpoint "tcp://${ARANGO_HOST}:${FORWARD_PORT}" \
            --server.username "$DB_USER" \
            --server.password "@ARANGODB_PASSWORD@" \
            --output-directory /dump \
            --server.database "$DB_NAME" \
            --include-system-collections'
    unset ARANGODB_PASSWORD DB_USER DB_NAME ARANGO_IMAGE DOCKER_NET_FLAGS ARANGO_HOST

    echo "Compressing dump..."
    tar -czf "$ARCHIVE_FILE" -C "$(dirname "$DUMP_DIR")" "$(basename "$DUMP_DIR")"
    # set -e stops the recipe on a tar failure, so the folder is only removed
    # after the archive exists.
    echo "Removing dump folder $DUMP_DIR..."
    rm -rf -- "$DUMP_DIR"
    echo "Dump saved to $ARCHIVE_FILE"

    echo "Cleaning up temporary files..."
    rm -rf "$DUMP_DIR"

# List restic snapshots from GCS backup repository.
# Usage: just arangodb list-restic-snapshots [--bucket <b>] [--namespace <ns>] [--latest <n>]
[arg("bucket", long="bucket", short="b", help="GCS restic bucket")]
[arg("latest", long="latest", short="l", help="Number of recent snapshots to show")]
[arg("namespace", long="namespace", short="n", help="Kubernetes namespace")]
[group('arangodb')]
[no-cd]
list-restic-snapshots bucket="restic-arangodb-backup-dcr-experiments" namespace="" stack="" latest="7":
    #!/usr/bin/env bash
    set -euo pipefail

    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack {{ quote(stack) }})
    KUBECONFIG_FILE=$(mktemp -t kubeconfig-XXXXXX)
    GCS_CREDS_FILE=$(mktemp -t gcs-creds-XXXXXX)

    # Fetch kubeconfig for the remote cluster from kops state store
    echo "Fetching kubeconfig from kops state store..."
    kops export kubeconfig --kubeconfig="$KUBECONFIG_FILE" --admin=24h

    # Cleanup function
    cleanup() {
        echo "Removing temporary files..."
        rm -f "$KUBECONFIG_FILE" "$GCS_CREDS_FILE"
    }
    trap cleanup EXIT

    echo "Fetching restic password from cluster..."
    RESTIC_PASSWORD=$(KUBECONFIG="$KUBECONFIG_FILE" kubectl get secret dictycr -n {{ quote(namespace) }} -o jsonpath='{.data.resticPass}' | base64 -d)

    echo "Fetching GCS credentials from cluster..."
    KUBECONFIG="$KUBECONFIG_FILE" kubectl get secret dictycr -n {{ quote(namespace) }} -o jsonpath='{.data.gcsCredentials}' | base64 -d > "$GCS_CREDS_FILE"

    echo "Listing restic snapshots in gs://{{ bucket }}..."
    if [[ -n "{{ latest }}" ]]; then
        RESTIC_REPOSITORY="gs:{{ bucket }}:/" \
        RESTIC_PASSWORD="$RESTIC_PASSWORD" \
        GOOGLE_APPLICATION_CREDENTIALS="$GCS_CREDS_FILE" \
        restic snapshots | { head -2; tail -n $(( {{ latest }} + 1 )); }  # lint-recipes:allow-unquoted-interp (arithmetic context)
    else
        RESTIC_REPOSITORY="gs:{{ bucket }}:/" \
        RESTIC_PASSWORD="$RESTIC_PASSWORD" \
        GOOGLE_APPLICATION_CREDENTIALS="$GCS_CREDS_FILE" \
        restic snapshots
    fi

# Restore the most recent restic snapshot to the scratch folder.
# Usage: just arangodb restore-latest-snapshot [--bucket <b>] [--namespace <ns>] [--output-dir <dir>]
[arg("bucket", long="bucket", short="b", help="GCS restic bucket")]
[arg("namespace", long="namespace", short="n", help="Kubernetes namespace")]
[arg("output_dir", long="output-dir", short="o", help="Output directory")]
[group('arangodb')]
[no-cd]
restore-latest-snapshot bucket="restic-arangodb-backup-dcr-experiments" namespace="" stack="" output_dir="scratch":
    #!/usr/bin/env bash
    set -euo pipefail

    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack {{ quote(stack) }})
    KUBECONFIG_FILE=$(mktemp -t kubeconfig-XXXXXX)
    GCS_CREDS_FILE=$(mktemp -t gcs-creds-XXXXXX)

    # Fetch kubeconfig for the remote cluster from kops state store
    echo "Fetching kubeconfig from kops state store..."
    kops export kubeconfig --kubeconfig="$KUBECONFIG_FILE" --admin=24h

    # Cleanup function
    cleanup() {
        echo "Removing temporary files..."
        rm -f "$KUBECONFIG_FILE" "$GCS_CREDS_FILE"
    }
    trap cleanup EXIT

    echo "Fetching restic password from cluster..."
    RESTIC_PASSWORD=$(KUBECONFIG="$KUBECONFIG_FILE" kubectl get secret dictycr -n {{ quote(namespace) }} -o jsonpath='{.data.resticPass}' | base64 -d)

    echo "Fetching GCS credentials from cluster..."
    KUBECONFIG="$KUBECONFIG_FILE" kubectl get secret dictycr -n {{ quote(namespace) }} -o jsonpath='{.data.gcsCredentials}' | base64 -d > "$GCS_CREDS_FILE"

    mkdir -p "{{ output_dir }}"

    echo "Restoring latest snapshot to {{ output_dir }}..."
    RESTIC_REPOSITORY="gs:{{ bucket }}:/" \
    RESTIC_PASSWORD="$RESTIC_PASSWORD" \
    GOOGLE_APPLICATION_CREDENTIALS="$GCS_CREDS_FILE" \
    restic restore latest --target "{{ output_dir }}"

    echo "Restore complete. Data available in {{ output_dir }}"

# Restore an arangodump into the local k3d ArangoDB instance.
# The input is a dump folder or a .tar.gz archive from dump-remote-db.
# A folder with dump.json at the top is one database: the recipe restores it
# into --database, or into the name that dump.json records.
# A folder with one sub-folder per database restores all databases, or only
# --database when it is given.
# The operator JWT ('arangodb-jwt') gives superuser access. After the restore,
# the root password is set to the value in the 'arangodb-pass' secret.
# Usage: just arangodb restore-local-arangodb [--input-dir <dir|archive.tar.gz>] [--database <db>] [--namespace <ns>] [--stack <name>] [--image-tag <tag>] [--cluster-name <name>]
[arg("input_dir", long="input-dir", short="i", help="arangodump folder or .tar.gz archive")]
[arg("database", long="database", short="d", help="Target database (defaults to the name in dump.json)")]
[arg("namespace", long="namespace", short="n", help="Kubernetes namespace (defaults to properties.namespace)")]
[arg("stack", long="stack", help="Pulumi stack name (defaults to PULUMI_STACK)")]
[arg("image_tag", long="image-tag", short="t", help="ArangoDB image tag")]
[arg("cluster_name", long="cluster-name", short="c", help="k3d cluster name")]
[group('arangodb')]
[no-cd]
restore-local-arangodb input_dir="scratch/arangodump" database="" namespace="" stack="" image_tag="3.11.6" cluster_name=`echo ${K3D_CLUSTER_NAME:-k3d-dev-cluster}`:
    #!/usr/bin/env bash
    set -euo pipefail

    INPUT={{ quote(input_dir) }}
    DATABASE={{ quote(database) }}
    REMOTE_PORT=8529
    KUBECONFIG_FILE=$(mktemp -t k3d-kubeconfig-XXXXXX)
    JWT_FILE=$(mktemp -t arangodb-jwt-XXXXXX)
    EXTRACT_DIR=""
    LOST_FOUND_TMP=""
    DUMP_DIR=""

    # Single cleanup covers all resources — no trap override needed
    cleanup() {
        if [[ -n "$LOST_FOUND_TMP" ]]; then
            mv "$LOST_FOUND_TMP/lost+found" "$DUMP_DIR/lost+found" 2>/dev/null || true
            rm -rf "$LOST_FOUND_TMP"
        fi
        if [[ -n "$EXTRACT_DIR" ]]; then
            rm -rf "$EXTRACT_DIR"
        fi
        rm -f "$KUBECONFIG_FILE" "$JWT_FILE"
    }
    trap cleanup EXIT

    # Preflight: validate the input before any change to the cluster.
    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack {{ quote(stack) }})

    if [[ -f "$INPUT" && "$INPUT" == *.tar.gz ]]; then
        EXTRACT_DIR=$(mktemp -d -t arangodump-XXXXXX)
        echo "Extracting $INPUT..."
        tar -xzf "$INPUT" -C "$EXTRACT_DIR"
        # dump-remote-db archives hold one top-level folder; use it directly.
        ENTRIES=("$EXTRACT_DIR"/*)
        if [[ ${#ENTRIES[@]} -eq 1 && -d "${ENTRIES[0]}" ]]; then
            DUMP_DIR="${ENTRIES[0]}"
        else
            DUMP_DIR="$EXTRACT_DIR"
        fi
    elif [[ -d "$INPUT" ]]; then
        DUMP_DIR=$(cd "$INPUT" && pwd)
    else
        echo "Error: --input-dir '$INPUT' is not a folder or a .tar.gz archive." >&2
        exit 1
    fi

    # Pick the restore mode from the dump layout.
    if [[ -f "$DUMP_DIR/dump.json" ]]; then
        if [[ -z "$DATABASE" ]]; then
            DATABASE=$(jq -r '.database // ""' "$DUMP_DIR/dump.json")
        fi
        if [[ -z "$DATABASE" ]]; then
            echo "Error: dump.json does not name a database — pass --database." >&2
            exit 1
        fi
    elif [[ -n "$DATABASE" ]]; then
        if [[ ! -f "$DUMP_DIR/$DATABASE/dump.json" ]]; then
            echo "Error: $DUMP_DIR/$DATABASE/dump.json does not exist." >&2
            exit 1
        fi
        DUMP_DIR="$DUMP_DIR/$DATABASE"
    elif ! compgen -G "$DUMP_DIR/*/dump.json" > /dev/null; then
        echo "Error: no dump.json in $DUMP_DIR or its sub-folders — not an arangodump." >&2
        exit 1
    fi

    if [[ -n "$DATABASE" ]]; then
        RESTORE_SCOPE="--server.database $DATABASE"
        echo "Mode: one database, restored into '$DATABASE'."
    else
        RESTORE_SCOPE="--all-databases true"
        echo "Mode: all databases in $DUMP_DIR."
    fi

    echo "Exporting k3d kubeconfig..."
    just k3d export-kubeconfig --name {{ quote(cluster_name) }} --output "$KUBECONFIG_FILE"
    export KUBECONFIG="$KUBECONFIG_FILE"

    echo "Reading desired root password from 'arangodb-pass' secret..."
    ARANGO_NEW_PASS=$(kubectl get secret arangodb-pass -n "$NS" \
        -o jsonpath='{.data.password}' | base64 -d)
    if [[ -z "$ARANGO_NEW_PASS" ]]; then
        echo "Error: 'arangodb-pass' secret has an empty password field." >&2
        exit 1
    fi

    echo "Discovering ArangoDB service in namespace '$NS'..."
    ARANGO_SVC=$(just arangodb _discover-arango-svc "$NS")
    echo "Found service: $ARANGO_SVC"

    # The port-forward listens on the host loopback. On macOS, Docker runs in a
    # VM, so containers reach the host through host.docker.internal.
    DOCKER_NET_FLAGS="{{ if os() == "macos" { "--add-host=host.docker.internal:host-gateway" } else { "--net=host" } }}"
    ARANGO_HOST="{{ if os() == "macos" { "host.docker.internal" } else { "127.0.0.1" } }}"

    # Temporarily move lost+found — it's a filesystem artifact ArangoDB rejects
    if [[ -d "$DUMP_DIR/lost+found" ]]; then
        LOST_FOUND_TMP=$(mktemp -d /tmp/lost+found-XXXXXX)
        mv "$DUMP_DIR/lost+found" "$LOST_FOUND_TMP/lost+found"
    fi

    echo "Fetching operator JWT secret for superuser access..."
    kubectl get secret arangodb-jwt -n "$NS" \
        -o jsonpath='{.data.token}' | base64 -d > "$JWT_FILE"

    # The Go forward picks a free local port and exports FORWARD_PORT to the
    # child shell; restore and password reset share one forward-held child.
    # The password reaches arangosh through the environment, never argv.
    export ARANGO_NEW_PASS ARANGO_IMAGE={{ quote(image_tag) }} DUMP_DIR JWT_FILE
    export DOCKER_NET_FLAGS ARANGO_HOST RESTORE_SCOPE
    echo "Restoring from '$INPUT'..."
    go run ./cmd/cluster-ops forward run \
        --ns "$NS" --svc "$ARANGO_SVC" --remote-port $REMOTE_PORT -- \
        bash -c 'docker run --rm "$DOCKER_NET_FLAGS" \
            -v "${DUMP_DIR}:/dump" \
            -v "${JWT_FILE}:/jwt.secret:ro" \
            "arangodb:${ARANGO_IMAGE}" \
            arangorestore \
            --server.endpoint "tcp://${ARANGO_HOST}:${FORWARD_PORT}" \
            --server.jwt-secret-keyfile /jwt.secret \
            --input-directory /dump \
            $RESTORE_SCOPE \
            --include-system-collections \
            --create-database true && \
        docker run --rm "$DOCKER_NET_FLAGS" \
            -v "${JWT_FILE}:/jwt.secret:ro" \
            -e ARANGO_NEW_PASS \
            "arangodb:${ARANGO_IMAGE}" \
            arangosh \
            --server.endpoint "tcp://${ARANGO_HOST}:${FORWARD_PORT}" \
            --server.jwt-secret-keyfile /jwt.secret \
            --javascript.execute-string \
                "require(\"@arangodb/users\").update(\"root\", process.env.ARANGO_NEW_PASS); print(\"Root password reset successfully.\")"'
    unset ARANGO_NEW_PASS ARANGO_IMAGE JWT_FILE DOCKER_NET_FLAGS ARANGO_HOST RESTORE_SCOPE

    echo "Restore complete."
    echo "Root password has been reset to the local value."

# Restore an arangodump .tar.gz archive into a plain local Docker ArangoDB.
# The recipe does not start or stop the ArangoDB container. It only loads data.
# Empty --database restores every database in the archive. An archive from
# dump-remote-db holds one database; its name comes from dump.json.
# The password comes from --password, then $ARANGO_PASSWORD, then a hidden
# prompt. It reaches the containers through the environment, never argv.
# Usage: just arangodb restore-docker-arangodb [--input <archive.tar.gz>] [--database <db>] [--host <h>] [--port <p>] [--user <u>] [--password <pw>] [--image-tag <tag>] [--overwrite yes|no]
[arg("input", long="input", short="i", help="arangodump .tar.gz archive (defaults to the newest scratch/*.tar.gz)")]
[arg("database", long="database", short="d", help="Database to restore (empty restores all databases)")]
[arg("host", long="host", help="ArangoDB host")]
[arg("port", long="port", short="p", help="ArangoDB port")]
[arg("user", long="user", short="u", help="ArangoDB user")]
[arg("password", long="password", help="ArangoDB password (defaults to ARANGO_PASSWORD, then a prompt)")]
[arg("image_tag", long="image-tag", short="t", help="arangodb image tag for arangorestore")]
[arg("overwrite", long="overwrite", short="o", help="yes replaces existing data; no stops if a target database exists")]
[group('arangodb')]
[no-cd]
restore-docker-arangodb input="" database="" host="localhost" port="8529" user="root" password="" image_tag="3.12.11" overwrite="yes":
    #!/usr/bin/env bash
    set -euo pipefail

    INPUT={{ quote(input) }}
    DATABASE={{ quote(database) }}
    HOST={{ quote(host) }}
    PORT={{ quote(port) }}
    OVERWRITE={{ quote(overwrite) }}
    EXTRACT_DIR=""

    cleanup() {
        if [[ -n "$EXTRACT_DIR" ]]; then
            rm -rf "$EXTRACT_DIR"
        fi
    }
    trap cleanup EXIT

    # Preflight: validate every input before the restore.
    if [[ "$OVERWRITE" != "yes" && "$OVERWRITE" != "no" ]]; then
        echo "Error: --overwrite must be yes or no, got '$OVERWRITE'." >&2
        exit 1
    fi
    if [[ -z "$INPUT" ]]; then
        INPUT=$(ls -t scratch/*.tar.gz 2>/dev/null | head -n 1 || true)
        if [[ -z "$INPUT" ]]; then
            echo "Error: no scratch/*.tar.gz found — pass --input." >&2
            exit 1
        fi
    fi
    if [[ ! -f "$INPUT" || "$INPUT" != *.tar.gz ]]; then
        echo "Error: --input '$INPUT' is not a .tar.gz file." >&2
        exit 1
    fi
    echo "Archive: $INPUT"

    EXTRACT_DIR=$(mktemp -d -t arangodump-XXXXXX)
    echo "Extracting archive..."
    tar -xzf "$INPUT" -C "$EXTRACT_DIR"
    # dump-remote-db archives hold one top-level folder; use it directly.
    ENTRIES=("$EXTRACT_DIR"/*)
    if [[ ${#ENTRIES[@]} -eq 1 && -d "${ENTRIES[0]}" ]]; then
        DUMP_DIR="${ENTRIES[0]}"
    else
        DUMP_DIR="$EXTRACT_DIR"
    fi

    # Find the target databases from the dump layout.
    if [[ -f "$DUMP_DIR/dump.json" ]]; then
        if [[ -z "$DATABASE" ]]; then
            DATABASE=$(jq -r '.database // ""' "$DUMP_DIR/dump.json")
        fi
        if [[ -z "$DATABASE" ]]; then
            echo "Error: dump.json does not name a database — pass --database." >&2
            exit 1
        fi
        TARGETS=("$DATABASE")
        RESTORE_SCOPE="--server.database $DATABASE"
    elif [[ -n "$DATABASE" ]]; then
        if [[ ! -f "$DUMP_DIR/$DATABASE/dump.json" ]]; then
            echo "Error: database '$DATABASE' is not in the archive." >&2
            exit 1
        fi
        DUMP_DIR="$DUMP_DIR/$DATABASE"
        TARGETS=("$DATABASE")
        RESTORE_SCOPE="--server.database $DATABASE"
    else
        TARGETS=()
        for f in "$DUMP_DIR"/*/dump.json; do
            [[ -f "$f" ]] && TARGETS+=("$(basename "$(dirname "$f")")")
        done
        if [[ ${#TARGETS[@]} -eq 0 ]]; then
            echo "Error: no dump.json in the archive — not an arangodump." >&2
            exit 1
        fi
        RESTORE_SCOPE="--all-databases true"
    fi
    echo "Databases: ${TARGETS[*]}"

    # --password first, then the ARANGO_PASSWORD environment variable.
    PASSWORD_FLAG={{ quote(password) }}
    ARANGO_PASSWORD="${PASSWORD_FLAG:-${ARANGO_PASSWORD:-}}"
    if [[ -z "$ARANGO_PASSWORD" ]]; then
        read -rsp "ArangoDB password for {{ user }}: " ARANGO_PASSWORD
        echo
    fi

    # On macOS, Docker runs in a VM: a localhost server on the Mac is
    # host.docker.internal from inside a container.
    DOCKER_NET_FLAGS="{{ if os() == "macos" { "--add-host=host.docker.internal:host-gateway" } else { "--net=host" } }}"
    if [[ "{{ os() }}" == "macos" && ( "$HOST" == "localhost" || "$HOST" == "127.0.0.1" ) ]]; then
        HOST="host.docker.internal"
    fi
    ENDPOINT="tcp://${HOST}:${PORT}"
    IMAGE="arangodb:"{{ quote(image_tag) }}
    export ARANGO_PASSWORD

    echo "Checking connection to $ENDPOINT..."
    EXISTING=$(docker run --rm "$DOCKER_NET_FLAGS" -e ARANGO_PASSWORD "$IMAGE" \
        arangosh --server.endpoint "$ENDPOINT" \
        --server.username {{ quote(user) }} \
        --server.password "@ARANGO_PASSWORD@" \
        --quiet true \
        --javascript.execute-string 'print(db._databases().join("\n"))') || {
        echo "Error: cannot connect to ArangoDB at $ENDPOINT as {{ user }}." >&2
        exit 1
    }

    if [[ "$OVERWRITE" == "no" ]]; then
        for t in "${TARGETS[@]}"; do
            if grep -qxF "$t" <<< "$EXISTING"; then
                echo "Error: database '$t' exists and --overwrite is no." >&2
                exit 1
            fi
        done
    fi

    echo "Restoring into $ENDPOINT (overwrite: $OVERWRITE)..."
    # shellcheck disable=SC2086 # RESTORE_SCOPE holds two words on purpose.
    docker run --rm "$DOCKER_NET_FLAGS" \
        -v "${DUMP_DIR}:/dump" \
        -e ARANGO_PASSWORD \
        "$IMAGE" \
        arangorestore \
        --server.endpoint "$ENDPOINT" \
        --server.username {{ quote(user) }} \
        --server.password "@ARANGO_PASSWORD@" \
        --input-directory /dump \
        $RESTORE_SCOPE \
        --include-system-collections \
        --create-database true \
        --overwrite "$( [[ "$OVERWRITE" == "yes" ]] && echo true || echo false )"
    unset ARANGO_PASSWORD

    echo "Restore complete: ${TARGETS[*]}"

# Deploy ArangoDB operator and single instance to local k3d cluster.
# Usage: just arangodb deploy-local-arangodb [--stack <name>] [--storage-size <size>] [--cluster-name <name>] [--pass-entry <entry>] [--root-pass-entry <entry>]
[arg("stack", long="stack", short="s", help="Pulumi stack name")]
[arg("pass_entry", long="pass-entry", short="p", help="pass entry for stack passphrase")]
[arg("storage_size", long="storage-size", short="z", help="Storage size for the DB")]
[arg("cluster_name", long="cluster-name", short="c", help="k3d cluster name")]
[arg("root_pass_entry", long="root-pass-entry", short="r", help="pass entry for root password")]
[group('arangodb')]
[no-cd]
deploy-local-arangodb stack="local" storage_size="20Gi" cluster_name=`echo ${K3D_CLUSTER_NAME:-k3d-dev-cluster}` pass_entry="pulumi/local-passphrase" root_pass_entry="arangodb/local-root":
    #!/usr/bin/env bash
    set -euo pipefail

    if ! PASSPHRASE=$(pass show {{ quote(pass_entry) }} | head -n 1); then
        echo "Error: Failed to retrieve passphrase from" {{ quote(pass_entry) }}
        exit 1
    fi

    if ! ROOT_PASSWORD=$(pass show {{ quote(root_pass_entry) }} | head -n 1); then
        echo "Error: Failed to retrieve root password from" {{ quote(root_pass_entry) }}
        exit 1
    fi

    KUBECONFIG_FILE=$(mktemp -t k3d-kubeconfig-XXXXXX)
    cleanup() {
        rm -f "$KUBECONFIG_FILE"
    }
    trap cleanup EXIT

    echo "Exporting k3d kubeconfig..."
    just k3d export-kubeconfig --name {{ quote(cluster_name) }} --output "$KUBECONFIG_FILE"
    export KUBECONFIG="$KUBECONFIG_FILE"

    export PULUMI_CONFIG_PASSPHRASE="$PASSPHRASE"

    echo "Creating local stacks..."
    just local-pulumi new-stack --folder arangodb-operator --stack {{ quote(stack) }} --pass-entry {{ quote(pass_entry) }}
    just local-pulumi new-stack --folder arangodb-single --stack {{ quote(stack) }} --pass-entry {{ quote(pass_entry) }}

    echo "Setting arangodb-operator config..."
    pulumi -C arangodb-operator config set-all --stack "{{ stack }}" --path \
        --plaintext "arangodb-operator:properties.namespace=dev" \
        --plaintext "arangodb-operator:properties.deploymentReplication=false" \
        --plaintext "arangodb-operator:properties.chart.name=kube-arangodb" \
        --plaintext "arangodb-operator:properties.chart.version=1.2.42" \
        --plaintext "arangodb-operator:properties.chart.repository=https://arangodb.github.io/kube-arangodb"

    echo "Setting arangodb-single config..."
    pulumi -C arangodb-single config set-all --stack "{{ stack }}" --path \
        --plaintext "arangodb-single:properties.architecture=arm64" \
        --plaintext "arangodb-single:properties.namespace=dev" \
        --plaintext "arangodb-single:properties.version=3.11.6" \
        --plaintext "arangodb-single:properties.storage.class=dictycr-balanced" \
        --plaintext "arangodb-single:properties.storage.size={{ storage_size }}" \
        --plaintext "arangodb-single:properties.secret.name=arangodb-root" \
        --secret "arangodb-single:properties.secret.password=$ROOT_PASSWORD"

    echo "Deploying arangodb-operator..."
    just local-pulumi create-resource --folder arangodb-operator --stack {{ quote(stack) }} --pass-entry {{ quote(pass_entry) }}

    echo "Deploying arangodb-single..."
    just local-pulumi create-resource --folder arangodb-single --stack {{ quote(stack) }} --pass-entry {{ quote(pass_entry) }}

# Adopt existing single-instance ArangoDB Secret and ArangoDeployment into a
# Pulumi stack without applying changes, then run preview.
# Usage: just arangodb adopt-single [--stack <name>] [--namespace <ns>] [--secret <name>]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK)")]
[arg("namespace", long="namespace", short="n", help="Kubernetes namespace")]
[arg("secret", long="secret", short="c", help="Root password Secret name")]
[group('arangodb')]
[no-cd]
adopt-single stack="" namespace="" secret="arangodb-pass":
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER="arangodb-single"
    SECRET_NAME={{ quote(secret) }}
    STACK=$(just arangodb _require-stack --stack {{ quote(stack) }})
    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack "$STACK" --folder "$FOLDER")

    if [[ -z "${PULUMI_GCP_CREDENTIALS:-}" || ! -r "$PULUMI_GCP_CREDENTIALS" ]]; then
        echo "Error: PULUMI_GCP_CREDENTIALS must point to a readable credential file." >&2
        exit 1
    fi
    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"

    kubectl get secret -n "$NS" "$SECRET_NAME" >/dev/null
    kubectl get arangodeployment.database.arangodb.com -n "$NS" arangodb >/dev/null

    just gcp-pulumi ensure-stack --folder "$FOLDER" --stack "$STACK"

    STATE_JSON=$(pulumi -C "$FOLDER" stack export --stack "$STACK")
    if ! printf '%s\n' "$STATE_JSON" | jq -e '.deployment.resources[]? | select(.type == "kubernetes:core/v1:Secret" and (.urn | endswith("::arangodb-secret")))' >/dev/null; then
        pulumi -C "$FOLDER" import --stack "$STACK" --yes --protect=false --skip-preview --generate-code=false \
            kubernetes:core/v1:Secret arangodb-secret "${NS}/${SECRET_NAME}"
    fi
    if ! printf '%s\n' "$STATE_JSON" | jq -e '.deployment.resources[]? | select(.type == "kubernetes:database.arangodb.com/v1:ArangoDeployment" and (.urn | endswith("::arangodb")))' >/dev/null; then
        pulumi -C "$FOLDER" import --stack "$STACK" --yes --protect=false --skip-preview --generate-code=false \
            kubernetes:database.arangodb.com/v1:ArangoDeployment arangodb "${NS}/arangodb"
    fi

    just gcp-pulumi preview --folder "$FOLDER" --stack "$STACK"

# Internal: read-only preflight for a single-database restore. Validates the
# name, proves the snapshot holds /arangodump/<db>, and fails closed on an
# already-existing target database unless overwrite is yes. Callers run this
# BEFORE their first mutation, so a typo or a surprising target database
# aborts before any stack config or Job exists.
# Usage: just arangodb _preflight-database-restore --namespace <ns> --server <svc> --database <db> --bucket <b> --secret <name> --snapshot <id|latest> --stack <name> [--overwrite <yes|no>]
[arg("namespace", long="namespace", short="n", help="Target namespace (required)")]
[arg("server", long="server", short="v", help="Coordinator Service name")]
[arg("database", long="database", short="d", help="Database the restore will target")]
[arg("bucket", long="bucket", short="b", help="GCS restic bucket holding the snapshot")]
[arg("secret", long="secret", short="c", help="Secret holding resticPass/gcsProject/gcsCredentials")]
[arg("snapshot", long="snapshot", short="p", help="Restic snapshot id, or 'latest'")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[arg("overwrite", long="overwrite", short="w", help="Allow replacing an existing database: yes|no (default no)")]
[group('arangodb')]
[private]
[no-cd]
_preflight-database-restore namespace server database bucket secret snapshot stack overwrite="no":
    #!/usr/bin/env bash
    set -euo pipefail

    NS={{ quote(namespace) }}
    SERVER={{ quote(server) }}
    DB={{ quote(database) }}
    BUCKET={{ quote(bucket) }}
    SECRET={{ quote(secret) }}
    SNAPSHOT={{ quote(snapshot) }}
    OVERWRITE={{ quote(overwrite) }}

    if [[ ! "$DB" =~ ^[a-zA-Z_][a-zA-Z0-9_-]{0,63}$ ]]; then
        echo "Error: --database '$DB' must be a valid ArangoDB database name: an ASCII letter or" >&2
        echo "       underscore, then letters, digits, underscores or hyphens, at most 64 chars." >&2
        exit 1
    fi
    case "$OVERWRITE" in
        yes|true|no|false|"") ;;
        *)
            echo "Error: --overwrite takes yes or no; got '$OVERWRITE'." >&2
            exit 1
            ;;
    esac

    echo "Preflight: does snapshot '$SNAPSHOT' in gs://$BUCKET hold /arangodump/$DB?"
    ENTRIES=$(just arangodb _restic-ls \
        --namespace "$NS" --bucket "$BUCKET" --secret "$SECRET" \
        --snapshot "$SNAPSHOT" --path "/arangodump/$DB" | grep -c .)
    echo "  yes: $ENTRIES entries under /arangodump/$DB"

    probe_rc=0
    just arangodb _database-exists \
        --namespace "$NS" --server "$SERVER" \
        --database "$DB" --stack {{ quote(stack) }} || probe_rc=$?
    if [[ "$probe_rc" -ne 0 && "$probe_rc" -ne 3 ]]; then
        echo "Error: could not determine whether database '$DB' exists on '$SERVER' (probe exit $probe_rc)." >&2
        exit 1
    fi
    if [[ "$probe_rc" -eq 0 && "$OVERWRITE" != "yes" && "$OVERWRITE" != "true" ]]; then
        echo "Error: database '$DB' already exists on '$SERVER' in namespace '$NS'." >&2
        echo "       A single-database restore replaces its collections. Nothing was changed." >&2
        echo "       Re-run the same recipe with --overwrite yes to do that deliberately." >&2
        echo "       Users and grants live in _system and are NOT part of a database restore." >&2
        exit 1
    fi
    if [[ "$probe_rc" -eq 3 ]]; then
        echo "  target database '$DB' does not exist yet; arangorestore --create-database true creates it"
    else
        echo "  target database '$DB' exists and --overwrite yes was given: its collections are replaced"
    fi
    if [[ "$DB" == "_system" ]]; then
        echo "Warning: restoring _system also restores the source's users and root password." >&2
        echo "         Run 'just arangodb reset-root-password' after the restore." >&2
    fi

# Configure the arangodb-restore stack in one non-interactive command.
# Resolves every value the restore Job needs, then runs ensure-stack plus one
# pulumi config set-all against the arangodb-restore project.
#   --namespace   required; no safe default exists for a restore target.
#   --server      omitted: discovered from Services labelled arango_deployment=arangodb
#                 in that namespace (member/-int/-ea Services filtered out);
#                 falls back to "arangodb" with a warning if nothing is found.
#   --restore-id  omitted: "drill-<UTC YYYYMMDD-HHMMSS>" (DNS-1123 safe, unique per run).
#   --snapshot    "latest" or a specific restic snapshot id.
#   --database    optional: restore ONLY that database. Adds a read-only preflight
#                 proving the snapshot holds /arangodump/<database> and refusing to
#                 touch an existing target database without --overwrite yes.
#   --overwrite   yes|no (default no). Requires --database: a whole-instance DR
#                 drill must never overwrite unconditionally.
# Without --database the stack keeps its whole-instance DR behavior, and any
# database/overwrite keys left by an earlier single-database run are removed
# in the same step.
# confirmTarget is always computed as "<namespace>/<server>/<restoreId>" — the
# safety gate in arangodb-restore is unchanged, only the retyping is gone.
# Usage: just arangodb configure-restore --namespace <ns> [--server <svc>] [--restore-id <id>] [--snapshot <snap>] [--database <db>] [--overwrite yes|no] [--stack <name>]
[arg("namespace", long="namespace", short="n", help="Target namespace to restore into (required)")]
[arg("server", long="server", short="s", help="Coordinator Service name (default: auto-discover, else 'arangodb')")]
[arg("restore_id", long="restore-id", short="i", help="DNS-1123 restore id (default: drill-<UTC timestamp>)")]
[arg("snapshot", long="snapshot", short="p", help="restic snapshot id or 'latest'")]
[arg("database", long="database", short="d", help="Restore only this database (default: whole instance)")]
[arg("overwrite", long="overwrite", short="w", help="Replace an existing target database: yes|no (default no)")]
[arg("stack", long="stack", short="k", help="Pulumi stack name (defaults to PULUMI_STACK)")]
[group('arangodb')]
[no-cd]
configure-restore namespace server="" restore_id="" snapshot="latest" database="" overwrite="no" stack="":
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER="arangodb-restore"
    NAMESPACE="{{ namespace }}"
    SERVER="{{ server }}"
    RESTORE_ID="{{ restore_id }}"
    SNAPSHOT="{{ snapshot }}"
    DATABASE="{{ database }}"
    OVERWRITE="{{ overwrite }}"
    STACK="{{ stack }}"

    # Job name is "arangodb-restore-<restoreId>" and must stay a <=63 char
    # DNS-1123 subdomain — same limit arangodb-restore/types.go enforces.
    MAX_RESTORE_ID_LEN=46

    if [[ -z "$NAMESPACE" ]]; then
        echo "Error: --namespace is required; there is no safe default restore target." >&2
        exit 1
    fi

    if [[ -z "$SNAPSHOT" ]]; then
        echo "Error: --snapshot cannot be empty; use 'latest' or a restic snapshot id." >&2
        exit 1
    fi

    # Same rules arangodb-restore/types.go enforces, checked here so a bad flag
    # fails before anything is mutated. yes/no are the operator spellings;
    # true/false are accepted because that is what stack config stores.
    case "$OVERWRITE" in
        yes|true) OVERWRITE_VALUE="true" ;;
        no|false|"") OVERWRITE_VALUE="false" ;;
        *)
            echo "Error: --overwrite takes yes or no; got '$OVERWRITE'." >&2
            exit 1
            ;;
    esac
    if [[ "$OVERWRITE_VALUE" == "true" && -z "$DATABASE" ]]; then
        echo "Error: --overwrite needs --database — overwriting only applies to a single-database restore." >&2
        exit 1
    fi
    if [[ -n "$DATABASE" && ! "$DATABASE" =~ ^[a-zA-Z_][a-zA-Z0-9_-]{0,63}$ ]]; then
        echo "Error: --database '$DATABASE' must be a valid ArangoDB database name: an ASCII letter or" >&2
        echo "       underscore, then letters, digits, underscores or hyphens, at most 64 chars." >&2
        exit 1
    fi

    # Resolved before the preflight, not at the set-all below: the
    # single-database preflight reads this stack's own bucket/secret from its
    # config file, and that must happen before ensure-stack creates anything.
    STACK="${STACK:-${PULUMI_STACK:-dev}}"

    if [[ -z "$SERVER" ]]; then
        echo "Discovering coordinator Service in namespace '$NAMESPACE' (label arango_deployment=arangodb)..."
        SERVER=$(kubectl get svc -n "$NAMESPACE" -l arango_deployment=arangodb \
            -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
            | grep -v -E -- '-(int|ea)$' \
            | grep -v -E -- '-(agnt|crdn|prmr|sngl)-' \
            | head -n1 || true)
        if [[ -z "$SERVER" ]]; then
            SERVER="arangodb"
            echo "Warning: no coordinator Service found (or kubectl unreachable) — falling back to '$SERVER'. Override with --server." >&2
        else
            echo "Discovered coordinator Service: $SERVER"
        fi
    fi

    if [[ -z "$RESTORE_ID" ]]; then
        RESTORE_ID="drill-$(date -u +%Y%m%d-%H%M%S)"
    fi

    if [[ ! "$RESTORE_ID" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
        echo "Error: restore id '$RESTORE_ID' must be a DNS-1123 label: lowercase alphanumeric and hyphens, not starting or ending with a hyphen." >&2
        exit 1
    fi

    if (( ${#RESTORE_ID} > MAX_RESTORE_ID_LEN )); then
        echo "Error: restore id '$RESTORE_ID' is ${#RESTORE_ID} chars, must be at most ${MAX_RESTORE_ID_LEN} so the Job name stays under the 63-char limit." >&2
        exit 1
    fi

    CONFIRM_TARGET="${NAMESPACE}/${SERVER}/${RESTORE_ID}"

    # --- single-database preflight (read-only, before any mutation) --------
    if [[ -n "$DATABASE" ]]; then
        CONFIG="arangodb-restore/Pulumi.${STACK}.yaml"
        if [[ ! -f "$CONFIG" ]]; then
            echo "Error: $CONFIG is missing; initialize the stack first:" >&2
            echo "       just gcp-pulumi ensure-stack --folder arangodb-restore --stack $STACK" >&2
            exit 1
        fi
        STACK_BUCKET=$(yq -r '.config."arangodb-restore:properties".bucket // ""' "$CONFIG")
        STACK_SECRET=$(yq -r '.config."arangodb-restore:properties".resticSecret.name // ""' "$CONFIG")
        if [[ -z "$STACK_BUCKET" || "$STACK_BUCKET" == "null" || -z "$STACK_SECRET" || "$STACK_SECRET" == "null" ]]; then
            echo "Error: could not read bucket/resticSecret.name from $CONFIG." >&2
            echo "       Run 'just arangodb reset-restore-config --stack $STACK' to restore the DR defaults." >&2
            exit 1
        fi
        just arangodb _preflight-database-restore \
            --namespace "$NAMESPACE" \
            --server "$SERVER" \
            --database "$DATABASE" \
            --bucket "$STACK_BUCKET" \
            --secret "$STACK_SECRET" \
            --snapshot "$SNAPSHOT" \
            --stack "$STACK" \
            --overwrite "$OVERWRITE"
    fi

    echo
    echo "arangodb-restore configuration"
    echo "  namespace     : ${NAMESPACE}"
    echo "  server        : ${SERVER}"
    echo "  restoreId     : ${RESTORE_ID}"
    echo "  snapshot      : ${SNAPSHOT}"
    echo "  confirmTarget : ${CONFIRM_TARGET}"
    echo "  job name      : arangodb-restore-${RESTORE_ID}"
    if [[ -n "$DATABASE" ]]; then
        echo "  database      : ${DATABASE} (single-database restore)"
        echo "  overwrite     : ${OVERWRITE_VALUE}"
    else
        echo "  scope         : whole instance (all databases)"
    fi
    echo

    just gcp-pulumi ensure-stack --folder "$FOLDER" --stack "$STACK"
    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"

    SET_ARGS=(
        --path
        --plaintext "arangodb-restore:properties.namespace=$NAMESPACE"
        --plaintext "arangodb-restore:properties.server=$SERVER"
        --plaintext "arangodb-restore:properties.restoreId=$RESTORE_ID"
        --plaintext "arangodb-restore:properties.snapshot=$SNAPSHOT"
        --plaintext "arangodb-restore:properties.confirmTarget=$CONFIRM_TARGET"
    )
    if [[ -n "$DATABASE" ]]; then
        SET_ARGS+=(
            --plaintext "arangodb-restore:properties.database=$DATABASE"
            --plaintext "arangodb-restore:properties.overwrite=$OVERWRITE_VALUE"
        )
    fi
    pulumi -C "$FOLDER" config set-all --stack "$STACK" "${SET_ARGS[@]}"

    # Stale-value guard: a whole-instance run must never inherit an earlier
    # single-database filter, or the next DR drill silently restores one
    # database and reports success.
    if [[ -z "$DATABASE" ]]; then
        for key in database overwrite; do
            pulumi -C "$FOLDER" config rm --stack "$STACK" --path "properties.$key" 2>/dev/null || true
        done
    fi

    echo
    echo "Config written. Next:"
    echo "  just gcp-pulumi preview --folder arangodb-restore"
    echo "  just gcp-pulumi create-resource --folder arangodb-restore"

# Probe until a namespaced resource list is empty, or time out.
# Missing CRD / resource type counts as gone (operator already uninstalled).
# Usage: just arangodb _wait-gone --namespace <ns> --kind <kind> [--selector <label>] [--retries <n>] [--interval <s>]
[arg("namespace", long="namespace", short="n", help="Kubernetes namespace to watch")]
[arg("kind", long="kind", short="k", help="Resource kind, e.g. pods or arangodeployment")]
[arg("selector", long="selector", short="l", help="Optional label selector")]
[arg("retries", long="retries", short="r", help="Probe attempts before failing")]
[arg("interval", long="interval", short="i", help="Seconds between probes")]
[group('arangodb')]
[no-cd]
_wait-gone namespace kind selector="" retries="36" interval="5":
    #!/usr/bin/env bash
    set -euo pipefail

    RETRIES={{ quote(retries) }}
    INTERVAL={{ quote(interval) }}
    args=(
        --namespace {{ quote(namespace) }}
        --kind {{ quote(kind) }}
        --timeout $(( RETRIES * INTERVAL ))
        --interval "$INTERVAL"
    )
    # A missing namespace or API type counts as gone.
    if [[ -n "{{ selector }}" ]]; then
        args+=(--selector {{ quote(selector) }})
    fi
    go run ./cmd/cluster-ops wait resources-gone "${args[@]}"

# Destroy a Pulumi folder if that stack exists; skip (do not fail) if it never did.
# Usage: just arangodb _destroy-stack --folder <dir> [--stack <name>]
[arg("folder", long="folder", short="f", help="Folder containing the Pulumi project")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK, else dev)")]
[group('arangodb')]
[no-cd]
_destroy-stack folder stack="":
    #!/usr/bin/env bash
    set -euo pipefail
    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"
    STACK="{{ stack }}"
    if [[ -z "$STACK" ]]; then
        STACK="${PULUMI_STACK:-}"
    fi
    if [[ -z "$STACK" ]]; then
        echo "Error: no stack name — set PULUMI_STACK (via cluster env) or pass --stack." >&2
        exit 1
    fi
    FOLDER="{{ folder }}"

    if ! json=$(pulumi -C "$FOLDER" stack ls --json); then
        echo "Error: cannot list Pulumi stacks in $FOLDER." >&2
        exit 1
    fi
    if echo "$json" | jq -e --arg n "$STACK" 'any(.[]; (.name == $n) or (.name | endswith("/" + $n)))' >/dev/null; then
        echo "Destroying $FOLDER stack '$STACK'..."
        just gcp-pulumi remove-resource --folder "$FOLDER" --stack "$STACK"
    else
        echo "Stack '$STACK' not found in $FOLDER — skipping."
    fi

# Delete leftover ArangoDB PVCs. Operator often keeps them after the CR is gone.
# Usage: just arangodb _remove-pvcs --namespace <ns>
[arg("namespace", long="namespace", short="n", help="Namespace whose Arango PVCs to delete")]
[group('arangodb')]
[no-cd]
_remove-pvcs namespace:
    #!/usr/bin/env bash
    set -euo pipefail
    NS="{{ namespace }}"
    echo "Deleting PVCs labelled arango_deployment=arangodb in $NS..."
    kubectl delete pvc -n "$NS" -l arango_deployment=arangodb --ignore-not-found --wait=false

# Print leftover Arango instance resources and exit 1 if the instance is not clean.
# Leftover PVCs fail only when --delete-pvcs yes (otherwise they are a warning).
# Usage: just arangodb _report-clean --namespace <ns> [--delete-pvcs yes] [--operator-namespace <ns>]
[arg("namespace", long="namespace", short="n", help="Namespace that held the ArangoDeployment")]
[arg("delete_pvcs", long="delete-pvcs", pattern="yes|no", help="Whether leftover PVCs are a failure")]
[arg("operator_namespace", long="operator-namespace", help="Namespace that held the operator (defaults to --namespace)")]
[group('arangodb')]
[no-cd]
_report-clean namespace delete_pvcs="no" operator_namespace="":
    #!/usr/bin/env bash
    set -euo pipefail

    NS="{{ namespace }}"
    OP_NS="{{ operator_namespace }}"
    if [[ -z "$OP_NS" ]]; then
        OP_NS="$NS"
    fi
    DELETE_PVCS="{{ delete_pvcs }}"

    count_kind() {
        local kind="$1" ns="$2" sel="${3:-}"
        local extra=()
        if [[ -n "$sel" ]]; then
            extra+=(-l "$sel")
        fi
        set +e
        local out
        out=$(kubectl get "$kind" -n "$ns" "${extra[@]}" -o json 2>&1)
        local status=$?
        set -e
        if [[ $status -ne 0 ]]; then
            if echo "$out" | grep -qiE "doesn.t have a resource type|the server could not find the requested resource|namespaces? \"$ns\" not found"; then
                echo 0
                return 0
            fi
            echo "$out" >&2
            echo "Error: kubectl get $kind -n $ns failed." >&2
            exit 1
        fi
        printf '%s\n' "$out" | jq '.items | length'
    }

    cr=$(count_kind arangodeployment "$NS")
    pods=$(count_kind pods "$NS" arango_deployment=arangodb)
    svcs=$(count_kind svc "$NS" arango_deployment=arangodb)
    pvcs=$(count_kind pvc "$NS" arango_deployment=arangodb)
    operator=$(count_kind pods "$OP_NS" app.kubernetes.io/name=kube-arangodb)

    echo
    echo "arangodb teardown report ($NS)"
    echo "  ArangoDeployment : $cr"
    echo "  member pods      : $pods"
    echo "  member services  : $svcs"
    echo "  member PVCs      : $pvcs"
    echo "  operator pods    : $operator (ns $OP_NS)"
    echo

    dirty=0
    if [[ "$cr" -ne 0 || "$pods" -ne 0 || "$svcs" -ne 0 || "$operator" -ne 0 ]]; then
        dirty=1
    fi
    if [[ "$pvcs" -ne 0 ]]; then
        if [[ "$DELETE_PVCS" == "yes" ]]; then
            dirty=1
        else
            echo "Warning: $pvcs PVC(s) remain. Re-run with --delete-pvcs yes if those disks may go."
        fi
    fi

    if [[ "$dirty" -ne 0 ]]; then
        echo "Error: ArangoDB instance is not clean." >&2
        exit 1
    fi
    echo "ArangoDB instance is clean."

# Tear down the ArangoDB Cluster instance, then the operator, then leftover PVCs.
# Waits for each step to go before the next. Does not touch backup, loaders, or backup_secrets.
# Usage: just arangodb teardown --namespace <ns> [--delete-pvcs yes] [--stack <name>] [--retries <n>] [--interval <s>] [--operator-namespace <ns>]
[arg("namespace", long="namespace", short="n", help="Namespace that holds the ArangoDeployment (required)")]
[arg("delete_pvcs", long="delete-pvcs", pattern="yes|no", help="Delete leftover Arango PVCs after the operator is gone")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK)")]
[arg("retries", long="retries", short="r", help="Probe attempts per wait (default 36)")]
[arg("interval", long="interval", short="i", help="Seconds between probes (default 5)")]
[arg("operator_namespace", long="operator-namespace", help="Namespace that holds the operator (defaults to --namespace)")]
[group('arangodb')]
[no-cd]
teardown namespace delete_pvcs="no" stack="" retries="36" interval="5" operator_namespace="":
    #!/usr/bin/env bash
    set -euo pipefail

    NS="{{ namespace }}"
    OP_NS="{{ operator_namespace }}"
    if [[ -z "$OP_NS" ]]; then
        OP_NS="$NS"
    fi
    DELETE_PVCS="{{ delete_pvcs }}"
    STACK="{{ stack }}"
    RETRIES="{{ retries }}"
    INTERVAL="{{ interval }}"

    if [[ -z "$NS" ]]; then
        echo "Error: --namespace is required; there is no safe default teardown target." >&2
        exit 1
    fi
    if [[ -z "$STACK" ]]; then
        STACK="${PULUMI_STACK:-}"
    fi
    if [[ -z "$STACK" ]]; then
        echo "Error: no stack name — set PULUMI_STACK (via cluster env) or pass --stack." >&2
        exit 1
    fi
    if [[ ! "$RETRIES" =~ ^[1-9][0-9]*$ ]]; then
        echo "Error: --retries must be a positive integer, got '$RETRIES'." >&2
        exit 1
    fi
    if [[ ! "$INTERVAL" =~ ^[1-9][0-9]*$ ]]; then
        echo "Error: --interval must be a positive integer, got '$INTERVAL'." >&2
        exit 1
    fi
    WAIT=(--retries "$RETRIES" --interval "$INTERVAL")

    echo "Destroying arangodb-cluster..."
    just arangodb _destroy-stack --folder arangodb-cluster --stack "$STACK"
    just arangodb _wait-gone --namespace "$NS" --kind arangodeployment "${WAIT[@]}"
    just arangodb _wait-gone --namespace "$NS" --kind pods --selector arango_deployment=arangodb "${WAIT[@]}"
    just arangodb _wait-gone --namespace "$NS" --kind svc --selector arango_deployment=arangodb "${WAIT[@]}"

    echo "Destroying arangodb-operator..."
    just arangodb _destroy-stack --folder arangodb-operator --stack "$STACK"
    just arangodb _wait-gone --namespace "$OP_NS" --kind pods --selector app.kubernetes.io/name=kube-arangodb "${WAIT[@]}"

    if [[ "$DELETE_PVCS" == "yes" ]]; then
        just arangodb _remove-pvcs --namespace "$NS"
        just arangodb _wait-gone --namespace "$NS" --kind pvc --selector arango_deployment=arangodb "${WAIT[@]}"
    fi

    just arangodb _report-clean --namespace "$NS" --delete-pvcs "$DELETE_PVCS" --operator-namespace "$OP_NS"

# Deploy the kube-arangodb operator stack, then wait until it is serving.
# One command for: ensure-stack, preview, apply, operator pod ready, CRD present.
# Since kube-arangodb 1.4 the operator is namespaced — it watches only its
# own pod's namespace — so the release installs into the app namespace,
# next to the ArangoDeployment CRs.
# Usage: just arangodb deploy-operator [--stack <name>] [--namespace <ns>] [--retries <n>] [--interval <s>]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[arg("namespace", long="namespace", short="n", help="Namespace the operator is installed into; must equal the namespace-bootstrap appNamespace export")]
[arg("retries", long="retries", short="r", help="Readiness probe attempts (default 60)")]
[arg("interval", long="interval", short="i", help="Seconds between probes (default 10)")]
[group('arangodb')]
[no-cd]
deploy-operator stack="" namespace="" retries="60" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER="arangodb-operator"
    NS="{{ namespace }}"
    STACK=$(just arangodb _require-stack --stack "{{ stack }}")

    # The program takes the release namespace from the namespace-bootstrap
    # stack's appNamespace export — refuse to wait on anything else.
    BOOT_NS=$(pulumi -C namespace-bootstrap stack output appNamespace --stack "$STACK")
    if [[ -n "$NS" && "$NS" != "$BOOT_NS" ]]; then
        echo "Error: --namespace '$NS' does not match the namespace-bootstrap export '$BOOT_NS' — the operator cannot deploy there." >&2
        exit 1
    fi
    NS="$BOOT_NS"

    echo "Deploying $FOLDER (stack '$STACK') into namespace '$NS'..."
    just gcp-pulumi ensure-stack --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi preview --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi create-resource --folder "$FOLDER" --stack "$STACK"

    just arangodb _wait-ready --namespace "$NS" \
        --selector app.kubernetes.io/name=kube-arangodb \
        --count 1 --retries "{{ retries }}" --interval "{{ interval }}"

    echo "Waiting for the ArangoDeployment CRD to establish..."
    go run ./cmd/cluster-ops wait crd-established \
        --crd arangodeployments.database.arangodb.com --timeout 120

    echo "Operator ready in namespace '$NS'."

# Deploy the production ArangoDB Cluster, then wait for every member pod.
# One command for: ensure-stack, root-password secret, preview, apply, readiness.
# The root password is never generated or defaulted — you supply it.
# Usage: just arangodb deploy-cluster --root-password <pw> [--namespace <ns>] [--stack <name>] [--members <n>] [--retries <n>] [--interval <s>]
[arg("root_password", long="root-password", short="p", help="ArangoDB root password (required; stored encrypted as properties.secret.password)")]
[arg("namespace", long="namespace", short="n", help="Namespace holding the ArangoDeployment")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[arg("members", long="members", short="m", help="Expected member pod count (3 agents + 3 dbservers + 3 coordinators)")]
[arg("retries", long="retries", short="r", help="Readiness probe attempts (default 90)")]
[arg("interval", long="interval", short="i", help="Seconds between probes (default 10)")]
[group('arangodb')]
[no-cd]
deploy-cluster root_password namespace="" stack="" members="9" retries="90" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    RETRIES={{ quote(retries) }}
    INTERVAL={{ quote(interval) }}
    FOLDER="arangodb-cluster"
    ROOT_PASSWORD={{ quote(root_password) }}

    if [[ -z "$ROOT_PASSWORD" ]]; then
        echo "Error: --root-password is required; this recipe never invents a root password." >&2
        exit 1
    fi

    STACK=$(just arangodb _require-stack --stack "{{ stack }}")
    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack "$STACK" --folder "$FOLDER")

    echo "Deploying $FOLDER (stack '$STACK') into namespace '$NS'..."
    just gcp-pulumi ensure-stack --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi set-secret --folder "$FOLDER" --stack "$STACK" \
        --key properties.secret.password --value "$ROOT_PASSWORD"
    just gcp-pulumi preview --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi create-resource --folder "$FOLDER" --stack "$STACK"

    echo "Waiting for the ArangoDeployment to report phase=Running..."
    go run ./cmd/cluster-ops wait custom-resource \
        --namespace "$NS" --name arangodb \
        --group database.arangodb.com --version v1 --kind ArangoDeployment \
        --status-path phase --expected-value Running --failed-value Failed \
        --timeout $(( RETRIES * INTERVAL )) --interval "$INTERVAL"

    just arangodb _wait-ready --namespace "$NS" \
        --selector arango_deployment=arangodb \
        --count "{{ members }}" --retries "{{ retries }}" --interval "{{ interval }}"

    echo
    echo "Coordinator Services in $NS:"
    kubectl get svc -n "$NS" -l arango_deployment=arangodb

# Reconcile an existing ArangoDB Cluster after editing arangodb-cluster/Pulumi.<stack>.yaml
# (for example, member startup args, resource requests, or image version), without
# touching the root-password Secret. Runs ensure-stack -> preview -> create-resource,
# then waits for the ArangoDeployment to return to phase=Running and all member pods
# to become Ready.
# Usage: just arangodb update-cluster [--namespace <ns>] [--stack <name>] [--members <n>] [--retries <n>] [--interval <s>]
[arg("namespace", long="namespace", short="n", help="Namespace holding the ArangoDeployment")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[arg("members", long="members", short="m", help="Expected member pod count (3 agents + 3 dbservers + 3 coordinators)")]
[arg("retries", long="retries", short="r", help="Readiness probe attempts (default 90)")]
[arg("interval", long="interval", short="i", help="Seconds between probes (default 10)")]
[group('arangodb')]
[no-cd]
update-cluster namespace="" stack="" members="9" retries="90" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    RETRIES={{ quote(retries) }}
    INTERVAL={{ quote(interval) }}
    FOLDER="arangodb-cluster"
    STACK=$(just arangodb _require-stack --stack "{{ stack }}")
    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack "$STACK" --folder "$FOLDER")

    echo "Updating $FOLDER (stack '$STACK') in namespace '$NS'..."
    just gcp-pulumi ensure-stack --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi preview --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi create-resource --folder "$FOLDER" --stack "$STACK"

    echo "Waiting for the ArangoDeployment to report phase=Running..."
    go run ./cmd/cluster-ops wait custom-resource \
        --namespace "$NS" --name arangodb \
        --group database.arangodb.com --version v1 --kind ArangoDeployment \
        --status-path phase --expected-value Running --failed-value Failed \
        --timeout $(( RETRIES * INTERVAL )) --interval "$INTERVAL"

    just arangodb _wait-ready --namespace "$NS" \
        --selector arango_deployment=arangodb \
        --count "{{ members }}" --retries "{{ retries }}" --interval "{{ interval }}"

    if cr_json=$(kubectl -n "$NS" get arangodeployment arangodb -o json 2>/dev/null) && [[ -n "$cr_json" ]]; then
        pods_json=$(kubectl -n "$NS" get pods -l arango_deployment=arangodb -o json 2>/dev/null || true)
        if [[ -n "$pods_json" ]]; then
            stale_pods=$(jq -r --argjson cr "$cr_json" '
                .items[]
                | (.metadata.labels.role // "") as $role
                | (if $role == "agent" then $cr.spec.agents.terminationGracePeriodSeconds
                   elif $role == "dbserver" then $cr.spec.dbservers.terminationGracePeriodSeconds
                   elif $role == "coordinator" then $cr.spec.coordinators.terminationGracePeriodSeconds
                   else null end) as $want
                | select($want != null and .spec.terminationGracePeriodSeconds != $want)
                | .metadata.name
            ' <<<"$pods_json")
            for pod in $stale_pods; do
                [[ -z "$pod" ]] && continue
                echo "Rotating $pod to apply updated terminationGracePeriodSeconds..."
                kubectl -n "$NS" delete pod "$pod" --wait=true --timeout=120s
                just arangodb _wait-ready --namespace "$NS" \
                    --selector arango_deployment=arangodb \
                    --count "{{ members }}" --retries "{{ retries }}" --interval "{{ interval }}"
            done
        fi
    fi

    just arangodb verify --namespace "$NS"
    echo "Next: git add arangodb-cluster/Pulumi.${STACK}.yaml && git commit && git push"

# Create the application user and the seven logical databases, then wait.
# One command for: ensure-stack, user+password secrets, preview, apply, Job wait.
# Usage: just arangodb create-databases --app-user <user> --app-password <pw> [--namespace <ns>] [--stack <name>] [--retries <n>] [--interval <s>]
[arg("app_user", long="app-user", short="u", help="Application database user (required; stored encrypted)")]
[arg("app_password", long="app-password", short="p", help="Application user password (required; stored encrypted)")]
[arg("namespace", long="namespace", short="n", help="Namespace the Job runs in")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[arg("retries", long="retries", short="r", help="Job probe attempts (default 60)")]
[arg("interval", long="interval", short="i", help="Seconds between probes (default 10)")]
[group('arangodb')]
[no-cd]
create-databases app_user app_password namespace="" stack="" retries="60" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER="create-arangodb-databases"
    APP_USER={{ quote(app_user) }}
    APP_PASSWORD={{ quote(app_password) }}

    if [[ -z "$APP_USER" || -z "$APP_PASSWORD" ]]; then
        echo "Error: --app-user and --app-password are both required." >&2
        exit 1
    fi
    if [[ "$APP_USER" == "root" ]]; then
        echo "Error: --app-user must not be the root administrator." >&2
        exit 1
    fi

    STACK=$(just arangodb _require-stack --stack {{ quote(stack) }})
    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack "$STACK" --folder "$FOLDER")
    STACK_CONFIG="$FOLDER/Pulumi.${STACK}.yaml"
    if [[ ! -f "$STACK_CONFIG" ]]; then
        echo "Error: stack config '$STACK_CONFIG' is missing." >&2
        exit 1
    fi
    SECRET_NAME=$(yq -r '.config."create-arangodb-databases:properties".arangodbSecret.name // "backend"' "$STACK_CONFIG")
    if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
        echo "Error: target namespace '$NS' does not exist." >&2
        exit 1
    fi
    if ! kubectl get secret arangodb-pass -n "$NS" -o json | jq -e '.data.password != null' >/dev/null; then
        echo "Error: admin Secret arangodb-pass is missing its password key in '$NS'." >&2
        exit 1
    fi
    if [[ -z "${PULUMI_GCP_CREDENTIALS:-}" || ! -r "$PULUMI_GCP_CREDENTIALS" ]]; then
        echo "Error: PULUMI_GCP_CREDENTIALS must point to a readable credential file." >&2
        exit 1
    fi

    just gcp-pulumi ensure-stack --folder "$FOLDER" --stack "$STACK"
    just arangodb _refresh-before-job --folder "$FOLDER" --namespace "$NS" \
        --selector app=arangodb-create-databases --stack "$STACK"
    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"
    RUN_ID="$(date -u +%Y%m%d%H%M%S)-$$"
    pulumi -C "$FOLDER" config set-all --stack "$STACK" --path \
        --plaintext "$FOLDER:properties.createDatabases=true" \
        --plaintext "$FOLDER:properties.runId=$RUN_ID" \
        --secret "$FOLDER:properties.arangodbSecret.user=$APP_USER" \
        --secret "$FOLDER:properties.arangodbSecret.pass=$APP_PASSWORD"

    just gcp-pulumi preview --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi create-resource --folder "$FOLDER" --stack "$STACK"

    JOB="${SECRET_NAME}-create-databases-${RUN_ID}"
    just arangodb _wait-job --namespace "$NS" --job "$JOB" \
        --retries "{{ retries }}" --interval "{{ interval }}"

    echo
    kubectl get secret -n "$NS" "$SECRET_NAME"
    echo "Job '$JOB' retained for logs; next run replaces it."

# Rotate the imported application user's password and update Secret `backend`.
# Re-applies rw grants but does not create databases; Pulumi-owned backend Secret
# stays in the existing create-arangodb-databases stack.
# Usage: just arangodb configure-app-credentials --app-user <user> --app-password <new-destination-password> [--namespace <ns>] [--stack <name>] [--retries <n>] [--interval <s>]
[arg("app_user", long="app-user", short="u", help="Imported application username to keep")]
[arg("app_password", long="app-password", short="p", help="New destination-only application password (stored encrypted)")]
[arg("namespace", long="namespace", short="n", help="Namespace the Job runs in")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[arg("retries", long="retries", short="r", help="Job probe attempts (default 60)")]
[arg("interval", long="interval", short="i", help="Seconds between probes (default 10)")]
[group('arangodb')]
[no-cd]
configure-app-credentials app_user app_password namespace="" stack="" retries="60" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER="create-arangodb-databases"
    APP_USER={{ quote(app_user) }}
    APP_PASSWORD={{ quote(app_password) }}

    if [[ -z "$APP_USER" || -z "$APP_PASSWORD" ]]; then
        echo "Error: --app-user and --app-password are both required." >&2
        exit 1
    fi
    if [[ "$APP_USER" == "root" ]]; then
        echo "Error: --app-user must not be the root administrator." >&2
        exit 1
    fi
    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack {{ quote(stack) }} --folder "$FOLDER")
    if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
        echo "Error: target namespace '$NS' does not exist." >&2
        exit 1
    fi
    if ! kubectl get secret arangodb-pass -n "$NS" -o json | jq -e '.data.password != null' >/dev/null; then
        echo "Error: admin Secret arangodb-pass is missing its password key in '$NS'." >&2
        exit 1
    fi
    if [[ -z "${PULUMI_GCP_CREDENTIALS:-}" || ! -r "$PULUMI_GCP_CREDENTIALS" ]]; then
        echo "Error: PULUMI_GCP_CREDENTIALS must point to a readable credential file." >&2
        exit 1
    fi
    ROOT_PASSWORD=$(kubectl get secret arangodb-pass -n "$NS" -o jsonpath='{.data.password}' | base64 -d)
    if [[ -z "$ROOT_PASSWORD" || "$APP_PASSWORD" == "$ROOT_PASSWORD" ]]; then
        echo "Error: app password must be non-empty and different from the root password." >&2
        exit 1
    fi

    STACK=$(just arangodb _require-stack --stack {{ quote(stack) }})
    STACK_CONFIG="$FOLDER/Pulumi.${STACK}.yaml"
    if [[ ! -f "$STACK_CONFIG" ]]; then
        echo "Error: stack config '$STACK_CONFIG' is missing." >&2
        exit 1
    fi
    SECRET_NAME=$(yq -r '.config."create-arangodb-databases:properties".arangodbSecret.name // "backend"' "$STACK_CONFIG")
    if [[ -z "$SECRET_NAME" ]]; then
        echo "Error: app Secret name is missing from '$STACK_CONFIG'." >&2
        exit 1
    fi
    DATABASES=$(yq -r '.config."create-arangodb-databases:properties".databases[]' "$STACK_CONFIG")
    if [[ -z "$DATABASES" ]]; then
        echo "Error: no app databases are configured in '$STACK_CONFIG'." >&2
        exit 1
    fi
    just gcp-pulumi ensure-stack --folder "$FOLDER" --stack "$STACK"
    just arangodb _refresh-before-job --folder "$FOLDER" --namespace "$NS" \
        --selector app=arangodb-create-databases --stack "$STACK"

    RUN_ID="$(date -u +%Y%m%d%H%M%S)-$$"
    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"
    pulumi -C "$FOLDER" config set-all --stack "$STACK" --path \
        --plaintext "$FOLDER:properties.createDatabases=false" \
        --plaintext "$FOLDER:properties.runId=$RUN_ID" \
        --secret "$FOLDER:properties.arangodbSecret.user=$APP_USER" \
        --secret "$FOLDER:properties.arangodbSecret.pass=$APP_PASSWORD"

    just gcp-pulumi preview --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi create-resource --folder "$FOLDER" --stack "$STACK"

    JOB="${SECRET_NAME}-configure-app-credentials-${RUN_ID}"
    just arangodb _wait-job --namespace "$NS" --job "$JOB" \
        --retries "{{ retries }}" --interval "{{ interval }}"

    echo
    kubectl get secret -n "$NS" "$SECRET_NAME"
    echo "Application password updated; database creation disabled, grants re-applied."
    echo "Job '$JOB' retained for logs; next run replaces it."

# Verify destination application credentials can connect to every configured DB.
# Runs short-lived `arangosh` pods with values read from Secret `backend`.
# Usage: just arangodb verify-app-credentials [--namespace <ns>] [--stack <name>]
[arg("namespace", long="namespace", short="n", help="Namespace holding ArangoDB and Secret backend")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[group('arangodb')]
[no-cd]
verify-app-credentials namespace="" stack="":
    #!/usr/bin/env bash
    set -euo pipefail

    STACK=$(just arangodb _require-stack --stack {{ quote(stack) }})
    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack "$STACK" --folder "create-arangodb-databases")
    CONFIG="create-arangodb-databases/Pulumi.${STACK}.yaml"
    CLUSTER_CONFIG="arangodb-cluster/Pulumi.${STACK}.yaml"
    if [[ ! -f "$CONFIG" || ! -f "$CLUSTER_CONFIG" ]]; then
        echo "Error: stack config is missing for '$STACK'." >&2
        exit 1
    fi
    SECRET_NAME=$(yq -r '.config."create-arangodb-databases:properties".arangodbSecret.name' "$CONFIG")
    USER_KEY=$(yq -r '.config."create-arangodb-databases:properties".arangodbSecret.userkey' "$CONFIG")
    PASS_KEY=$(yq -r '.config."create-arangodb-databases:properties".arangodbSecret.passkey' "$CONFIG")
    ARANGO_VERSION=$(yq -r '.config."arangodb-cluster:properties".version' "$CLUSTER_CONFIG")
    DATABASES=$(yq -r '.config."create-arangodb-databases:properties".databases[]' "$CONFIG")
    if [[ -z "$SECRET_NAME" || -z "$USER_KEY" || -z "$PASS_KEY" || -z "$ARANGO_VERSION" || -z "$DATABASES" ]]; then
        echo "Error: app Secret keys, ArangoDB version, or database list missing from stack config." >&2
        exit 1
    fi

    # One Go check per database: the probe pod mounts credentials via
    # secretKeyRef env (never argv) and waits for the result.
    args=(
        --namespace "$NS" --secret-name "$SECRET_NAME"
        --user-key "$USER_KEY" --pass-key "$PASS_KEY"
        --image "arangodb:${ARANGO_VERSION}"
    )
    while IFS= read -r DB; do
        [[ -z "$DB" ]] && continue
        args+=(--database "$DB")
    done <<< "$DATABASES"
    go run ./cmd/cluster-ops preflight arango-app-credentials "${args[@]}"
    echo "Application credentials verified on all configured databases."

# Create or update the read-only `mcp-reader` user for the local MCP server.
# Stack `<stack>-mcp-reader` of create-arangodb-databases owns Secret
# `arangodb-mcp` and grants `ro` on every app database. Omit
# --reader-password to enter it at a hidden prompt (out of shell history).
# Usage: just arangodb create-mcp-reader [--reader-password <pw>] [--namespace <ns>] [--stack <name>] [--retries <n>] [--interval <s>]
[arg("reader_password", long="reader-password", short="p", help="Password for mcp-reader; omit for a hidden prompt")]
[arg("namespace", long="namespace", short="n", help="Namespace holding ArangoDB (defaults to the stack config namespace)")]
[arg("stack", long="stack", short="s", help="Base Pulumi stack (defaults to PULUMI_STACK); -mcp-reader is appended")]
[arg("retries", long="retries", short="r", help="Job probe attempts (default 60)")]
[arg("interval", long="interval", short="i", help="Seconds between probes (default 10)")]
[group('arangodb')]
[no-cd]
create-mcp-reader reader_password="" namespace="" stack="" retries="60" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER="create-arangodb-databases"
    NS={{ quote(namespace) }}
    READER_USER="mcp-reader"
    READER_SECRET="arangodb-mcp"
    READER_PASSWORD={{ quote(reader_password) }}

    # --- Preflight: no mutation before this block passes ---
    if [[ -z "${KUBECONFIG:-}" || ! -r "${KUBECONFIG}" ]]; then
        echo "Error: KUBECONFIG is not set or unreadable — enter 'just cluster-env' first." >&2
        exit 1
    fi
    if [[ -z "${PULUMI_GCP_CREDENTIALS:-}" || ! -r "$PULUMI_GCP_CREDENTIALS" ]]; then
        echo "Error: PULUMI_GCP_CREDENTIALS must point to a readable credential file." >&2
        exit 1
    fi
    BASE_STACK=$(just arangodb _require-stack --stack {{ quote(stack) }})
    STACK="${BASE_STACK}-mcp-reader"
    STACK_CONFIG="$FOLDER/Pulumi.${STACK}.yaml"
    if [[ ! -f "$STACK_CONFIG" ]]; then
        echo "Error: stack config '$STACK_CONFIG' is missing." >&2
        exit 1
    fi
    CFG_NS=$(yq -r '.config."create-arangodb-databases:properties".namespace' "$STACK_CONFIG")
    CFG_SECRET=$(yq -r '.config."create-arangodb-databases:properties".arangodbSecret.name' "$STACK_CONFIG")
    CFG_GRANT=$(yq -r '.config."create-arangodb-databases:properties".grant' "$STACK_CONFIG")
    CFG_CREATE=$(yq -r '.config."create-arangodb-databases:properties".createDatabases' "$STACK_CONFIG")
    DATABASES=$(yq -r '.config."create-arangodb-databases:properties".databases[]' "$STACK_CONFIG")
    NS="${NS:-$CFG_NS}"
    if [[ -z "$NS" || "$CFG_NS" != "$NS" ]]; then
        echo "Error: --namespace '$NS' does not match '$CFG_NS' in '$STACK_CONFIG'." >&2
        exit 1
    fi
    if [[ "$CFG_SECRET" != "$READER_SECRET" || "$CFG_GRANT" != "ro" || "$CFG_CREATE" != "false" ]]; then
        echo "Error: '$STACK_CONFIG' must set arangodbSecret.name=$READER_SECRET, grant=ro, createDatabases=false." >&2
        exit 1
    fi
    if [[ -z "$DATABASES" ]]; then
        echo "Error: no databases are configured in '$STACK_CONFIG'." >&2
        exit 1
    fi
    if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
        echo "Error: namespace '$NS' does not exist." >&2
        exit 1
    fi
    ROOT_PASSWORD=$(kubectl get secret arangodb-pass -n "$NS" -o jsonpath='{.data.password}' | base64 -d)
    if [[ -z "$ROOT_PASSWORD" ]]; then
        echo "Error: admin Secret arangodb-pass is missing its password key in '$NS'." >&2
        exit 1
    fi
    APP_PASSWORD=$(kubectl get secret backend -n "$NS" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d || true)
    if [[ -z "$READER_PASSWORD" ]]; then
        read -rsp "Password for $READER_USER: " READER_PASSWORD; echo >&2
    fi
    if [[ ${#READER_PASSWORD} -lt 16 ]]; then
        echo "Error: the reader password must have at least 16 characters." >&2
        exit 1
    fi
    if [[ "$READER_PASSWORD" == "$ROOT_PASSWORD" || "$READER_PASSWORD" == "$APP_PASSWORD" ]]; then
        echo "Error: the reader password must differ from the root and application passwords." >&2
        exit 1
    fi

    # --- Mutation ---
    just gcp-pulumi ensure-stack --folder "$FOLDER" --stack "$STACK"
    just arangodb _refresh-before-job --folder "$FOLDER" --namespace "$NS" \
        --selector app=arangodb-create-databases --stack "$STACK"

    RUN_ID="$(date -u +%Y%m%d%H%M%S)-$$"
    JOB="${READER_SECRET}-configure-app-credentials-${RUN_ID}"
    if [[ ${#JOB} -gt 63 ]]; then
        echo "Error: Job name '$JOB' has more than 63 characters (Kubernetes label limit)." >&2
        exit 1
    fi
    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"
    # Secrets go through stdin, never argv.
    # The user name is not a secret; a secret value is masked in every resource name.
    pulumi -C "$FOLDER" config set --stack "$STACK" --path --plaintext \
        "$FOLDER:properties.arangodbSecret.user" "$READER_USER"
    printf '%s' "$READER_PASSWORD" | pulumi -C "$FOLDER" config set --stack "$STACK" --path --secret \
        "$FOLDER:properties.arangodbSecret.pass"
    pulumi -C "$FOLDER" config set --stack "$STACK" --path \
        "$FOLDER:properties.runId" "$RUN_ID"

    just gcp-pulumi preview --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi create-resource --folder "$FOLDER" --stack "$STACK"

    just arangodb _wait-job --namespace "$NS" --job "$JOB" \
        --retries {{ quote(retries) }} --interval {{ quote(interval) }}

    # --- Verify: reader logs in, and a write attempt is refused ---
    FIRST_DB=$(printf '%s\n' "$DATABASES" | head -n1)
    export READER_USER READER_PASSWORD FIRST_DB
    go run ./cmd/cluster-ops forward run \
        --kubeconfig "$KUBECONFIG" --ns "$NS" --svc arangodb --remote-port 8529 -- \
        bash -c '
            set -euo pipefail
            base="http://127.0.0.1:${FORWARD_PORT}"
            body=$(jq -nc "{username: env.READER_USER, password: env.READER_PASSWORD}")
            jwt=$(curl -fsS -X POST "$base/_open/auth" --data-binary @- <<< "$body" | jq -r .jwt)
            if [[ -z "$jwt" || "$jwt" == null ]]; then
                echo "Error: $READER_USER cannot log in." >&2
                exit 1
            fi
            code=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: bearer $jwt" \
                -X POST "$base/_db/${FIRST_DB}/_api/collection" -d "{\"name\":\"mcp_write_probe\"}")
            if [[ "$code" != 401 && "$code" != 403 ]]; then
                echo "Error: write probe on ${FIRST_DB} returned HTTP $code; expected 403." >&2
                exit 1
            fi
            echo "Verified: $READER_USER logs in, and writes on ${FIRST_DB} are refused (HTTP $code)."
        '
    echo "Secret '$READER_SECRET' in '$NS' holds the $READER_USER credentials."

# Start the local ArangoDB MCP server for Pi: a background `forward hold` on
# 127.0.0.1:<forward-port> (default 18529) and the arangodb/mcp-arangodb container (HTTP mode) on
# 127.0.0.1:8530. Run outside nono. State goes to ~/.local/state/arangodb-mcp.
# Stop with `just arangodb mcp-down`.
# Usage: just arangodb mcp-up [--namespace <ns>] [--stack <name>] [--database <db>] [--forward-port <port>]
[arg("namespace", long="namespace", short="n", help="Namespace holding ArangoDB (defaults to the stack config namespace)")]
[arg("stack", long="stack", short="s", help="Base Pulumi stack (defaults to PULUMI_STACK)")]
[arg("database", long="database", short="d", help="Default database for the MCP server (defaults to the first configured database)")]
[arg("forward_port", long="forward-port", short="p", help="Local forward port (defaults to ARANGODB_MCP_FORWARD_PORT, else 18529)")]
[group('arangodb')]
[no-cd]
mcp-up namespace="" stack="" database="" forward_port="":
    #!/usr/bin/env bash
    set -euo pipefail

    # Outside the repo so a Pi profile can grant this directory alone,
    # without access to kubeconfigs and keys in cluster-ops.
    STATE="$HOME/.local/state/arangodb-mcp"
    CONTAINER="arangodb-mcp"
    IMAGE="arangodb/mcp-arangodb:latest"
    FWD_PORT={{ quote(forward_port) }}
    FWD_PORT="${FWD_PORT:-${ARANGODB_MCP_FORWARD_PORT:-18529}}"
    if [[ ! "$FWD_PORT" =~ ^[0-9]+$ || "$FWD_PORT" == 8530 ]]; then
        echo "Error: --forward-port '$FWD_PORT' must be a number other than 8530." >&2
        exit 1
    fi

    # --- Preflight: no mutation before this block passes ---
    if [[ -z "${KUBECONFIG:-}" || ! -r "${KUBECONFIG}" ]]; then
        echo "Error: KUBECONFIG is not set or unreadable — enter 'just cluster-env' first." >&2
        exit 1
    fi
    KUBE_CTX=$(yq -r '.["current-context"] // ""' "$KUBECONFIG")
    KUBE_USER=""
    if [[ -n "$KUBE_CTX" ]]; then
        KUBE_USER=$(yq -r --arg ctx "$KUBE_CTX" '.contexts[]? | select(.name == $ctx) | .context.user // ""' "$KUBECONFIG")
    fi
    CERT_B64=""
    if [[ -n "$KUBE_USER" ]]; then
        CERT_B64=$(yq -r --arg usr "$KUBE_USER" '.users[]? | select(.name == $usr) | .user."client-certificate-data" // ""' "$KUBECONFIG")
    else
        CERT_B64=$(yq -r '.users[0].user."client-certificate-data" // ""' "$KUBECONFIG")
    fi
    if [[ -n "$CERT_B64" ]] && ! printf '%s' "$CERT_B64" | base64 -d | openssl x509 -noout -checkend 3600 >/dev/null 2>&1; then
        EXPIRY=$(printf '%s' "$CERT_B64" | base64 -d | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2 || echo "unknown")
        echo "Error: kubeconfig client certificate in '$KUBECONFIG' is expired or expires within 1 hour (notAfter: $EXPIRY) — run 'just gcp-cluster export-kubeconfig' first." >&2
        exit 1
    fi
    BASE_STACK=$(just arangodb _require-stack --stack {{ quote(stack) }})
    STACK_CONFIG="create-arangodb-databases/Pulumi.${BASE_STACK}-mcp-reader.yaml"
    if [[ ! -f "$STACK_CONFIG" ]]; then
        echo "Error: stack config '$STACK_CONFIG' is missing." >&2
        exit 1
    fi
    CFG_NS=$(yq -r '.config."create-arangodb-databases:properties".namespace' "$STACK_CONFIG")
    SECRET=$(yq -r '.config."create-arangodb-databases:properties".arangodbSecret.name' "$STACK_CONFIG")
    NS={{ quote(namespace) }}
    NS="${NS:-$CFG_NS}"
    if [[ "$NS" != "$CFG_NS" ]]; then
        echo "Error: --namespace '$NS' does not match '$CFG_NS' in '$STACK_CONFIG'." >&2
        exit 1
    fi
    DB={{ quote(database) }}
    DB="${DB:-$(yq -r '.config."create-arangodb-databases:properties".databases[0]' "$STACK_CONFIG")}"
    if ! docker info >/dev/null 2>&1; then
        echo "Error: Docker is not reachable. Start Docker and run this recipe outside nono." >&2
        exit 1
    fi
    if docker container inspect "$CONTAINER" >/dev/null 2>&1 || [[ -f "$STATE/forward.pid" || -f "$PWD/.state/arangodb-mcp/forward.pid" ]]; then
        echo "Error: the MCP server is already running or left state behind — run 'just arangodb mcp-down' first." >&2
        exit 1
    fi
    for port in "$FWD_PORT" 8530; do
        if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
            echo "Error: local port $port is in use." >&2
            exit 1
        fi
    done
    READER_USER=$(kubectl -n "$NS" get secret "$SECRET" -o jsonpath='{.data.user}' | base64 -d)
    READER_PASSWORD=$(kubectl -n "$NS" get secret "$SECRET" -o jsonpath='{.data.password}' | base64 -d)
    if [[ -z "$READER_USER" || -z "$READER_PASSWORD" ]]; then
        echo "Error: Secret '$SECRET' in '$NS' is missing — run 'just arangodb create-mcp-reader' first." >&2
        exit 1
    fi

    # --- Mutation ---
    mkdir -p "$STATE"
    chmod 700 "$STATE"
    cleanup_on_error() { just arangodb mcp-down >/dev/null 2>&1 || true; }
    trap cleanup_on_error ERR

    # A built binary (not `go run`) so the saved PID is the forward itself.
    go build -o "$STATE/cluster-ops" ./cmd/cluster-ops
    nohup "$STATE/cluster-ops" forward hold --kubeconfig "$KUBECONFIG" \
        --ns "$NS" --svc arangodb --remote-port 8529 --local-port "$FWD_PORT" \
        >"$STATE/forward.log" 2>&1 &
    echo $! >"$STATE/forward.pid"
    echo "$FWD_PORT" >"$STATE/forward.port"

    (umask 077; printf 'ARANGO_USERNAME=%s\nARANGO_PASSWORD=%s\n' "$READER_USER" "$READER_PASSWORD" >"$STATE/reader.env")

    docker run -d --name "$CONTAINER" -p 127.0.0.1:8530:8080 \
        --env-file "$STATE/reader.env" \
        -e MCP_TRANSPORT=http -e MCP_REQUIRE_AUTH=true -e FASTMCP_PORT=8080 \
        -e ARANGO_HOSTS="http://host.docker.internal:${FWD_PORT}" \
        -e ARANGO_DEFAULT_DB_NAME="$DB" -e ARANGO_VERIFY_SSL=false \
        "$IMAGE" >/dev/null

    delay=1
    for attempt in 1 2 3 4 5 6 7; do
        code=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8530/health || true)
        [[ "$code" == 200 ]] && break
        if [[ $attempt == 7 ]]; then
            echo "Error: /health returned '$code'. Logs: $STATE/forward.log and 'docker logs $CONTAINER'." >&2
            docker logs --tail 20 "$CONTAINER" >&2 || true
            false
        fi
        sleep "$delay"; delay=$(( delay * 2 > 8 ? 8 : delay * 2 ))
    done
    trap - ERR
    echo "MCP server ready: http://localhost:8530/ (namespace $NS, database $DB, forward port $FWD_PORT)."

# Stop the local ArangoDB MCP server and its forward. Idempotent.
# Usage: just arangodb mcp-down
[group('arangodb')]
[no-cd]
mcp-down:
    #!/usr/bin/env bash
    set -euo pipefail
    STATE="$HOME/.local/state/arangodb-mcp"
    # Pre-move location inside the repo. Cleaned so an old run cannot leak.
    LEGACY="$PWD/.state/arangodb-mcp"
    docker rm -f arangodb-mcp >/dev/null 2>&1 || true
    for dir in "$STATE" "$LEGACY"; do
        if [[ -f "$dir/forward.pid" ]]; then
            kill "$(cat "$dir/forward.pid")" 2>/dev/null || true
        fi
    done
    # Keep the empty directory: the nono profile grants it, and a missing
    # granted path can block the Pi sandbox start.
    if [[ -d "$STATE" ]]; then
        find "$STATE" -mindepth 1 -delete
    fi
    rm -rf "$LEGACY"
    echo "MCP server stopped."

# Show the state of the local ArangoDB MCP server.
# Usage: just arangodb mcp-status
[group('arangodb')]
[no-cd]
mcp-status:
    #!/usr/bin/env bash
    set -uo pipefail
    STATE="$HOME/.local/state/arangodb-mcp"
    if [[ -f "$STATE/forward.pid" ]] && kill -0 "$(cat "$STATE/forward.pid")" 2>/dev/null; then
        echo "forward  : running (pid $(cat "$STATE/forward.pid"))"
    else
        echo "forward  : stopped"
    fi
    STATUS=$(docker container inspect arangodb-mcp 2>/dev/null | jq -r '.[0].State.Status' || true)
    echo "container: ${STATUS:-absent}"
    echo "health   : HTTP $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8530/health)"

# Register the local ArangoDB MCP server in ~/.pi/agent/mcp.json. Installs
# scripts/arangodb-mcp-token.sh as ~/bin/arangodb-mcp-token, so Pi in any
# folder fetches a fresh JWT without access to this repository. Creates the
# empty state directory that the nono profile grants. Other servers in the
# file stay unchanged. Idempotent; rerun after the token script changes.
# Usage: just arangodb mcp-configure-pi
[group('arangodb')]
[no-cd]
mcp-configure-pi:
    #!/usr/bin/env bash
    set -euo pipefail
    CONFIG="$HOME/.pi/agent/mcp.json"
    SOURCE="$PWD/scripts/arangodb-mcp-token.sh"
    TOKEN_SCRIPT="$HOME/bin/arangodb-mcp-token"
    STATE="$HOME/.local/state/arangodb-mcp"
    if [[ ! -r "$SOURCE" ]]; then
        echo "Error: '$SOURCE' is missing — run this recipe from the cluster-ops root." >&2
        exit 1
    fi
    install -d -m 0755 "$HOME/bin"
    install -m 0755 "$SOURCE" "$TOKEN_SCRIPT"
    install -d -m 0700 "$STATE"
    [[ -f "$CONFIG" ]] || echo '{"mcpServers":{}}' >"$CONFIG"
    TMP=$(mktemp "${CONFIG}.XXXXXX")
    trap 'rm -f "$TMP"' EXIT
    jq --arg cmd "!$TOKEN_SCRIPT" '.mcpServers.arangodb = {
        url: "http://localhost:8530/",
        headers: {Authorization: $cmd},
        description: "Read-only AQL queries against the cluster ArangoDB (start with: just arangodb mcp-up)"
    }' "$CONFIG" >"$TMP"
    mv "$TMP" "$CONFIG"
    trap - EXIT
    echo "Added server 'arangodb' to $CONFIG. Check it with: pi mcp list"

# Internal: run the compiled cluster-ops binary with the given arguments and
# keep its exit code. CLUSTER_OPS_BIN overrides the binary (tests point it at
# a shim); otherwise ./bin/cluster-ops is rebuilt first. The binary runs
# directly, never through `go run`, which turns exit codes 3 and 4 into 1.
# Usage: just arangodb _cluster-ops <cluster-ops arguments>
[group('arangodb')]
[private]
[no-cd]
[no-exit-message]
[positional-arguments]
_cluster-ops *args:
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ -z "${CLUSTER_OPS_BIN:-}" ]]; then
        (cd "{{ justfile_directory() }}" && go build -o ./bin/cluster-ops ./cmd/cluster-ops)
        CLUSTER_OPS_BIN="{{ justfile_directory() }}/bin/cluster-ops"
    fi
    exec "$CLUSTER_OPS_BIN" "$@"

# Internal: does one database exist on the target coordinator? The exit status
# is the contract callers rely on: 0 = exists, 3 = definitively absent,
# anything else = the probe itself failed (callers must abort rather than
# treat an unreachable cluster as "absent"). The probe reads the root
# password from Secret arangodb-pass and asks the coordinator HTTP API over
# a short-lived port-forward: no pod, no arangodb-cluster stack file.
# Usage: just arangodb _database-exists --namespace <ns> --server <svc> --database <db> --stack <name>
[arg("namespace", long="namespace", short="n", help="Namespace holding ArangoDB and Secret arangodb-pass")]
[arg("server", long="server", short="v", help="Coordinator Service name")]
[arg("database", long="database", short="d", help="Database to look for")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[group('arangodb')]
[private]
[no-cd]
[no-exit-message]
_database-exists namespace server database stack:
    #!/usr/bin/env bash
    set -euo pipefail
    just arangodb _require-stack --stack {{ quote(stack) }} >/dev/null
    exec just arangodb _cluster-ops arangodb db-exists \
        --namespace {{ quote(namespace) }} --server {{ quote(server) }} --database {{ quote(database) }}

# Internal: post-restore assertion that one database exists and holds at
# least one non-system collection, so a restore that produced an empty
# database fails loudly instead of being reported as success.
# Exit status: 0 = verified, 4 = database exists but has no non-system
# collection, anything else = the probe itself failed.
# Usage: just arangodb _database-has-collections --namespace <ns> --server <svc> --database <db> --stack <name>
[arg("namespace", long="namespace", short="n", help="Namespace holding ArangoDB and Secret arangodb-pass")]
[arg("server", long="server", short="v", help="Coordinator Service name")]
[arg("database", long="database", short="d", help="Database to verify")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[group('arangodb')]
[private]
[no-cd]
[no-exit-message]
_database-has-collections namespace server database stack:
    #!/usr/bin/env bash
    set -euo pipefail
    just arangodb _require-stack --stack {{ quote(stack) }} >/dev/null
    exec just arangodb _cluster-ops arangodb db-has-collections \
        --namespace {{ quote(namespace) }} --server {{ quote(server) }} --database {{ quote(database) }}

# Reset the ArangoDB root password to the value in the destination cluster's
# 'arangodb-pass' secret. Required after a cross-project bootstrap restores
# the source's _users collection, which brings the source's root password.
# Usage: just arangodb reset-root-password [--namespace <ns>] [--stack <name>] [--retries <n>] [--interval <s>]
[arg("namespace", long="namespace", short="n", help="Namespace (defaults to properties.namespace; a mismatch fails)")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK)")]
[arg("retries", long="retries", short="r", help="Probe attempts (default 60)")]
[arg("interval", long="interval", short="i", help="Seconds between probes (default 10)")]
[group('arangodb')]
[no-cd]
reset-root-password namespace="" stack="" retries="60" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER="reset-root-password"
    STACK=$(just arangodb _require-stack --stack {{ quote(stack) }})
    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack "$STACK")
    if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
        echo "Error: target namespace '$NS' does not exist." >&2
        exit 1
    fi
    if ! kubectl get secret arangodb-pass -n "$NS" -o json | jq -e '.data.password != null' >/dev/null || \
       ! kubectl get secret arangodb-jwt -n "$NS" -o json | jq -e '.data.token != null' >/dev/null; then
        echo "Error: arangodb-pass.password or arangodb-jwt.token is missing in '$NS'." >&2
        exit 1
    fi
    if [[ -z "${PULUMI_GCP_CREDENTIALS:-}" || ! -r "$PULUMI_GCP_CREDENTIALS" ]]; then
        echo "Error: PULUMI_GCP_CREDENTIALS must point to a readable credential file." >&2
        exit 1
    fi

    just gcp-pulumi ensure-stack --folder "$FOLDER" --stack "$STACK"
    just arangodb _refresh-before-job --folder "$FOLDER" --namespace "$NS" \
        --selector app=arangodb-reset-root-password --stack "$STACK"
    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"
    RUN_ID="$(date -u +%Y%m%d%H%M%S)-$$"
    pulumi -C "$FOLDER" config set-all --stack "$STACK" --path \
        --plaintext "$FOLDER:properties.runId=$RUN_ID"

    just gcp-pulumi preview --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi create-resource --folder "$FOLDER" --stack "$STACK"

    JOB="arangodb-reset-root-password-${RUN_ID}"
    just arangodb _wait-job --namespace "$NS" --job "$JOB" \
        --retries "{{ retries }}" --interval "{{ interval }}"

    echo
    echo "Root password reset log:"
    kubectl logs -n "$NS" "job/$JOB" --tail=20 || \
        echo "Job logs unavailable — check root login before proceeding."
    echo "Job '$JOB' retained for logs; next run replaces it."

# Complete the required post-import setup in one rerunnable action:
# reset restore config, reset root, rotate the imported app user's password,
# then verify app access against every configured database.
# Usage: just arangodb finalize-bootstrap --app-user <existing-user> --app-password <new-destination-password> [--namespace <ns>] [--stack <name>] [--retries <n>] [--interval <s>]
[arg("app_user", long="app-user", short="u", help="Imported application username to keep")]
[arg("app_password", long="app-password", short="p", help="New destination-only application password (stored encrypted)")]
[arg("namespace", long="namespace", short="n", help="Production destination namespace (currently prod)")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[arg("retries", long="retries", short="r", help="Job probe attempts (default 60)")]
[arg("interval", long="interval", short="t", help="Seconds between probes (default 10)")]
[group('arangodb')]
[no-cd]
finalize-bootstrap app_user app_password namespace="" stack="" retries="60" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    APP_USER={{ quote(app_user) }}
    APP_PASSWORD={{ quote(app_password) }}
    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack {{ quote(stack) }})

    # Preflight the entire workflow before the first Pulumi config mutation.
    if [[ -z "$APP_USER" || -z "$APP_PASSWORD" ]]; then
        echo "Error: --app-user and --app-password are both required." >&2
        exit 1
    fi
    if [[ "$APP_USER" == "root" ]]; then
        echo "Error: --app-user must not be the root administrator." >&2
        exit 1
    fi
    if [[ "$NS" != "prod" ]]; then
        echo "Error: finalize-bootstrap currently supports the prod destination only." >&2
        exit 1
    fi
    STACK=$(just arangodb _require-stack --stack {{ quote(stack) }})
    if [[ ! -r "${PULUMI_GCP_CREDENTIALS:-}" ]]; then
        echo "Error: PULUMI_GCP_CREDENTIALS must point to a readable credential file." >&2
        exit 1
    fi
    if ! command -v yq >/dev/null 2>&1; then
        echo "Error: yq is required to validate stack configuration." >&2
        exit 1
    fi
    for folder in arangodb-restore reset-root-password create-arangodb-databases arangodb-cluster; do
        if [[ ! -f "$folder/Pulumi.${STACK}.yaml" ]]; then
            echo "Error: missing stack config $folder/Pulumi.${STACK}.yaml." >&2
            exit 1
        fi
    done
    if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
        echo "Error: destination namespace '$NS' does not exist." >&2
        exit 1
    fi
    kubectl get secret arangodb-pass -n "$NS" -o json | jq -e '.data.username and .data.password' >/dev/null
    ROOT_USER=$(kubectl get secret arangodb-pass -n "$NS" -o jsonpath='{.data.username}' | base64 -d)
    ROOT_PASSWORD=$(kubectl get secret arangodb-pass -n "$NS" -o jsonpath='{.data.password}' | base64 -d)
    if [[ "$ROOT_USER" != "root" || -z "$ROOT_PASSWORD" ]]; then
        echo "Error: arangodb-pass must contain username=root and a non-empty password." >&2
        exit 1
    fi
    if [[ "$APP_PASSWORD" == "$ROOT_PASSWORD" ]]; then
        echo "Error: application password must differ from destination root password." >&2
        exit 1
    fi
    kubectl get secret arangodb-jwt -n "$NS" -o json | jq -e '.data.token | length > 0' >/dev/null
    kubectl get secret dictycr -n "$NS" >/dev/null
    restore_active=$(kubectl get jobs -n "$NS" -l app=arangodb-restore -o json | jq '[.items[]? | select((.status.active // 0) > 0)] | length')
    if (( restore_active > 0 )); then
        echo "Error: a bootstrap restore Job is still active in '$NS'; wait for import to finish before finalizing." >&2
        exit 1
    fi
    APP_CONFIG="create-arangodb-databases/Pulumi.${STACK}.yaml"
    DATABASES=$(yq -r '.config."create-arangodb-databases:properties".databases[]' "$APP_CONFIG")
    if [[ -z "$DATABASES" ]]; then
        echo "Error: no application databases configured in '$APP_CONFIG'." >&2
        exit 1
    fi
    for selector in app=arangodb-restore app=arangodb-reset-root-password app=arangodb-create-databases; do
        just arangodb _assert-no-running-jobs --namespace "$NS" --selector "$selector"
    done

    echo "1/4 Resetting restore stack to this cluster's own backup config..."
    just arangodb reset-restore-config --stack "$STACK"
    RESTORE_CONFIG="arangodb-restore/Pulumi.${STACK}.yaml"
    RESTORE_BUCKET=$(yq -r '.config."arangodb-restore:properties".bucket' "$RESTORE_CONFIG")
    RESTORE_SECRET=$(yq -r '.config."arangodb-restore:properties".resticSecret.name' "$RESTORE_CONFIG")
    RESTORE_BUCKET_SECRET=$(yq -r '.config."arangodb-restore:properties".bucketSecret.name' "$RESTORE_CONFIG")
    RESTORE_PROJECT_SECRET=$(yq -r '.config."arangodb-restore:properties".projectSecret.name' "$RESTORE_CONFIG")
    RESTORE_NO_LOCK=$(yq -r '.config."arangodb-restore:properties".noLock' "$RESTORE_CONFIG")
    if [[ "$RESTORE_BUCKET" != "restic-arangodb-backup-prod" || \
          "$RESTORE_SECRET" != "dictycr" || \
          "$RESTORE_BUCKET_SECRET" != "dictycr" || \
          "$RESTORE_PROJECT_SECRET" != "dictycr" || \
          "$RESTORE_NO_LOCK" != "false" ]]; then
        echo "Error: restore stack did not reset to destination bucket/Secret/locking defaults." >&2
        exit 1
    fi

    echo "2/4 Resetting root password to destination arangodb-pass..."
    just arangodb reset-root-password --namespace "$NS" --stack "$STACK" \
        --retries "{{ retries }}" --interval "{{ interval }}"

    echo "3/4 Rotating app password and refreshing backend Secret..."
    just arangodb configure-app-credentials \
        --app-user "$APP_USER" --app-password "$APP_PASSWORD" \
        --namespace "$NS" --stack "$STACK" \
        --retries "{{ retries }}" --interval "{{ interval }}"

    echo "4/4 Verifying app login and database access..."
    just arangodb verify-app-credentials --namespace "$NS" --stack "$STACK"
    echo "Post-import setup complete. Next: just arangodb deploy-backup, then just arangodb verify."

# Create the backup writer service account in THIS cluster's GCP project and
# mint credentials/<project-id>/backup-gcs-sa.json — the key file
# configure-backup-secrets reads at pulumi up time. Grants
# roles/storage.objectAdmin pinned to the backup bucket by an IAM condition,
# so it works BEFORE deploy-backup creates the bucket. Run once per project;
# safe to re-run (key creation is skipped when the file already exists).
# Usage: just arangodb setup-backup-sa [--bucket <name>] [--project <id>] [--sa-name <n>] [--key-file <path>]
[arg("bucket", long="bucket", short="b", help="Backup GCS bucket the key gets write access to")]
[arg("project", long="project", short="p", help="GCP project id (defaults to PROJECT_ID env var)")]
[arg("sa_name", long="sa-name", short="a", help="Service account short name to create/reuse")]
[arg("key_file", long="key-file", short="f", help="Where to write the JSON key (default credentials/<project>/<sa-name>.json)")]
[group('arangodb')]
[no-cd]
setup-backup-sa bucket="restic-arangodb-backup-prod" project="" sa_name="backup-gcs-sa" key_file="":
    just arangodb _setup-backup-sa \
        --bucket "{{ bucket }}" \
        --project "{{ project }}" \
        --sa-name "{{ sa_name }}" \
        --key-file "{{ key_file }}"

# Shared body of setup-backup-sa, called by configure-backup-secrets too. Not
# meant to be invoked directly — use either of those two instead.
[private]
[arg("bucket", long="bucket", short="b", help="Backup GCS bucket the key gets write access to")]
[arg("project", long="project", short="p", help="GCP project id (defaults to PROJECT_ID env var)")]
[arg("sa_name", long="sa-name", short="a", help="Service account short name to create/reuse")]
[arg("key_file", long="key-file", short="f", help="Where to write the JSON key (default credentials/<project>/<sa-name>.json)")]
[no-cd]
_setup-backup-sa bucket="restic-arangodb-backup-prod" project="" sa_name="backup-gcs-sa" key_file="":
    #!/usr/bin/env bash
    set -euo pipefail

    BUCKET="{{ bucket }}"
    PROJECT="{{ project }}"
    [ -z "${PROJECT}" ] && PROJECT="${PROJECT_ID:-}"
    SA_NAME="{{ sa_name }}"
    KEY_FILE="{{ key_file }}"

    if [[ -z "$PROJECT" ]]; then
        echo "Error: no GCP project id — enter 'just cluster-env' (it exports PROJECT_ID) or pass --project." >&2
        exit 1
    fi

    SA_EMAIL="${SA_NAME}@${PROJECT}.iam.gserviceaccount.com"
    KEY_FILE="${KEY_FILE:-credentials/${PROJECT}/${SA_NAME}.json}"

    echo "Project        : ${PROJECT}"
    echo "Backup bucket  : gs://${BUCKET}"
    echo "Service account: ${SA_EMAIL}"
    echo "Key file       : ${KEY_FILE}"
    echo

    # Preflight: minting a key needs iam.serviceAccountKeyAdmin, which only
    # sa-manager holds. gcloud uses the active account; the key mint uses
    # GOOGLE_APPLICATION_CREDENTIALS. Fail before any mutation if either is
    # kops-cluster-creator.
    GCLOUD_ACCOUNT="$(gcloud config get-value account 2>/dev/null || true)"
    ADC_ACCOUNT=""
    if [[ -n "${GOOGLE_APPLICATION_CREDENTIALS:-}" && -f "${GOOGLE_APPLICATION_CREDENTIALS}" ]]; then
        ADC_ACCOUNT="$(jq -r '.client_email // empty' "$GOOGLE_APPLICATION_CREDENTIALS" 2>/dev/null || true)"
    fi
    for ACCOUNT in "$GCLOUD_ACCOUNT" "$ADC_ACCOUNT"; do
        if [[ "$ACCOUNT" == kops-cluster-creator@* ]]; then
            echo "Error: identity ${ACCOUNT} cannot list or create SA keys (gcloud account or GOOGLE_APPLICATION_CREDENTIALS)." >&2
            echo "Rotate to sa-manager first: just gcp-cluster rotate-to-manager, then re-enter cluster-env." >&2
            exit 1
        fi
    done

    # Idempotent: probe first so a re-run does not spew a conflict ERROR.
    if gcloud iam service-accounts describe "$SA_EMAIL" --project "$PROJECT" >/dev/null 2>&1; then
        echo "Service account already exists — continuing."
    else
        gcloud iam service-accounts create "$SA_NAME" \
            --project "$PROJECT" \
            --display-name "ArangoDB backup GCS writer"
    fi

    # Least privilege, ordering-safe: a project-level binding with an IAM
    # condition pinning it to the backup bucket. A plain bucket-level binding
    # (like grant-source-bucket-reader uses) is impossible here —
    # deploy-backup creates the bucket AFTER this key must already exist.
    # Additive and idempotent on re-run.
    gcloud projects add-iam-policy-binding "$PROJECT" \
        --member "serviceAccount:${SA_EMAIL}" \
        --role roles/storage.objectAdmin \
        --condition="expression=resource.name.startsWith(\"projects/_/buckets/${BUCKET}\"),title=arangodb-backup-bucket-writer,description=Object admin limited to the ArangoDB restic backup bucket"

    # Key converge is idempotent: a live key file whose private_key_id matches
    # an upstream key is reused; a missing or dead one mints exactly once
    # (written 0600). Prune accumulated keys with:
    #   gcloud iam service-accounts keys list --iam-account $SA_EMAIL --project $PROJECT
    go run ./cmd/cluster-ops sa create-key \
        --name "$SA_NAME" --project "$PROJECT" --output-file "$KEY_FILE"
    echo "Warning: service account keys accumulate. Audit with 'keys list' and delete unused ones."

    echo
    echo "Next: just arangodb configure-backup-secrets --restic-password '<restic-pass>'"

# Create the shared `dictycr` backup Secret. Creates no namespaces — the
# namespace-bootstrap stack owns prod/operators (just gcp-pulumi
# apply-namespaces, docs/pulumi-setup.md §5).
# One command for: ensure SA + key, ensure-stack, all four secret values,
# preview, apply, verify. Apply this FIRST — restore and backup jobs read the
# Secret at apply time.
# Usage: just arangodb configure-backup-secrets --restic-password <pw> [--no-setup-sa] [--gcs-project <id>] [--gcs-key-file <path>] [--key-name <k>] [--namespace <ns>] [--stack <name>]
[arg("restic_password", long="restic-password", short="p", help="restic repository password (required)")]
[arg("setup_sa", long="setup-sa", help="Create/refresh the backup-gcs-sa service account + key first (disable with --no-setup-sa when pointing at your own key)")]
[arg("gcs_project", long="gcs-project", short="g", help="GCP project id that owns the backup bucket (defaults to PROJECT_ID from the cluster env)")]
[arg("gcs_key_file", long="gcs-key-file", short="f", help="Path to a GCS-capable service account JSON key (defaults to credentials/<project-id>/backup-gcs-sa.json; read at pulumi up time)")]
[arg("key_name", long="key-name", short="k", help="Data key the JSON is stored under inside the Secret")]
[arg("namespace", long="namespace", short="n", help="Optional guard: must equal the namespace-bootstrap appNamespace export (default: no override)")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[group('arangodb')]
[no-cd]
configure-backup-secrets restic_password setup_sa="true" gcs_project="" gcs_key_file="" key_name="gcsCredentials" namespace="" stack="":
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER="backup_secrets"
    NS="{{ namespace }}"
    RESTIC_PASSWORD={{ quote(restic_password) }}
    SETUP_SA="{{ setup_sa }}"
    GCS_PROJECT="{{ gcs_project }}"
    KEY_FILE="{{ gcs_key_file }}"
    KEY_NAME="{{ key_name }}"

    # Both GCS arguments default off the active cluster env: `just cluster-env`
    # sources .env.<env>.<cluster>, which exports PROJECT_ID.
    [[ -z "$GCS_PROJECT" ]] && GCS_PROJECT="${PROJECT_ID:-}"
    [[ -z "$KEY_FILE" && -n "$GCS_PROJECT" ]] && KEY_FILE="credentials/${GCS_PROJECT}/backup-gcs-sa.json"

    if [[ -z "$RESTIC_PASSWORD" ]]; then
        echo "Error: --restic-password is required." >&2
        exit 1
    fi
    if [[ -z "$GCS_PROJECT" ]]; then
        echo "Error: no GCP project id — enter 'just cluster-env' (it exports PROJECT_ID) or pass --gcs-project." >&2
        exit 1
    fi
    if [[ -z "$KEY_FILE" ]]; then
        echo "Error: --gcs-key-file is required." >&2
        exit 1
    fi

    # The default key layout is produced by the SA setup helper. Pointing at a
    # custom key (--gcs-key-file) skips it; force it back on with --setup-sa
    # or opt a default-layout run out with --no-setup-sa.
    DEFAULT_KEY_FILE="credentials/${GCS_PROJECT}/backup-gcs-sa.json"
    if [[ "$SETUP_SA" == "true" && "$KEY_FILE" == "$DEFAULT_KEY_FILE" ]]; then
        just arangodb _setup-backup-sa --project "$GCS_PROJECT"
    elif [[ "$SETUP_SA" == "true" ]]; then
        echo "Custom --gcs-key-file given — skipping SA setup; verifying the key file exists."
    fi

    if [[ ! -f "$KEY_FILE" ]]; then
        echo "Error: service account key '$KEY_FILE' does not exist on this machine." >&2
        exit 1
    fi
    # Absolute path: backup_secrets/main.go reads this file with os.ReadFile at
    # `pulumi up` time, and pulumi -C changes the working directory, so a
    # relative path would resolve against the project dir, not your shell.
    KEY_FILE=$(cd "$(dirname "$KEY_FILE")" && pwd)/$(basename "$KEY_FILE")

    STACK=$(just arangodb _require-stack --stack "{{ stack }}")

    # The Secret's namespace is NOT configured here — the backup_secrets
    # program takes it from the namespace-bootstrap stack's appNamespace
    # export. An explicit --namespace must match it or the run stops.
    BOOT_NS=$(pulumi -C namespace-bootstrap stack output appNamespace --stack "$STACK")
    if [[ -n "$NS" && "$NS" != "$BOOT_NS" ]]; then
        echo "Error: --namespace '$NS' does not match the namespace-bootstrap export '$BOOT_NS' — the Secret cannot live there." >&2
        exit 1
    fi
    NS="$BOOT_NS"

    just gcp-pulumi ensure-stack --folder "$FOLDER" --stack "$STACK"
    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"
    pulumi -C "$FOLDER" config set-all --stack "$STACK" --path \
        --secret "$FOLDER:properties.secret.resticPass=$RESTIC_PASSWORD" \
        --secret "$FOLDER:properties.secret.gcsProject=$GCS_PROJECT" \
        --secret "$FOLDER:properties.secret.serviceAccount.keyname=$KEY_NAME" \
        --secret "$FOLDER:properties.secret.serviceAccount.filepath=$KEY_FILE"

    just gcp-pulumi preview --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi create-resource --folder "$FOLDER" --stack "$STACK"

    SECRET_NAME=$(pulumi -C "$FOLDER" config get --stack "$STACK" --path properties.secret.name 2>/dev/null || echo "dictycr")

    # Namespace comes from the namespace-bootstrap stack; verify it is live.
    if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
        echo "Error: namespace '$NS' does not exist — run 'just gcp-pulumi apply-namespaces' (pulumi setup §5) first." >&2
        exit 1
    fi
    echo
    kubectl get namespace "$NS"
    kubectl get secret "$SECRET_NAME" -n "$NS"
    echo "Keys in $SECRET_NAME:"
    kubectl get secret "$SECRET_NAME" -n "$NS" -o json | jq -r '.data | keys[] | "  " + .'

# Create Secret `dictycr-source`: the READ-ONLY identity for the cross-project
# first load (docs/arangodb-deploy.md §4). Creates no namespaces — `prod` must
# already exist from namespace-bootstrap (just gcp-pulumi apply-namespaces).
# Print source app username from Secret `backend`, without revealing password.
# Run inside the SOURCE cluster's active `just cluster-env` shell.
# Usage: just arangodb source-app-user --namespace <ns> [--secret backend]
[arg("namespace", long="namespace", short="n", help="Namespace containing the source application Secret")]
[arg("secret", long="secret", short="s", help="Secret name (default backend)")]
[group('arangodb')]
[no-cd]
source-app-user namespace secret="backend":
    #!/usr/bin/env bash
    set -euo pipefail

    NS={{ quote(namespace) }}
    SECRET={{ quote(secret) }}
    if [[ -z "$NS" || -z "$SECRET" ]]; then
        echo "Error: --namespace and --secret must be non-empty." >&2
        exit 1
    fi
    if [[ -z "${CLUSTER_ENV:-}" || -z "${CLUSTER_NAME:-}" || \
          -z "${KUBECONFIG:-}" || ! -r "$KUBECONFIG" ]]; then
        echo "Error: enter the source cluster with 'just cluster-env' before reading its app username." >&2
        exit 1
    fi
    if ! secret_json=$(kubectl get secret "$SECRET" -n "$NS" -o json 2>&1); then
        echo "Error: unable to read Secret '$SECRET' in namespace '$NS': $secret_json" >&2
        exit 1
    fi
    if ! user_b64=$(printf '%s\n' "$secret_json" | jq -er '.data.user | strings' 2>/dev/null); then
        echo "Error: Secret '$SECRET' in '$NS' is missing a valid 'user' key." >&2
        exit 1
    fi
    if [[ -z "$user_b64" ]]; then
        echo "Error: Secret '$SECRET' in '$NS' has an empty 'user' value." >&2
        exit 1
    fi
    if ! app_user=$(printf '%s' "$user_b64" | base64 -d 2>/dev/null) || [[ -z "$app_user" ]]; then
        echo "Error: Secret '$SECRET' in '$NS' has an invalid or empty 'user' value." >&2
        exit 1
    fi
    printf '%s\n' "$app_user"

# Print a Secret value from the active (source) cluster environment.
# Defaults to the restic repository password in Secret `dictycr` — the value
# `configure-source-secrets` needs when importing from this cluster.
# Prints the plain value; never logs or echoes it elsewhere.
# Usage: just arangodb source-secret-value --namespace <ns> [--secret dictycr] [--key resticPass]
[arg("namespace", long="namespace", short="n", help="Namespace containing the Secret")]
[arg("secret", long="secret", short="s", help="Secret name (default dictycr)")]
[arg("key", long="key", short="k", help="Secret data key (default resticPass)")]
[group('arangodb')]
[no-cd]
source-secret-value namespace secret="dictycr" key="resticPass":
    #!/usr/bin/env bash
    set -euo pipefail

    NS={{ quote(namespace) }}
    SECRET={{ quote(secret) }}
    KEY={{ quote(key) }}
    if [[ -z "$NS" || -z "$SECRET" || -z "$KEY" ]]; then
        echo "Error: --namespace, --secret and --key must be non-empty." >&2
        exit 1
    fi
    if [[ -z "${CLUSTER_ENV:-}" || -z "${CLUSTER_NAME:-}" || \
          -z "${KUBECONFIG:-}" || ! -r "$KUBECONFIG" ]]; then
        echo "Error: enter the source cluster with 'just cluster-env' before reading its Secret." >&2
        exit 1
    fi
    if ! secret_json=$(kubectl get secret "$SECRET" -n "$NS" -o json 2>&1); then
        echo "Error: unable to read Secret '$SECRET' in namespace '$NS': $secret_json" >&2
        exit 1
    fi
    if ! value_b64=$(printf '%s\n' "$secret_json" | jq -er --arg key "$KEY" '.data[$key] | strings' 2>/dev/null); then
        echo "Error: Secret '$SECRET' in '$NS' is missing a valid '$KEY' key." >&2
        exit 1
    fi
    if [[ -z "$value_b64" ]]; then
        echo "Error: Secret '$SECRET' in '$NS' has an empty '$KEY' value." >&2
        exit 1
    fi
    if ! value=$(printf '%s' "$value_b64" | base64 -d 2>/dev/null) || [[ -z "$value" ]]; then
        echo "Error: Secret '$SECRET' in '$NS' has an invalid or empty '$KEY' value." >&2
        exit 1
    fi
    printf '%s\n' "$value"

# Print the restic bucket that a cluster's arangodb-backup stack writes to.
# Read-only: reads arangodb-backup/Pulumi.<stack>.yaml and changes nothing.
# Use it to find the --bucket value for import-database and list-source-snapshots.
# Usage: just arangodb source-bucket [--stack <source-stack>]
[arg("stack", long="stack", short="s", help="Pulumi stack of the SOURCE cluster, for example experiments (defaults to PULUMI_STACK)")]
[group('arangodb')]
[no-cd]
source-bucket stack="":
    #!/usr/bin/env bash
    set -euo pipefail

    STACK=$(just arangodb _require-stack --stack {{ quote(stack) }}) || exit 1
    STACK_YAML="arangodb-backup/Pulumi.${STACK}.yaml"
    if [[ ! -f "$STACK_YAML" ]]; then
        echo "Error: ${STACK_YAML} not found. Pass --stack with the source cluster's stack name." >&2
        exit 1
    fi
    BUCKET=$(yq -r '.config."arangodb-backup:properties".bucket // ""' "$STACK_YAML")
    if [[ -z "$BUCKET" || "$BUCKET" == "null" ]]; then
        echo "Error: ${STACK_YAML} has no properties.bucket value." >&2
        exit 1
    fi
    printf '%s\n' "$BUCKET"

# Usage: just arangodb configure-source-secrets --restic-password <pw> --gcs-project <source-id> --gcs-key-file <path> [--key-name <k>] [--secret-name <n>] [--namespace <ns>] [--stack <name>]
[arg("restic_password", long="restic-password", short="p", help="SOURCE restic repository password (required; may differ from the dictycr one)")]
[arg("gcs_project", long="gcs-project", short="g", help="SOURCE GCP project id that owns the source bucket (required; NOT this cluster's project)")]
[arg("gcs_key_file", long="gcs-key-file", short="f", help="Path to the SOURCE service account JSON key with objectViewer on the source bucket (required)")]
[arg("key_name", long="key-name", short="k", help="Data key the JSON is stored under inside the Secret")]
[arg("secret_name", long="secret-name", short="e", help="Name of the source Secret")]
[arg("namespace", long="namespace", short="n", help="Namespace the Secret is created in (must already exist)")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[group('arangodb')]
[no-cd]
configure-source-secrets restic_password gcs_project gcs_key_file key_name="gcsCredentials" secret_name="dictycr-source" namespace="" stack="":
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER="source_backup_secrets"
    RESTIC_PASSWORD={{ quote(restic_password) }}
    GCS_PROJECT="{{ gcs_project }}"
    KEY_FILE="{{ gcs_key_file }}"
    KEY_NAME="{{ key_name }}"
    SECRET_NAME="{{ secret_name }}"

    if [[ -z "$RESTIC_PASSWORD" || -z "$GCS_PROJECT" || -z "$KEY_FILE" ]]; then
        echo "Error: --restic-password, --gcs-project and --gcs-key-file are all required." >&2
        exit 1
    fi
    if [[ ! -f "$KEY_FILE" ]]; then
        echo "Error: source service account key '$KEY_FILE' does not exist on this machine." >&2
        exit 1
    fi
    # Absolute path: source_backup_secrets/main.go reads this file with
    # os.ReadFile at `pulumi up` time, and `pulumi -C` changes the working
    # directory, so a relative path would resolve against the project dir.
    KEY_FILE=$(cd "$(dirname "$KEY_FILE")" && pwd)/$(basename "$KEY_FILE")

    # This project creates no namespaces on purpose — backup_secrets owns them.
    if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
        echo "Error: namespace '$NS' does not exist." >&2
        echo "Run 'just gcp-pulumi apply-namespaces' (pulumi setup §5) to create '$NS', then 'just arangodb configure-backup-secrets ...' for Secret dictycr." >&2
        exit 1
    fi

    STACK=$(just arangodb _require-stack --stack "{{ stack }}")
    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack "$STACK")

    just gcp-pulumi ensure-stack --folder "$FOLDER" --stack "$STACK"
    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"
    pulumi -C "$FOLDER" config set-all --stack "$STACK" --path \
        --plaintext "$FOLDER:properties.namespace=$NS" \
        --plaintext "$FOLDER:properties.secret.name=$SECRET_NAME" \
        --secret "$FOLDER:properties.secret.resticPass=$RESTIC_PASSWORD" \
        --secret "$FOLDER:properties.secret.gcsProject=$GCS_PROJECT" \
        --secret "$FOLDER:properties.secret.serviceAccount.keyname=$KEY_NAME" \
        --secret "$FOLDER:properties.secret.serviceAccount.filepath=$KEY_FILE"

    just gcp-pulumi preview --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi create-resource --folder "$FOLDER" --stack "$STACK"

    echo
    kubectl get secret "$SECRET_NAME" -n "$NS"
    echo "Keys in $SECRET_NAME:"
    kubectl get secret "$SECRET_NAME" -n "$NS" -o json | jq -r '.data | keys[] | "  " + .'
    echo
    echo "Reminder: $SECRET_NAME is READ-ONLY bootstrap identity. Never point deploy-backup at it."

# Create a read-only service account in the SOURCE GCP project and grant it
# objectViewer on the source restic bucket. Only usable if you hold IAM admin
# on that project — otherwise ask its owner to run these three gcloud calls.
# --bucket defaults to the arangodb-backup stack's properties.bucket (source
# cluster env). --source-project defaults to PROJECT_ID. The bucket is
# verified to exist before any IAM change.
# Usage: just arangodb grant-source-bucket-reader [--bucket <name>] [--source-project <id>] [--sa-name <n>] [--key-file <path>] [--stack <name>]
[arg("bucket", long="bucket", short="b", help="SOURCE GCS bucket holding the restic repository (optional; inferred from the arangodb-backup stack config when omitted)")]
[arg("source_project", long="source-project", short="p", help="SOURCE GCP project id (defaults to PROJECT_ID env var)")]
[arg("sa_name", long="sa-name", short="a", help="Service account short name to create/reuse")]
[arg("key_file", long="key-file", short="f", help="Where to write the JSON key (default credentials/<source-project>/<sa-name>.json)")]
[arg("stack", long="stack", short="s", help="Pulumi stack for bucket inference (defaults to PULUMI_STACK; only needed when --bucket is omitted)")]
[group('arangodb')]
[no-cd]
grant-source-bucket-reader bucket="" source_project="" sa_name="arangodb-restic-reader" key_file="" stack="":
    #!/usr/bin/env bash
    set -euo pipefail

    SOURCE_BUCKET="{{ bucket }}"
    SOURCE_PROJECT="{{ source_project }}"
    [ -z "${SOURCE_PROJECT}" ] && SOURCE_PROJECT="${PROJECT_ID:-}"
    SA_NAME="{{ sa_name }}"
    KEY_FILE="{{ key_file }}"

    if [[ -z "$SOURCE_PROJECT" ]]; then
        echo "Error: --source-project (or PROJECT_ID) is required." >&2
        exit 1
    fi

    # Inference fallback: the source bucket name is owned by this cluster's
    # arangodb-backup stack, so read it from that stack's config. Read the
    # local Pulumi.<stack>.yaml directly (no backend login needed); `pulumi
    # config get` is only a fallback because it insists on resolving the
    # cloud URL even for a purely local read. Explicit --bucket skips this
    # entirely (no cluster env required).
    if [[ -z "$SOURCE_BUCKET" ]]; then
        STACK=$(just arangodb _require-stack --stack "{{ stack }}") || exit 1
        STACK_YAML="arangodb-backup/Pulumi.${STACK}.yaml"
        if [[ -f "$STACK_YAML" ]]; then
            SOURCE_BUCKET=$(yq -r '.config."arangodb-backup:properties".bucket' "$STACK_YAML" 2>/dev/null || true)
        fi
        if [[ -z "$SOURCE_BUCKET" ]] && command -v pulumi >/dev/null 2>&1; then
            SOURCE_BUCKET=$(pulumi -C arangodb-backup config get --stack "$STACK" --path properties.bucket 2>&1 || true)
            [[ "$SOURCE_BUCKET" == *"error:"* ]] && SOURCE_BUCKET=""
        fi
        if [[ -z "$SOURCE_BUCKET" ]]; then
            echo "Error: could not infer the source bucket from ${STACK_YAML} — pass --bucket explicitly, or deploy the backup first (just arangodb deploy-backup)." >&2
            exit 1
        fi
        echo "Inferred source bucket from arangodb-backup stack '$STACK': $SOURCE_BUCKET"
    fi

    # Preflight: verify the bucket exists BEFORE any IAM mutation, so a typo
    # cannot grant objectViewer on the wrong project's namespace.
    if ! gcloud storage buckets describe "gs://${SOURCE_BUCKET}" \
            --project "${SOURCE_PROJECT}" --format="value(name)" >/dev/null 2>&1; then
        echo "Error: bucket 'gs://${SOURCE_BUCKET}' not found in project '${SOURCE_PROJECT}' (or you lack access to it)." >&2
        exit 1
    fi

    SA_EMAIL="${SA_NAME}@${SOURCE_PROJECT}.iam.gserviceaccount.com"
    KEY_FILE="${KEY_FILE:-credentials/${SOURCE_PROJECT}/${SA_NAME}.json}"

    echo "Source project : ${SOURCE_PROJECT}"
    echo "Source bucket  : gs://${SOURCE_BUCKET}"
    echo "Service account: ${SA_EMAIL}"
    echo "Key file       : ${KEY_FILE}"
    echo

    # SA + bucket objectViewer + key converge in the SOURCE project
    # (idempotent; ordering SA → binding → key, stop-on-failure).
    go run ./cmd/cluster-ops sa setup-reader \
        --source-project "$SOURCE_PROJECT" --name "$SA_NAME" \
        --display-name "ArangoDB restic cross-project reader" \
        --bucket "$SOURCE_BUCKET" --role roles/storage.objectViewer \
        --key-file "$KEY_FILE"
    echo "Warning: service account keys accumulate. Audit with 'keys list' and delete unused ones."

    echo
    echo "Next: just arangodb configure-source-secrets --restic-password '<source pw>' --gcs-project '$SOURCE_PROJECT' --gcs-key-file '$KEY_FILE'"

# Deploy the backup bucket, CronJob and immediate Job, then wait for that Job.
# One command for: ensure-stack, preview, apply, Job wait, log tail, CronJob check.
# Usage: just arangodb deploy-backup [--namespace <ns>] [--stack <name>] [--retries <n>] [--interval <s>]
[arg("namespace", long="namespace", short="n", help="Namespace the backup Job runs in")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[arg("retries", long="retries", short="r", help="Job probe attempts (default 90)")]
[arg("interval", long="interval", short="i", help="Seconds between probes (default 10)")]
[group('arangodb')]
[no-cd]
deploy-backup namespace="" stack="" retries="90" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER="arangodb-backup"
    JOB="arangodb-backup-job"
    CRONJOB="arangodb-backup-cronjob"
    SOURCE_SECRET="dictycr-source"

    STACK=$(just arangodb _require-stack --stack "{{ stack }}")
    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack "$STACK" --folder "$FOLDER")

    just gcp-pulumi ensure-stack --folder "$FOLDER" --stack "$STACK"

    # Pin the GCP project for the pulumi-gcp provider. Without it, the provider
    # falls back to the GOOGLE_CLOUD_PROJECT env var, which can carry a stale
    # value from another cluster env — bucket creates then target the wrong
    # project and fail 403 (same failure as cloudnative-pg-cluster before the
    # gcp:project pin). The env file also sets GOOGLE_CLOUD_PROJECT, but the
    # stack config wins and is immune to shell leaks.
    PROJECT="${PROJECT_ID:-}"
    if [[ -z "$PROJECT" ]]; then
        echo "Error: no GCP project id — enter 'just cluster-env' (it exports PROJECT_ID) or pass --project." >&2
        exit 1
    fi
    just gcp-pulumi set-config --folder "$FOLDER" --stack "$STACK" \
        --key 'gcp:project' --value "$PROJECT"

    # Hard guard, not just documentation: `dictycr-source` is the read-only
    # identity for the FOREIGN source project. Backing up through it would
    # attempt writes into someone else's bucket with a credential that has no
    # write permission, and would point this cluster's backups at the wrong
    # repository. Ongoing backups must always use `dictycr`.
    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"
    for key in resticSecret bucketSecret projectSecret; do
        configured=$(pulumi -C "$FOLDER" config get --stack "$STACK" --path "properties.${key}.name" 2>/dev/null || true)
        if [[ "$configured" == "$SOURCE_SECRET" ]]; then
            echo "Error: properties.${key}.name is '$SOURCE_SECRET' on $FOLDER stack '$STACK'." >&2
            echo "That Secret is the read-only cross-project BOOTSTRAP identity and must never drive backups." >&2
            echo "Fix: set it back to 'dictycr' (re-run configure-backup-secrets with the NEW project key if needed)." >&2
            exit 1
        fi
    done
    just gcp-pulumi preview --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi create-resource --folder "$FOLDER" --stack "$STACK"

    just arangodb _wait-job --namespace "$NS" --job "$JOB" \
        --retries "{{ retries }}" --interval "{{ interval }}"

    echo
    echo "Backup log tail (restic summary should be at the end):"
    kubectl logs -n "$NS" "job/$JOB" --tail=30 || \
        echo "Job already removed by its 15-minute TTL — nothing left to tail."

    echo
    kubectl get cronjob -n "$NS" "$CRONJOB"

# Apply one of the optional loader projects (arangodb-dataloader,
# load-content-from-s3, load-uniprot-mapping).
# One command for: stack config check, ensure-stack, preview, apply, Job listing.
# The namespace comes from properties.namespace of the stack file. An explicit
# --namespace that does not match it fails before any change.
# Usage: just arangodb deploy-loader --folder <project> [--namespace <ns>] [--stack <name>]
[arg("folder", long="folder", short="f", help="Loader project folder (required)")]
[arg("namespace", long="namespace", short="n", help="Namespace (defaults to properties.namespace; a mismatch fails)")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[group('arangodb')]
[no-cd]
deploy-loader folder namespace="" stack="":
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER={{ quote(folder) }}
    WANT_NS={{ quote(namespace) }}

    if [[ ! -f "$FOLDER/Pulumi.yaml" ]]; then
        echo "Error: '$FOLDER' is not a Pulumi project (no Pulumi.yaml)." >&2
        exit 1
    fi

    STACK=$(just arangodb _require-stack --stack {{ quote(stack) }})
    CFG="$FOLDER/Pulumi.$STACK.yaml"

    if [[ ! -f "$CFG" ]]; then
        echo "Error: $CFG does not exist." >&2
        echo "Author the stack config for '$STACK' before deploying." >&2
        exit 1
    fi

    PROJECT=$(yq -r '.name' "$FOLDER/Pulumi.yaml")
    NS=$(yq -r ".config.\"$PROJECT:properties\".namespace // \"\"" "$CFG")
    if [[ -z "$NS" ]]; then
        echo "Error: properties.namespace is not set in $CFG." >&2
        exit 1
    fi
    if [[ -n "$WANT_NS" && "$WANT_NS" != "$NS" ]]; then
        echo "Error: --namespace '$WANT_NS' does not match properties.namespace '$NS' in $CFG." >&2
        exit 1
    fi

    just gcp-pulumi ensure-stack --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi preview --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi create-resource --folder "$FOLDER" --stack "$STACK"

    echo
    kubectl get jobs -n "$NS"

# Run the restore Job that `configure-restore` set up, then follow it to the end.
# One command for: preview, apply, init-container wait, both container logs,
# Job completion, scratch PVC report. Every value is read back from the stack
# config, so it cannot drift from what configure-restore wrote.
# Usage: just arangodb apply-restore [--stack <name>] [--retries <n>] [--interval <s>]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[arg("retries", long="retries", short="r", help="Probe attempts per phase (default 180)")]
[arg("interval", long="interval", short="i", help="Seconds between probes (default 10)")]
[group('arangodb')]
[no-cd]
apply-restore stack="" retries="180" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER="arangodb-restore"
    RETRIES="{{ retries }}"
    INTERVAL="{{ interval }}"

    STACK=$(just arangodb _require-stack --stack "{{ stack }}")
    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"

    read_cfg() {
        local key="$1"
        if ! pulumi -C "$FOLDER" config get --stack "$STACK" --path "properties.$key" 2>/dev/null; then
            echo "Error: properties.$key is not set on $FOLDER stack '$STACK'." >&2
            echo "Run: just arangodb configure-restore --namespace <ns>" >&2
            exit 1
        fi
    }

    NS=$(read_cfg namespace)
    RESTORE_ID=$(read_cfg restoreId)
    SERVER=$(read_cfg server)
    SNAPSHOT=$(read_cfg snapshot)
    JOB="arangodb-restore-${RESTORE_ID}"

    echo
    echo "Restoring into ${NS}/${SERVER} as job ${JOB} from snapshot '${SNAPSHOT}'."
    echo

    just arangodb _refresh-before-job --folder "$FOLDER" --namespace "$NS" \
        --selector "app=arangodb-restore" --stack "$STACK"
    just gcp-pulumi preview --folder "$FOLDER" --stack "$STACK"
    just gcp-pulumi create-resource --folder "$FOLDER" --stack "$STACK"

    echo "Waiting for the restic-restore init container to finish..."
    for i in $(seq 1 "$RETRIES"); do
        phase=$(kubectl get pods -n "$NS" -l "restore-id=$RESTORE_ID" \
            -o jsonpath='{.items[0].status.initContainerStatuses[0].state.terminated.reason}' 2>/dev/null || true)
        code=$(kubectl get pods -n "$NS" -l "restore-id=$RESTORE_ID" \
            -o jsonpath='{.items[0].status.initContainerStatuses[0].state.terminated.exitCode}' 2>/dev/null || true)
        if [[ "$phase" == "Completed" ]]; then
            echo "restic-restore completed."
            break
        fi
        if [[ -n "$phase" && "$code" != "0" && -n "$code" ]]; then
            echo "Error: restic-restore terminated with reason '$phase' (exit $code)." >&2
            kubectl logs -n "$NS" "job/$JOB" -c restic-restore --tail=100 || true
            exit 1
        fi
        echo "Waiting for restic-restore (try $i/$RETRIES)..."
        sleep "$INTERVAL"
    done

    echo
    echo "--- restic-restore log ---"
    kubectl logs -n "$NS" "job/$JOB" -c restic-restore --tail=50 || true

    just arangodb _wait-job --namespace "$NS" --job "$JOB" \
        --retries "$RETRIES" --interval "$INTERVAL"

    echo
    echo "--- arangorestore log ---"
    kubectl logs -n "$NS" "job/$JOB" -c arangorestore --tail=50 || true

    echo
    kubectl get pvc -n "$NS" -l type=arangodb-restore-scratch || true
    echo
    echo "Job and scratch PVC self-delete 1 hour after finishing (ttlSecondsAfterFinished: 3600)."
    echo "Destroy the stack when done inspecting: just gcp-pulumi remove-resource --folder $FOLDER --stack $STACK"

# Point the arangodb-restore stack at the SOURCE project's restic repository
# for a cross-project first load (docs/arangodb-deploy.md §4). Separate from
# configure-restore on purpose: this one targets the FOREIGN source bucket with
# the read-only identity and `noLock: true`. `--snapshot` is optional on both —
# omitted or `latest` resolves to the newest snapshot and echoes the resolved id.
# `--database` narrows the run to one database exactly like configure-restore:
# same read-only preflight, same refusal to touch an existing target database
# without `--overwrite yes`, same foreign-bucket teardown via reset-restore-config.
# Usage: just arangodb configure-bootstrap --namespace <ns> --bucket <source-bucket> [--snapshot <id>] [--server <svc>] [--restore-id <id>] [--secret <name>] [--database <db>] [--overwrite yes|no] [--stack <name>]
[arg("namespace", long="namespace", short="n", help="Target namespace to restore into (required)")]
[arg("bucket", long="bucket", short="b", help="SOURCE GCS bucket holding the restic repository (required)")]
[arg("snapshot", long="snapshot", short="p", help="Restic snapshot id (optional; omit or 'latest' resolves to the newest snapshot in the source repo)")]
[arg("server", long="server", short="v", help="Coordinator Service name (default: auto-discover, else 'arangodb')")]
[arg("restore_id", long="restore-id", short="i", help="DNS-1123 restore id (default: bootstrap-<UTC timestamp>)")]
[arg("secret", long="secret", short="c", help="Secret holding the SOURCE resticPass/gcsProject/gcsCredentials")]
[arg("database", long="database", short="d", help="Import only this database (default: whole instance)")]
[arg("overwrite", long="overwrite", short="w", help="Replace an existing target database: yes|no (default no)")]
[arg("stack", long="stack", short="k", help="Pulumi stack name (defaults to PULUMI_STACK)")]
[group('arangodb')]
[no-cd]
configure-bootstrap namespace bucket snapshot="" server="" restore_id="" secret="dictycr-source" stack="" database="" overwrite="no":
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER="arangodb-restore"
    NAMESPACE="{{ namespace }}"
    BUCKET="{{ bucket }}"
    SNAPSHOT="{{ snapshot }}"
    SERVER="{{ server }}"
    RESTORE_ID="{{ restore_id }}"
    SECRET="{{ secret }}"
    DATABASE="{{ database }}"
    OVERWRITE="{{ overwrite }}"

    # Same 63-char Job-name budget arangodb-restore/types.go enforces.
    MAX_RESTORE_ID_LEN=46

    if [[ -z "$NAMESPACE" ]]; then
        echo "Error: --namespace is required; there is no safe default restore target." >&2
        exit 1
    fi
    if [[ -z "$BUCKET" ]]; then
        echo "Error: --bucket is required; pass the SOURCE project's restic bucket." >&2
        exit 1
    fi

    # Snapshot is optional: omitted (or the literal "latest") resolves to the
    # newest snapshot in the SOURCE repository via a read-only restic pod run.
    # The resolved id is echoed and later recorded in the arangodb-restore
    # stack config, so the effective RPO stays auditable. An explicit id pins
    # the restore exactly as before.
    if [[ -z "$SNAPSHOT" || "$SNAPSHOT" == "latest" ]]; then
        SNAPSHOT=$(just arangodb _restic-snapshots-json \
            --namespace "$NAMESPACE" \
            --bucket "$BUCKET" \
            --secret "$SECRET" \
            | jq -r 'sort_by(.time) | last | .id')
        if [[ ! "$SNAPSHOT" =~ ^[a-f0-9]{64}$ ]]; then
            echo "Error: could not resolve the latest snapshot id — pass --snapshot explicitly." >&2
            exit 1
        fi
        echo "Resolved latest snapshot: $SNAPSHOT"
    elif [[ ! "$SNAPSHOT" =~ ^[a-f0-9]{8,64}$ ]]; then
        echo "Error: snapshot '$SNAPSHOT' is not a restic snapshot id (expected 8-64 lowercase hex chars, or omit / 'latest' for the newest)." >&2
        exit 1
    fi

    # Same single-database rules configure-restore and arangodb-restore/types.go
    # enforce: yes/no with true/false accepted, overwrite only with --database.
    case "$OVERWRITE" in
        yes|true) OVERWRITE_VALUE="true" ;;
        no|false|"") OVERWRITE_VALUE="false" ;;
        *)
            echo "Error: --overwrite takes yes or no; got '$OVERWRITE'." >&2
            exit 1
            ;;
    esac
    if [[ "$OVERWRITE_VALUE" == "true" && -z "$DATABASE" ]]; then
        echo "Error: --overwrite needs --database — overwriting only applies to a single-database import." >&2
        exit 1
    fi
    if [[ -n "$DATABASE" && ! "$DATABASE" =~ ^[a-zA-Z_][a-zA-Z0-9_-]{0,63}$ ]]; then
        echo "Error: --database '$DATABASE' must be a valid ArangoDB database name: an ASCII letter or" >&2
        echo "       underscore, then letters, digits, underscores or hyphens, at most 64 chars." >&2
        exit 1
    fi

    STACK=$(just arangodb _require-stack --stack {{ quote(stack) }})

    if [[ -z "$SERVER" ]]; then
        echo "Discovering coordinator Service in namespace '$NAMESPACE' (label arango_deployment=arangodb)..."
        SERVER=$(kubectl get svc -n "$NAMESPACE" -l arango_deployment=arangodb \
            -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
            | grep -v -E -- '-(int|ea)$' \
            | grep -v -E -- '-(agnt|crdn|prmr|sngl)-' \
            | head -n1 || true)
        if [[ -z "$SERVER" ]]; then
            SERVER="arangodb"
            echo "Warning: no coordinator Service found (or kubectl unreachable) — falling back to '$SERVER'. Override with --server." >&2
        else
            echo "Discovered coordinator Service: $SERVER"
        fi
    fi

    if [[ -z "$RESTORE_ID" ]]; then
        RESTORE_ID="bootstrap-$(date -u +%Y%m%d-%H%M%S)"
    fi
    if [[ ! "$RESTORE_ID" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
        echo "Error: restore id '$RESTORE_ID' must be a DNS-1123 label: lowercase alphanumeric and hyphens, not starting or ending with a hyphen." >&2
        exit 1
    fi
    if (( ${#RESTORE_ID} > MAX_RESTORE_ID_LEN )); then
        echo "Error: restore id '$RESTORE_ID' is ${#RESTORE_ID} chars, must be at most ${MAX_RESTORE_ID_LEN} so the Job name stays under the 63-char limit." >&2
        exit 1
    fi

    CONFIRM_TARGET="${NAMESPACE}/${SERVER}/${RESTORE_ID}"

    # --- single-database preflight (read-only, before any mutation) --------
    if [[ -n "$DATABASE" ]]; then
        just arangodb _preflight-database-restore \
            --namespace "$NAMESPACE" \
            --server "$SERVER" \
            --database "$DATABASE" \
            --bucket "$BUCKET" \
            --secret "$SECRET" \
            --snapshot "$SNAPSHOT" \
            --stack "$STACK" \
            --overwrite "$OVERWRITE"
    fi

    echo
    echo "arangodb-restore BOOTSTRAP configuration (cross-project first load)"
    echo "  namespace     : ${NAMESPACE}"
    echo "  server        : ${SERVER}"
    echo "  restoreId     : ${RESTORE_ID}"
    echo "  source bucket : ${BUCKET}"
    echo "  snapshot      : ${SNAPSHOT}"
    echo "  source secret : ${SECRET}"
    echo "  noLock        : true (read-only SA cannot write a restic lock)"
    echo "  confirmTarget : ${CONFIRM_TARGET}"
    echo "  job name      : arangodb-restore-${RESTORE_ID}"
    if [[ -n "$DATABASE" ]]; then
        echo "  database      : ${DATABASE} (single-database import)"
        echo "  overwrite     : ${OVERWRITE_VALUE}"
    else
        echo "  scope         : whole instance (all databases)"
    fi
    echo

    just gcp-pulumi ensure-stack --folder "$FOLDER" --stack "$STACK"
    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"

    # Overlay on the DR template: target identity, the SOURCE bucket, the three
    # SOURCE secret NAMES (keys keep their dictycr-compatible names), noLock,
    # and — for a single-database import — the database/overwrite pair.
    SET_ARGS=(
        --path
        --plaintext "arangodb-restore:properties.namespace=$NAMESPACE"
        --plaintext "arangodb-restore:properties.server=$SERVER"
        --plaintext "arangodb-restore:properties.restoreId=$RESTORE_ID"
        --plaintext "arangodb-restore:properties.snapshot=$SNAPSHOT"
        --plaintext "arangodb-restore:properties.confirmTarget=$CONFIRM_TARGET"
        --plaintext "arangodb-restore:properties.bucket=$BUCKET"
        --plaintext "arangodb-restore:properties.resticSecret.name=$SECRET"
        --plaintext "arangodb-restore:properties.resticSecret.key=resticPass"
        --plaintext "arangodb-restore:properties.bucketSecret.name=$SECRET"
        --plaintext "arangodb-restore:properties.bucketSecret.key=gcsCredentials"
        --plaintext "arangodb-restore:properties.projectSecret.name=$SECRET"
        --plaintext "arangodb-restore:properties.projectSecret.key=gcsProject"
        --plaintext "arangodb-restore:properties.noLock=true"
    )
    if [[ -n "$DATABASE" ]]; then
        SET_ARGS+=(
            --plaintext "arangodb-restore:properties.database=$DATABASE"
            --plaintext "arangodb-restore:properties.overwrite=$OVERWRITE_VALUE"
        )
    fi
    pulumi -C "$FOLDER" config set-all --stack "$STACK" "${SET_ARGS[@]}"

    # Stale-value guard: a whole-instance first load must never inherit an
    # earlier single-database filter.
    if [[ -z "$DATABASE" ]]; then
        for key in database overwrite; do
            pulumi -C "$FOLDER" config rm --stack "$STACK" --path "properties.$key" 2>/dev/null || true
        done
    fi

    echo
    echo "Bootstrap config written. Run 'just arangodb reset-restore-config' when done"
    echo "(bootstrap-from-snapshot does that for you, even on failure)."

# Put the arangodb-restore stack back on the DR defaults after a bootstrap:
# this cluster's own bucket + `dictycr`, locking re-enabled, target cleared.
# Without this a later DR drill would silently read the FOREIGN source bucket.
# Usage: just arangodb reset-restore-config [--stack <name>]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[group('arangodb')]
[no-cd]
reset-restore-config stack="":
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER="arangodb-restore"
    PROD_BUCKET="restic-arangodb-backup-prod"
    PROD_SECRET="dictycr"

    STACK=$(just arangodb _require-stack --stack "{{ stack }}")
    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"

    pulumi -C "$FOLDER" config set-all --stack "$STACK" --path \
        --plaintext "arangodb-restore:properties.bucket=$PROD_BUCKET" \
        --plaintext "arangodb-restore:properties.resticSecret.name=$PROD_SECRET" \
        --plaintext "arangodb-restore:properties.bucketSecret.name=$PROD_SECRET" \
        --plaintext "arangodb-restore:properties.projectSecret.name=$PROD_SECRET" \
        --plaintext "arangodb-restore:properties.noLock=false"

    # Clearing these forces a fresh configure-restore / configure-bootstrap
    # next time instead of reusing a stale target identity.
    for key in snapshot restoreId confirmTarget database overwrite; do
        pulumi -C "$FOLDER" config rm --stack "$STACK" --path "properties.$key" 2>/dev/null || true
    done

    echo
    echo "arangodb-restore reset to DR defaults:"
    echo "  bucket  : $PROD_BUCKET"
    echo "  secrets : $PROD_SECRET (restic/bucket/project)"
    echo "  noLock  : false"
    echo "  snapshot/restoreId/confirmTarget/database/overwrite cleared"

# Internal: narrow cleanup used by restore-database's EXIT trap — clears only
# the single-database keys and leaves bucket/secrets/noLock alone (that run
# never touched them). It runs from a trap, so it must stay best-effort: a
# failed config rm must not turn a completed restore into a failed one.
# Usage: just arangodb _reset-single-database-config --stack <name>
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[group('arangodb')]
[private]
[no-cd]
_reset-single-database-config stack:
    #!/usr/bin/env bash
    set -euo pipefail

    FOLDER="arangodb-restore"
    STACK=$(just arangodb _require-stack --stack {{ quote(stack) }})
    export GOOGLE_APPLICATION_CREDENTIALS="${PULUMI_GCP_CREDENTIALS}"

    for key in database overwrite; do
        pulumi -C "$FOLDER" config rm --stack "$STACK" --path "properties.$key" 2>/dev/null || true
    done
    echo "Cleared properties.database and properties.overwrite on the $FOLDER stack '$STACK'."

# One command for the cross-project first load: configure-bootstrap, then the
# existing apply-restore, then reset-restore-config via trap (so the stack is
# never left pointing at the foreign bucket, even if the restore fails).
# Usage: just arangodb bootstrap-from-snapshot --namespace <ns> --bucket <source-bucket> [--snapshot <id>] [--server <svc>] [--restore-id <id>] [--secret <name>] [--stack <name>] [--retries <n>] [--interval <s>]
[arg("namespace", long="namespace", short="n", help="Target namespace to restore into (required)")]
[arg("bucket", long="bucket", short="b", help="SOURCE GCS bucket holding the restic repository (required)")]
[arg("snapshot", long="snapshot", short="p", help="Restic snapshot id (optional; defaults to the newest snapshot in the repo)")]
[arg("server", long="server", short="v", help="Coordinator Service name (default: auto-discover, else 'arangodb')")]
[arg("restore_id", long="restore-id", short="i", help="DNS-1123 restore id (default: bootstrap-<UTC timestamp>)")]
[arg("secret", long="secret", short="c", help="Secret holding the SOURCE resticPass/gcsProject/gcsCredentials")]
[arg("stack", long="stack", short="k", help="Pulumi stack name (defaults to PULUMI_STACK)")]
[arg("retries", long="retries", short="r", help="Probe attempts per phase (default 180)")]
[arg("interval", long="interval", short="t", help="Seconds between probes (default 10)")]
[group('arangodb')]
[no-cd]
bootstrap-from-snapshot namespace bucket snapshot="" server="" restore_id="" secret="dictycr-source" stack="" retries="180" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    STACK=$(just arangodb _require-stack --stack "{{ stack }}")

    # Reset on EVERY exit path. A failed bootstrap that left the stack pointing
    # at the foreign source bucket is exactly how a later DR drill would read
    # the wrong repository, so the reset must not depend on success.
    trap 'just arangodb reset-restore-config --stack "$STACK" || true' EXIT

    just arangodb configure-bootstrap \
        --namespace "{{ namespace }}" \
        --bucket "{{ bucket }}" \
        --snapshot "{{ snapshot }}" \
        --server "{{ server }}" \
        --restore-id "{{ restore_id }}" \
        --secret "{{ secret }}" \
        --stack "$STACK"

    just arangodb apply-restore \
        --stack "$STACK" \
        --retries "{{ retries }}" \
        --interval "{{ interval }}"

    echo
    echo "Bootstrap restore finished. Next steps:"
    echo "  1. Spot-check a restored database has documents."
    echo "  2. just arangodb finalize-bootstrap --app-user '<existing-user>' --app-password '<new-destination-password>'"
    echo "  3. just arangodb deploy-backup (uses dictycr, never dictycr-source)."

# Restore ONE database into this cluster from its own backup bucket, at the
# snapshot's point in time. Wraps `configure-restore --database` (same
# read-only preflights, same confirmTarget gate) plus apply-restore, and clears
# the single-database keys from the stack on EVERY exit path — so a failed run
# cannot leave a later whole-instance DR drill quietly narrowed to one database.
# Usage: just arangodb restore-database --namespace <ns> --database <db> [--snapshot <id|latest>] [--overwrite yes|no] [--server <svc>] [--restore-id <id>] [--stack <name>] [--retries <n>] [--interval <s>]
[arg("namespace", long="namespace", short="n", help="Target namespace to restore into (required)")]
[arg("database", long="database", short="d", help="Database to restore (required)")]
[arg("snapshot", long="snapshot", short="p", help="Restic snapshot id, or 'latest' (default latest)")]
[arg("overwrite", long="overwrite", short="w", help="Replace an existing target database: yes|no (default no)")]
[arg("server", long="server", short="v", help="Coordinator Service name (default: auto-discover, else 'arangodb')")]
[arg("restore_id", long="restore-id", short="i", help="DNS-1123 restore id (default: dbrestore-<UTC timestamp>)")]
[arg("stack", long="stack", short="k", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[arg("retries", long="retries", short="r", help="Probe attempts per phase (default 180)")]
[arg("interval", long="interval", short="t", help="Seconds between probes (default 10)")]
[group('arangodb')]
[no-cd]
restore-database namespace database snapshot="latest" overwrite="no" server="" restore_id="" stack="" retries="180" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    NAMESPACE="{{ namespace }}"
    DATABASE="{{ database }}"
    SNAPSHOT="{{ snapshot }}"
    OVERWRITE="{{ overwrite }}"
    SERVER="{{ server }}"
    RESTORE_ID="{{ restore_id }}"
    STACK=$(just arangodb _require-stack --stack "{{ stack }}")

    if [[ -z "$NAMESPACE" ]]; then
        echo "Error: --namespace is required; there is no safe default restore target." >&2
        exit 1
    fi
    if [[ -z "$DATABASE" ]]; then
        echo "Error: --database is required; use configure-restore + apply-restore for a whole-instance restore." >&2
        exit 1
    fi
    # An empty or `latest` --snapshot is pinned below, once the stack's own
    # bucket is known, and always BEFORE the preflight.
    if [[ -z "$RESTORE_ID" ]]; then
        RESTORE_ID="dbrestore-$(date -u +%Y%m%d-%H%M%S)"
    fi
    if [[ -z "$SERVER" ]]; then
        echo "Discovering coordinator Service in namespace '$NAMESPACE' (label arango_deployment=arangodb)..."
        SERVER=$(kubectl get svc -n "$NAMESPACE" -l arango_deployment=arangodb \
            -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
            | grep -v -E -- '-(int|ea)$' \
            | grep -v -E -- '-(agnt|crdn|prmr|sngl)-' \
            | head -n1 || true)
        if [[ -z "$SERVER" ]]; then
            SERVER="arangodb"
            echo "Warning: no coordinator Service found (or kubectl unreachable) — falling back to '$SERVER'. Override with --server." >&2
        else
            echo "Discovered coordinator Service: $SERVER"
        fi
    fi

    # This run reads THIS cluster's own bucket: the DR defaults in
    # arangodb-restore/Pulumi.<stack>.yaml (bucket + `dictycr`). A stack left
    # pointing at a foreign source bucket is a bug — configure-bootstrap's own
    # trap resets it, so seeing one here means reset-restore-config was skipped.
    CONFIG="arangodb-restore/Pulumi.${STACK}.yaml"
    if [[ ! -f "$CONFIG" ]]; then
        echo "Error: $CONFIG is missing; initialize the stack with 'just arangodb configure-restore --namespace <ns>'." >&2
        exit 1
    fi
    BUCKET=$(yq -r '.config."arangodb-restore:properties".bucket // ""' "$CONFIG")
    SECRET=$(yq -r '.config."arangodb-restore:properties".resticSecret.name // ""' "$CONFIG")
    if [[ -z "$BUCKET" || "$BUCKET" == "null" || -z "$SECRET" || "$SECRET" == "null" ]]; then
        echo "Error: could not read bucket/resticSecret.name from $CONFIG." >&2
        echo "       Run 'just arangodb reset-restore-config --stack $STACK' to restore the DR defaults." >&2
        exit 1
    fi

    # Assert the DR identity instead of assuming it. import-database's trap runs
    # reset-restore-config with `|| true`, so a failed reset can leave the
    # foreign source overlay on disk — and this recipe would then read another
    # project's bucket while claiming to be a same-cluster restore.
    STACK_NOLOCK=$(yq -r '.config."arangodb-restore:properties".noLock // "false"' "$CONFIG")
    if [[ "$SECRET" == "dictycr-source" || "$STACK_NOLOCK" == "true" ]]; then
        echo "Error: the arangodb-restore stack still carries a cross-project bootstrap overlay (resticSecret.name '$SECRET', noLock '$STACK_NOLOCK')." >&2
        echo "       Run 'just arangodb reset-restore-config --stack $STACK' before a same-cluster restore," >&2
        echo "       or use 'just arangodb import-database' for a cross-cluster one." >&2
        exit 1
    fi

    # Pin an omitted / `latest` --snapshot to a concrete id BEFORE the preflight:
    # the preflight proves one snapshot holds this database, and the Job must
    # restore exactly that snapshot. Left as `latest`, a CronJob backup landing
    # between the check and the Job would restore a point in time nobody
    # inspected, and the run would report no auditable recovery point at all.
    if [[ -z "$SNAPSHOT" || "$SNAPSHOT" == "latest" ]]; then
        SNAPSHOT=$(just arangodb _restic-snapshots-json \
            --namespace "$NAMESPACE" \
            --bucket "$BUCKET" \
            --secret "$SECRET" \
            | jq -r 'sort_by(.time) | last | .id')
        if [[ ! "$SNAPSHOT" =~ ^[a-f0-9]{64}$ ]]; then
            echo "Error: could not resolve the newest snapshot in gs://$BUCKET — pass --snapshot explicitly." >&2
            exit 1
        fi
        echo "Pinned newest snapshot: $SNAPSHOT"
    fi

    # --- preflight, read-only, before the first mutation -------------------
    just arangodb _assert-no-running-jobs --namespace "$NAMESPACE" --selector app=arangodb-restore
    just arangodb _preflight-database-restore \
        --namespace "$NAMESPACE" \
        --server "$SERVER" \
        --database "$DATABASE" \
        --bucket "$BUCKET" \
        --secret "$SECRET" \
        --snapshot "$SNAPSHOT" \
        --stack "$STACK" \
        --overwrite "$OVERWRITE"

    # Whole-instance DR posture on EVERY exit path, failed restore included.
    trap 'just arangodb _reset-single-database-config --stack "$STACK" || true' EXIT

    OVERWRITE_FLAG=""
    if [[ "$OVERWRITE" == "yes" || "$OVERWRITE" == "true" ]]; then
        OVERWRITE_FLAG="--overwrite yes"
    fi

    # ${OVERWRITE_FLAG} stays unquoted on purpose: it is either an empty string
    # or the two-word flag pair, and quoting would pass it as one argument.
    just arangodb configure-restore \
        --namespace "$NAMESPACE" \
        --database "$DATABASE" \
        --snapshot "$SNAPSHOT" \
        --server "$SERVER" \
        --restore-id "$RESTORE_ID" \
        --stack "$STACK" \
        ${OVERWRITE_FLAG}

    just arangodb apply-restore \
        --stack "$STACK" \
        --retries "{{ retries }}" \
        --interval "{{ interval }}"

    echo
    echo "Verifying database '$DATABASE' on $SERVER..."
    just arangodb _database-has-collections \
        --namespace "$NAMESPACE" \
        --server "$SERVER" \
        --database "$DATABASE" \
        --stack "$STACK"

    echo
    echo "Single-database restore of '$DATABASE' finished."
    echo "  point in time : snapshot '$SNAPSHOT' in gs://$BUCKET"
    echo "  users/grants are NOT restored (they live in _system) — run 'just arangodb create-databases' and 'just arangodb configure-app-credentials' if the app user is missing."
    echo "  single-database keys are cleared from the arangodb-restore stack on exit; 'just arangodb reset-restore-config' also restores the DR defaults."

# Import ONE database from ANOTHER project's restic bucket (the cross-cluster
# case). Same shape as restore-database, but the config overlay points this
# cluster's arangodb-restore stack at the SOURCE bucket with the read-only
# `dictycr-source` identity, so the EXIT trap is the broader
# reset-restore-config: bucket, secrets, noLock and every single-database key.
# Usage: just arangodb import-database --namespace <ns> --bucket <source-bucket> --database <db> [--snapshot <id|latest>] [--overwrite yes|no] [--secret <name>] [--server <svc>] [--restore-id <id>] [--stack <name>] [--retries <n>] [--interval <s>]
[arg("namespace", long="namespace", short="n", help="Target namespace to restore into (required)")]
[arg("bucket", long="bucket", short="b", help="SOURCE GCS bucket holding the restic repository (required)")]
[arg("database", long="database", short="d", help="Database to import (required)")]
[arg("snapshot", long="snapshot", short="p", help="Restic snapshot id, or 'latest' (default latest)")]
[arg("overwrite", long="overwrite", short="w", help="Replace an existing target database: yes|no (default no)")]
[arg("secret", long="secret", short="c", help="Secret holding the SOURCE resticPass/gcsProject/gcsCredentials")]
[arg("server", long="server", short="v", help="Coordinator Service name (default: auto-discover, else 'arangodb')")]
[arg("restore_id", long="restore-id", short="i", help="DNS-1123 restore id (default: import-<UTC timestamp>)")]
[arg("stack", long="stack", short="k", help="Pulumi stack name (defaults to PULUMI_STACK; no dev fallback)")]
[arg("retries", long="retries", short="r", help="Probe attempts per phase (default 180)")]
[arg("interval", long="interval", short="t", help="Seconds between probes (default 10)")]
[group('arangodb')]
[no-cd]
import-database namespace bucket database snapshot="" overwrite="no" secret="dictycr-source" server="" restore_id="" stack="" retries="180" interval="10":
    #!/usr/bin/env bash
    set -euo pipefail

    NAMESPACE="{{ namespace }}"
    BUCKET="{{ bucket }}"
    DATABASE="{{ database }}"
    SNAPSHOT="{{ snapshot }}"
    OVERWRITE="{{ overwrite }}"
    SECRET="{{ secret }}"
    SERVER="{{ server }}"
    RESTORE_ID="{{ restore_id }}"
    STACK=$(just arangodb _require-stack --stack "{{ stack }}")

    if [[ -z "$NAMESPACE" ]]; then
        echo "Error: --namespace is required; there is no safe default restore target." >&2
        exit 1
    fi
    if [[ -z "$BUCKET" ]]; then
        echo "Error: --bucket is required; pass the SOURCE project's restic bucket." >&2
        exit 1
    fi
    if [[ -z "$DATABASE" ]]; then
        echo "Error: --database is required; use bootstrap-from-snapshot for a whole-instance first load." >&2
        exit 1
    fi

    # Pin an omitted / `latest` --snapshot to a concrete id BEFORE the preflight,
    # so the snapshot the preflight proves is the snapshot the Job restores and
    # the closing summary names an auditable recovery point. configure-bootstrap
    # resolves the same value; pinning here keeps both halves on one id.
    if [[ -z "$SNAPSHOT" || "$SNAPSHOT" == "latest" ]]; then
        SNAPSHOT=$(just arangodb _restic-snapshots-json \
            --namespace "$NAMESPACE" \
            --bucket "$BUCKET" \
            --secret "$SECRET" \
            | jq -r 'sort_by(.time) | last | .id')
        if [[ ! "$SNAPSHOT" =~ ^[a-f0-9]{64}$ ]]; then
            echo "Error: could not resolve the newest snapshot in gs://$BUCKET — pass --snapshot explicitly." >&2
            exit 1
        fi
        echo "Pinned newest source snapshot: $SNAPSHOT"
    fi
    if [[ -z "$RESTORE_ID" ]]; then
        RESTORE_ID="import-$(date -u +%Y%m%d-%H%M%S)"
    fi
    if [[ -z "$SERVER" ]]; then
        echo "Discovering coordinator Service in namespace '$NAMESPACE' (label arango_deployment=arangodb)..."
        SERVER=$(kubectl get svc -n "$NAMESPACE" -l arango_deployment=arangodb \
            -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
            | grep -v -E -- '-(int|ea)$' \
            | grep -v -E -- '-(agnt|crdn|prmr|sngl)-' \
            | head -n1 || true)
        if [[ -z "$SERVER" ]]; then
            SERVER="arangodb"
            echo "Warning: no coordinator Service found (or kubectl unreachable) — falling back to '$SERVER'. Override with --server." >&2
        else
            echo "Discovered coordinator Service: $SERVER"
        fi
    fi

    # --- preflight, read-only, before the first mutation -------------------
    just arangodb _assert-no-running-jobs --namespace "$NAMESPACE" --selector app=arangodb-restore
    just arangodb _preflight-database-restore \
        --namespace "$NAMESPACE" \
        --server "$SERVER" \
        --database "$DATABASE" \
        --bucket "$BUCKET" \
        --secret "$SECRET" \
        --snapshot "$SNAPSHOT" \
        --stack "$STACK" \
        --overwrite "$OVERWRITE"

    # The foreign-bucket overlay must never outlive this command, even on
    # failure — reset-restore-config also clears the single-database keys.
    trap 'just arangodb reset-restore-config --stack "$STACK" || true' EXIT

    OVERWRITE_FLAG=""
    if [[ "$OVERWRITE" == "yes" || "$OVERWRITE" == "true" ]]; then
        OVERWRITE_FLAG="--overwrite yes"
    fi

    just arangodb configure-bootstrap \
        --namespace "$NAMESPACE" \
        --bucket "$BUCKET" \
        --database "$DATABASE" \
        --snapshot "$SNAPSHOT" \
        --server "$SERVER" \
        --restore-id "$RESTORE_ID" \
        --secret "$SECRET" \
        --stack "$STACK" \
        ${OVERWRITE_FLAG}

    just arangodb apply-restore \
        --stack "$STACK" \
        --retries "{{ retries }}" \
        --interval "{{ interval }}"

    echo
    echo "Verifying database '$DATABASE' on $SERVER..."
    just arangodb _database-has-collections \
        --namespace "$NAMESPACE" \
        --server "$SERVER" \
        --database "$DATABASE" \
        --stack "$STACK"

    echo
    echo "Single-database import of '$DATABASE' finished."
    echo "  point in time : snapshot '$SNAPSHOT' in gs://$BUCKET"
    echo "  users/grants are NOT restored (they live in _system) — run 'just arangodb finalize-bootstrap --app-user <user> --app-password <password>' to rotate root and the app password, then verify."
    echo "  the arangodb-restore stack is reset to its DR defaults on exit (bucket, secrets, noLock, database, overwrite)."

# Internal: run `restic snapshots --json` against <bucket> as a short-lived Job
# in <namespace>, using resticPass/gcsProject/gcsCredentials from <secret>.
# Emits ONLY the restic JSON array on stdout. Used by list-snapshots-in-cluster
# and bootstrap-from-snapshot (--snapshot inference).
# --no-lock is required for the SOURCE repository: its reader SA is read-only
# (roles/storage.objectViewer) and cannot create restic lock objects. Listing
# never mutates the repo, so --no-lock is safe for the own-bucket case too.
# Usage: JSON=$(just arangodb _restic-snapshots-json --namespace <ns> --bucket <b> --secret <name> [--image <ref>])
[arg("namespace", long="namespace", short="n", help="Namespace holding the restic secret")]
[arg("bucket", long="bucket", short="b", help="GCS restic bucket")]
[arg("secret", long="secret", short="c", help="Secret holding resticPass/gcsProject/gcsCredentials")]
[arg("image", long="image", short="m", help="restic image reference")]
[group('arangodb')]
[no-cd]
_restic-snapshots-json namespace bucket secret image="restic/restic:0.17.0":
    #!/usr/bin/env bash
    set -euo pipefail
    # The binary runs restic as a batch/v1 Job (backoffLimit 0, a deadline,
    # and a TTL), mounts the GCS key from the Secret, and prints only the
    # validated JSON array.
    exec just arangodb _cluster-ops arangodb restic-snapshots \
        --namespace {{ quote(namespace) }} --bucket {{ quote(bucket) }} \
        --secret {{ quote(secret) }} --image {{ quote(image) }}

# Internal: assert that a restic snapshot contains a path, printing the
# matching entries. This is how a single-database restore proves
# /arangodump/<db> exists BEFORE it writes any stack config: without the
# check a typo'd --database matches nothing, restic restores an empty tree,
# and the failure only shows up after the restore Job exists.
# Wired exactly like _restic-snapshots-json (same secret/credential
# handling). --no-lock is always passed: the SOURCE repository's reader
# identity cannot create a restic lock object, and listing never mutates.
# Usage: just arangodb _restic-ls --namespace <ns> --bucket <b> --secret <name> --snapshot <id|latest> --path <p> [--image <ref>]
[arg("namespace", long="namespace", short="n", help="Namespace holding the restic secret")]
[arg("bucket", long="bucket", short="b", help="GCS restic bucket")]
[arg("secret", long="secret", short="c", help="Secret holding resticPass/gcsProject/gcsCredentials")]
[arg("snapshot", long="snapshot", short="s", help="Restic snapshot id, or 'latest'")]
[arg("path", long="path", short="p", help="Absolute path inside the snapshot, e.g. /arangodump/mydb")]
[arg("image", long="image", short="m", help="restic image reference")]
[group('arangodb')]
[private]
[no-cd]
_restic-ls namespace bucket secret snapshot path image="restic/restic:0.17.0":
    #!/usr/bin/env bash
    set -euo pipefail
    # The binary validates the path, runs `restic ls --json` as a batch/v1
    # Job, and prints the entries at or below the path. restic exits 0 on a
    # missing path, so zero entries is an error with a remedy.
    exec just arangodb _cluster-ops arangodb restic-ls \
        --namespace {{ quote(namespace) }} --bucket {{ quote(bucket) }} \
        --secret {{ quote(secret) }} --snapshot {{ quote(snapshot) }} \
        --path {{ quote(path) }} --image {{ quote(image) }}

# List restic snapshots from inside the cluster, using the same `dictycr`
# secret wiring the restore Job uses. No local restic, no kops state store.
# Usage: just arangodb list-snapshots-in-cluster --namespace <ns> [--bucket <b>] [--secret <name>] [--image <ref>] [--latest <n>]
[arg("namespace", long="namespace", short="n", help="Namespace holding the dictycr secret (required)")]
[arg("bucket", long="bucket", short="b", help="GCS restic bucket")]
[arg("secret", long="secret", short="c", help="Secret holding resticPass/gcsProject/gcsCredentials")]
[arg("image", long="image", short="m", help="restic image reference")]
[arg("latest", long="latest", short="l", help="Print only the newest <n> snapshots (default 4; 0 = full list)")]
[group('arangodb')]
[no-cd]
list-snapshots-in-cluster namespace bucket="restic-arangodb-backup-prod" secret="dictycr" image="restic/restic:0.17.0" latest="4":
    #!/usr/bin/env bash
    set -euo pipefail

    NS="{{ namespace }}"
    LATEST="{{ latest }}"

    # restic --latest is NOT used for limiting: restic filters it per host+path
    # and every backup job has a unique pod hostname, so it would return nothing
    # less than the full list. Instead we fetch --json and sort locally.
    RAW=$(just arangodb _restic-snapshots-json \
        --namespace "$NS" \
        --bucket "{{ bucket }}" \
        --secret "{{ secret }}" \
        --image "{{ image }}")

    # restic snapshots --json emits one JSON array. Sort by time, keep the
    # newest <LATEST>, print a fixed-width table. 0 = full list.
    if [[ "$LATEST" != "0" ]]; then
        FILTER="sort_by(.time) | .[-${LATEST}:] | reverse"
    else
        FILTER="sort_by(.time) | reverse"
    fi
    {
        printf 'ID\tTIME\tHOST\tPATH\n'
        printf '%s\n' "$RAW" | jq -r "$FILTER | .[] | [.id[0:8], .time, .hostname, (.paths | first)] | @tsv"
    } | column -t -s "$(printf '\t')"
    printf '%s\n' "$RAW" | jq 'length' | awk '{print "\n" $1 " snapshots in repository"}'

# List snapshots in the SOURCE project's restic repository. Thin wrapper over
# list-snapshots-in-cluster that makes --bucket mandatory and defaults the
# secret to `dictycr-source`, so a forgotten flag cannot silently list this
# cluster's own repository and hand you a snapshot id from the wrong repo.
# Usage: just arangodb list-source-snapshots --namespace <ns> --bucket <source-bucket> [--secret <name>] [--image <ref>] [--latest <n>]
[arg("namespace", long="namespace", short="n", help="Namespace holding the dictycr-source secret (required)")]
[arg("bucket", long="bucket", short="b", help="SOURCE GCS restic bucket (required; never defaulted)")]
[arg("secret", long="secret", short="c", help="Secret holding the SOURCE resticPass/gcsProject/gcsCredentials")]
[arg("image", long="image", short="m", help="restic image reference")]
[arg("latest", long="latest", short="l", help="Print only the newest <n> snapshots (default 4; 0 = full list)")]
[group('arangodb')]
[no-cd]
list-source-snapshots namespace bucket secret="dictycr-source" image="restic/restic:0.17.0" latest="4":
    #!/usr/bin/env bash
    set -euo pipefail

    if [[ -z "{{ bucket }}" ]]; then
        echo "Error: --bucket is required; pass the SOURCE project's restic bucket explicitly." >&2
        exit 1
    fi

    echo "Listing snapshots in gs://{{ bucket }} using secret '{{ secret }}' (source repository)."
    if [[ "{{ latest }}" == "0" ]]; then
        echo "Showing the full list — pin an explicit id for an auditable restore, or omit --snapshot in bootstrap-from-snapshot to use the newest."
    else
        echo "Showing newest {{ latest }} — omit --snapshot in bootstrap-from-snapshot to use the newest, or pin an explicit id."
    fi
    echo

    just arangodb list-snapshots-in-cluster \
        --namespace "{{ namespace }}" \
        --bucket "{{ bucket }}" \
        --secret "{{ secret }}" \
        --image "{{ image }}" \
        --latest "{{ latest }}"

# Verify stateful-db pool prerequisites before ArangoDB installation.
# Checks node count, architecture, taint, and zones. Exits non-zero if any check fails.
# Usage: just arangodb check-pool [--pool <label>] [--node-count <n>]
[arg("pool", long="pool", short="p", help="Value of the node label 'pool' (default database)")]
[arg("node_count", long="node-count", short="c", help="Expected node count in that pool (default 3)")]
[group('arangodb')]
[no-cd]
check-pool pool="database" node_count="3":
    #!/usr/bin/env bash
    set -euo pipefail

    set +e
    out=$(go run ./cmd/cluster-ops preflight pool \
        --pool {{ quote(pool) }} --count {{ quote(node_count) }} --require-amd64)
    code=$?
    set -e
    printf '%s\n' "$out"
    if [ "$code" -ne 0 ]; then
        echo "ERROR: pool prerequisites failed. See reference/arangodb/pool-requirements.md for fixes." >&2
        exit "$code"
    fi
    echo "All pool checks passed. Next: just arangodb configure-backup-secrets."

# Full post-install check of the pool, operator, storage, members and jobs.
# Prints one line per check and exits non-zero if a required check fails.
# Usage: just arangodb verify [--namespace <ns>] [--operator-namespace <ns>] [--members <n>] [--pool <label>] [--node-count <n>]
[arg("namespace", long="namespace", short="n", help="Namespace holding the ArangoDeployment")]
[arg("operator_namespace", long="operator-namespace", help="Namespace holding the operator (defaults to the resolved namespace)")]
[arg("stack", long="stack", short="s", help="Pulumi stack name (defaults to PULUMI_STACK)")]
[arg("members", long="members", short="m", help="Expected member pod count (default 9)")]
[arg("pool", long="pool", short="p", help="Value of the node label 'pool' (default database)")]
[arg("node_count", long="node-count", short="c", help="Expected node count in that pool (default 3)")]
[group('arangodb')]
[no-cd]
verify namespace="" operator_namespace="" stack="" members="9" pool="database" node_count="3":
    #!/usr/bin/env bash
    set -euo pipefail

    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack {{ quote(stack) }})
    OP_NS={{ quote(operator_namespace) }}
    if [[ -z "$OP_NS" ]]; then
        OP_NS="$NS"
    fi
    set +e
    out=$(go run ./cmd/cluster-ops preflight arangodb \
        --namespace "$NS" \
        --operator-namespace "$OP_NS" \
        --members {{ quote(members) }} \
        --pool {{ quote(pool) }} --node-count {{ quote(node_count) }})
    code=$?
    set -e
    printf '%s\n' "$out"
    if [ "$code" -ne 0 ]; then
        echo "ERROR: $code check(s) failed. See reference/arangodb/troubleshooting.md." >&2
        exit "$code"
    fi
    echo "Zone spread is preferred (soft anti-affinity), not guaranteed — not checked here."

# Print user collection document counts across ArangoDB databases via a
# supervised port-forward to the coordinator Service. Zero cluster pods created.
# Defaults come from the cluster environment ($KUBECONFIG, prod, arangodb:8529,
# Secret backend keys user/password, and all seven standard databases).
# Pass --databases as a comma- or space-separated list (or repeat --databases)
# to query one or more specific databases.
# Usage: just arangodb collection-counts [--namespace <ns>] [--service <svc>] [--port <n>] [--secret <name>] [--user-key <k>] [--pass-key <k>] [--databases <db>...]
[arg("namespace", long="namespace", short="n", help="Namespace (defaults to properties.namespace; a mismatch fails)")]
[arg("stack", long="stack", help="Pulumi stack name (defaults to PULUMI_STACK)")]
[arg("service", long="service", short="s", help="Coordinator Service name (default arangodb)")]
[arg("port", long="port", short="p", help="Coordinator Service port (default 8529)")]
[arg("secret", long="secret", short="c", help="Application credentials Secret name (default backend)")]
[arg("user_key", long="user-key", short="u", help="Secret data key for the username (default user)")]
[arg("pass_key", long="pass-key", short="k", help="Secret data key for the password (default password)")]
[arg("databases", long="databases", short="d", help="Databases to query (default: annotation annofeature order stock content cgm_ddb chado)")]
[group('arangodb')]
[no-cd]
collection-counts namespace="" stack="" service="arangodb" port="8529" secret="backend" user_key="user" pass_key="password" *databases:
    #!/usr/bin/env bash
    set -euo pipefail

    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack {{ quote(stack) }})
    SVC={{ quote(service) }}
    PORT={{ quote(port) }}
    SECRET={{ quote(secret) }}
    USER_KEY={{ quote(user_key) }}
    PASS_KEY={{ quote(pass_key) }}
    RAW_DBS={{ quote(databases) }}

    if [[ -z "${KUBECONFIG:-}" || ! -r "${KUBECONFIG}" ]]; then
        echo "Error: KUBECONFIG is not set or unreadable — enter 'just cluster-env' first." >&2
        exit 1
    fi

    DB_USER=$(kubectl -n "$NS" get secret "$SECRET" -o jsonpath="{.data.${USER_KEY}}" | base64 -d)
    DB_PASS=$(kubectl -n "$NS" get secret "$SECRET" -o jsonpath="{.data.${PASS_KEY}}" | base64 -d)
    if [[ -z "$DB_USER" || -z "$DB_PASS" ]]; then
        echo "Error: Secret '$SECRET' in namespace '$NS' is missing non-empty '$USER_KEY' or '$PASS_KEY'." >&2
        exit 1
    fi

    if [[ -z "$RAW_DBS" ]]; then
        RAW_DBS="annotation annofeature order stock content cgm_ddb chado"
    else
        RAW_DBS="${RAW_DBS//,/ }"
    fi

    export DB_USER DB_PASS RAW_DBS
    go run ./cmd/cluster-ops forward run \
        --kubeconfig "$KUBECONFIG" --ns "$NS" --svc "$SVC" --remote-port "$PORT" -- \
        bash -c '
            set -euo pipefail
            for db in $RAW_DBS; do
                echo "=== Database: $db ==="
                resp=$(curl -fsSL -u "${DB_USER}:${DB_PASS}" \
                    "http://127.0.0.1:${FORWARD_PORT}/_db/${db}/_api/collection?excludeSystem=true")
                cols=$(printf "%s\n" "$resp" | jq -r ".result[].name" | sort)
                if [[ -z "$cols" ]]; then
                    echo "  (no user collections)"
                    continue
                fi
                while IFS= read -r c; do
                    [[ -z "$c" ]] && continue
                    cnt=$(curl -fsSL -u "${DB_USER}:${DB_PASS}" \
                        "http://127.0.0.1:${FORWARD_PORT}/_db/${db}/_api/collection/${c}/count" \
                        | jq -r ".count")
                    printf "  %-32s %s\n" "$c" "$cnt"
                done <<< "$cols"
            done
        '
    unset DB_USER DB_PASS RAW_DBS

# Inspect hardcoded URLs inside an ArangoDB database (default `content`,
# auto-discovering all user collections when `--collection` is empty) via a
# supervised port-forward to the ArangoDB coordinator Service. Read-only: zero
# mutations. Extracts every http/https URL matching `--pattern` (default
# `storage.dictybase.dev`), breaks each URL into origin + bucket/path segment,
# and prints a summary of matching documents, total URL occurrences, and each
# unique URL segment.
# Usage: just arangodb inspect-content-urls [--pattern <substr>] [--database <db>] [--collection <col>] [--namespace <ns>] [--service <svc>] [--port <n>] [--secret <name>]
[arg("pattern", long="pattern", short="m", help="Host or URL substring to match (default storage.dictybase.dev)")]
[arg("database", long="database", short="d", help="ArangoDB database name (default content)")]
[arg("collection", long="collection", short="l", help="Collection name (default: scan all user collections in --database)")]
[arg("namespace", long="namespace", short="n", help="Namespace (defaults to properties.namespace; a mismatch fails)")]
[arg("stack", long="stack", help="Pulumi stack name (defaults to PULUMI_STACK)")]
[arg("service", long="service", short="s", help="Coordinator Service name (default arangodb)")]
[arg("port", long="port", short="p", help="Coordinator Service port (default 8529)")]
[arg("secret", long="secret", short="c", help="Application credentials Secret name (default backend)")]
[arg("user_key", long="user-key", short="u", help="Secret data key for the username (default user)")]
[arg("pass_key", long="pass-key", short="k", help="Secret data key for the password (default password)")]
[group('arangodb')]
[no-cd]
inspect-content-urls pattern="storage.dictybase.dev" database="content" collection="" namespace="" stack="" service="arangodb" port="8529" secret="backend" user_key="user" pass_key="password":
    #!/usr/bin/env bash
    set -euo pipefail

    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack {{ quote(stack) }})
    SVC={{ quote(service) }}
    PORT={{ quote(port) }}
    SECRET={{ quote(secret) }}
    USER_KEY={{ quote(user_key) }}
    PASS_KEY={{ quote(pass_key) }}
    DB={{ quote(database) }}
    COL={{ quote(collection) }}
    PAT={{ quote(pattern) }}

    if [[ -z "${KUBECONFIG:-}" || ! -r "${KUBECONFIG}" ]]; then
        echo "Error: KUBECONFIG is not set or unreadable — enter 'just cluster-env' first." >&2
        exit 1
    fi

    DB_USER=$(kubectl -n "$NS" get secret "$SECRET" -o jsonpath="{.data.${USER_KEY}}" | base64 -d)
    DB_PASS=$(kubectl -n "$NS" get secret "$SECRET" -o jsonpath="{.data.${PASS_KEY}}" | base64 -d)
    if [[ -z "$DB_USER" || -z "$DB_PASS" ]]; then
        echo "Error: Secret '$SECRET' in namespace '$NS' is missing non-empty '$USER_KEY' or '$PASS_KEY'." >&2
        exit 1
    fi

    JQ_REPORT='
        [ .[] as $doc
          | ($doc.raw | [scan("https?://[^\"'\''\\s)\\\\]+")] | map(select(contains($pat)))[]) as $url
          | ($url | capture("^(?<origin>https?://[^/]+)(?<segment>/.*)?$")) as $u
          | { col: $doc.col, key: $doc.key, slug: ($doc.slug // $doc.name // "-"), url: $url, origin: $u.origin, segment: ($u.segment // "/") }
        ] as $rows
        | "=== Content URL Inspection (database: " + $db + ", pattern: " + $pat + ") ===",
          "Total URL occurrences : " + ($rows | length | tostring),
          "Affected documents    : " + ($rows | map(.col + "/" + .key) | unique | length | tostring),
          "",
          "--- Breakdown by Origin ---",
          ($rows | group_by(.origin) | map("  " + .[0].origin + " : " + (length | tostring) + " occurrence(s)") | .[]?),
          "",
          "--- Unique URL Segments ---",
          ($rows | group_by(.segment) | map("  " + (length | tostring) + "x\t" + .[0].segment) | .[]?),
          "",
          "--- Document & URL Segment Details (collection | key | slug | origin | segment) ---",
          ($rows[] | "  " + .col + "\t" + .key + "\t" + .slug + "\t" + .origin + "\t" + .segment)
    '

    export DB_USER DB_PASS DB COL PAT JQ_REPORT
    go run ./cmd/cluster-ops forward run \
        --kubeconfig "$KUBECONFIG" --ns "$NS" --svc "$SVC" --remote-port "$PORT" -- \
        bash -c '
            set -euo pipefail
            if [[ -n "$COL" ]]; then
                cols="$COL"
            else
                col_resp=$(curl -sS -u "${DB_USER}:${DB_PASS}" \
                    "http://127.0.0.1:${FORWARD_PORT}/_db/${DB}/_api/collection?excludeSystem=true")
                if printf "%s" "$col_resp" | jq -e ".error == true" >/dev/null 2>&1; then
                    echo "ArangoDB error on database '\''$DB'\'': $(printf "%s" "$col_resp" | jq -r ".errorMessage")" >&2
                    exit 1
                fi
                cols=$(printf "%s\n" "$col_resp" | jq -r ".result[].name" | sort)
            fi
            if [[ -z "$cols" ]]; then
                echo "No user collections found in database '\''$DB'\''."
                exit 0
            fi
            echo "Scanning collections in '\''$DB'\'': $(echo $cols)"
            all_docs="[]"
            for c in $cols; do
                payload=$(jq -nc --arg col "$c" --arg pat "$PAT" "{
                    query: \"FOR doc IN @@col FILTER CONTAINS(TO_STRING(doc), @pat) RETURN { col: @colName, key: doc._key, slug: doc.slug, name: doc.name, raw: TO_STRING(doc) }\",
                    bindVars: { \"@col\": \$col, \"colName\": \$col, \"pat\": \$pat }
                }")
                resp=$(curl -sS -u "${DB_USER}:${DB_PASS}" \
                    -H "Content-Type: application/json" \
                    -d "$payload" \
                    "http://127.0.0.1:${FORWARD_PORT}/_db/${DB}/_api/cursor")
                if printf "%s" "$resp" | jq -e ".error == true" >/dev/null 2>&1; then
                    echo "ArangoDB query error on collection '\''$c'\'': $(printf "%s" "$resp" | jq -r ".errorMessage")" >&2
                    exit 1
                fi
                batch=$(printf "%s" "$resp" | jq ".result // []")
                all_docs=$(jq -nc --argjson a "$all_docs" --argjson b "$batch" "\$a + \$b")
            done
            printf "%s\n" "$all_docs" | jq -r --arg db "$DB" --arg pat "$PAT" "$JQ_REPORT"
        '
    unset DB_USER DB_PASS DB COL PAT JQ_REPORT

# Rewrite hardcoded storage URL origins inside the `content` database (collection
# `serialized_json`, field `content` Lexical JSON) in either direction
# (e.g. `https://storage.dictybase.dev` <-> `https://slimestorage.dictycr.org`).
# Defaults to `--dry-run yes` so it previews the matching document count and
# URL replacements without mutating ArangoDB. Pass `--dry-run no` to apply.
# Usage: just arangodb rewrite-content-urls --from-origin <old-origin> --to-origin <new-origin> [--dry-run yes|no] [--database <db>] [--collection <col>] [--namespace <ns>] [--service <svc>] [--port <n>] [--secret <name>]
[arg("from_origin", long="from-origin", short="f", help="Source URL origin to replace (e.g. https://storage.dictybase.dev)")]
[arg("to_origin", long="to-origin", short="t", help="Target URL origin to write (e.g. https://slimestorage.dictycr.org)")]
[arg("dry_run", long="dry-run", pattern="yes|no", help="Preview only when 'yes' (default); mutate ArangoDB only when 'no'")]
[arg("database", long="database", short="d", help="ArangoDB database name (default content)")]
[arg("collection", long="collection", short="l", help="Collection holding Lexical JSON documents (default serialized_json)")]
[arg("namespace", long="namespace", short="n", help="Namespace (defaults to properties.namespace; a mismatch fails)")]
[arg("stack", long="stack", help="Pulumi stack name (defaults to PULUMI_STACK)")]
[arg("service", long="service", short="s", help="Coordinator Service name (default arangodb)")]
[arg("port", long="port", short="p", help="Coordinator Service port (default 8529)")]
[arg("secret", long="secret", short="c", help="Application credentials Secret name (default backend)")]
[arg("user_key", long="user-key", short="u", help="Secret data key for the username (default user)")]
[arg("pass_key", long="pass-key", short="k", help="Secret data key for the password (default password)")]
[group('arangodb')]
[no-cd]
rewrite-content-urls from_origin to_origin dry_run="yes" database="content" collection="serialized_json" namespace="" stack="" service="arangodb" port="8529" secret="backend" user_key="user" pass_key="password":
    #!/usr/bin/env bash
    set -euo pipefail

    NS=$(just arangodb _resolve-namespace --namespace {{ quote(namespace) }} --stack {{ quote(stack) }})
    SVC={{ quote(service) }}
    PORT={{ quote(port) }}
    SECRET={{ quote(secret) }}
    USER_KEY={{ quote(user_key) }}
    PASS_KEY={{ quote(pass_key) }}
    DB={{ quote(database) }}
    COL={{ quote(collection) }}
    FROM_ORIGIN={{ quote(from_origin) }}
    TO_ORIGIN={{ quote(to_origin) }}
    DRY_RUN={{ quote(dry_run) }}

    FROM_ORIGIN="${FROM_ORIGIN%/}"
    TO_ORIGIN="${TO_ORIGIN%/}"
    if [[ ! "$FROM_ORIGIN" =~ ^https?://[^/]+$ || ! "$TO_ORIGIN" =~ ^https?://[^/]+$ ]]; then
        echo "Error: --from-origin and --to-origin must be scheme+host origins (e.g. https://storage.dictybase.dev)." >&2
        exit 1
    fi
    if [[ "$FROM_ORIGIN" == "$TO_ORIGIN" ]]; then
        echo "Error: --from-origin and --to-origin are identical ($FROM_ORIGIN)." >&2
        exit 1
    fi
    if [[ -z "${KUBECONFIG:-}" || ! -r "${KUBECONFIG}" ]]; then
        echo "Error: KUBECONFIG is not set or unreadable — enter 'just cluster-env' first." >&2
        exit 1
    fi

    DB_USER=$(kubectl -n "$NS" get secret "$SECRET" -o jsonpath="{.data.${USER_KEY}}" | base64 -d)
    DB_PASS=$(kubectl -n "$NS" get secret "$SECRET" -o jsonpath="{.data.${PASS_KEY}}" | base64 -d)
    if [[ -z "$DB_USER" || -z "$DB_PASS" ]]; then
        echo "Error: Secret '$SECRET' in namespace '$NS' is missing non-empty '$USER_KEY' or '$PASS_KEY'." >&2
        exit 1
    fi

    export DB_USER DB_PASS DB COL FROM_ORIGIN TO_ORIGIN DRY_RUN
    go run ./cmd/cluster-ops forward run \
        --kubeconfig "$KUBECONFIG" --ns "$NS" --svc "$SVC" --remote-port "$PORT" -- \
        bash -c '
            set -euo pipefail
            preview_payload=$(jq -nc --arg col "$COL" --arg from "$FROM_ORIGIN" "{
                query: \"FOR doc IN @@col FILTER CONTAINS(doc.content, @from) RETURN { key: doc._key, slug: doc.slug }\",
                bindVars: { \"@col\": \$col, \"from\": \$from }
            }")
            preview_resp=$(curl -sS -u "${DB_USER}:${DB_PASS}" \
                -H "Content-Type: application/json" \
                -d "$preview_payload" \
                "http://127.0.0.1:${FORWARD_PORT}/_db/${DB}/_api/cursor")
            if printf "%s" "$preview_resp" | jq -e ".error == true" >/dev/null 2>&1; then
                echo "ArangoDB error: $(printf "%s" "$preview_resp" | jq -r ".errorMessage")" >&2
                exit 1
            fi
            count=$(printf "%s" "$preview_resp" | jq ".result | length")
            echo "Database   : $DB (collection: $COL)"
            echo "From origin: $FROM_ORIGIN"
            echo "To origin  : $TO_ORIGIN"
            echo "Documents matching: $count"
            if [[ "$DRY_RUN" == "yes" ]]; then
                echo "Dry-run mode (--dry-run yes): no documents modified."
                echo "Re-run with --dry-run no to apply."
                exit 0
            fi
            if [[ "$count" -eq 0 ]]; then
                echo "Nothing to update."
                exit 0
            fi
            update_payload=$(jq -nc --arg col "$COL" --arg from "$FROM_ORIGIN" --arg to "$TO_ORIGIN" "{
                query: \"FOR doc IN @@col FILTER CONTAINS(doc.content, @from) UPDATE doc WITH { content: SUBSTITUTE(doc.content, @from, @to) } IN @@col RETURN NEW._key\",
                bindVars: { \"@col\": \$col, \"from\": \$from, \"to\": \$to }
            }")
            update_resp=$(curl -sS -u "${DB_USER}:${DB_PASS}" \
                -H "Content-Type: application/json" \
                -d "$update_payload" \
                "http://127.0.0.1:${FORWARD_PORT}/_db/${DB}/_api/cursor")
            if printf "%s" "$update_resp" | jq -e ".error == true" >/dev/null 2>&1; then
                echo "ArangoDB update error: $(printf "%s" "$update_resp" | jq -r ".errorMessage")" >&2
                exit 1
            fi
            updated=$(printf "%s" "$update_resp" | jq ".result | length")
            echo "Updated $updated document(s) in $DB/$COL."
        '
    unset DB_USER DB_PASS DB COL FROM_ORIGIN TO_ORIGIN DRY_RUN
