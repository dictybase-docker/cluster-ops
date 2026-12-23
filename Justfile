# Modules
set minimum-version := '1.46.0'

mod gcp-analysis 'just_modules/analysis.justfile'
mod gcp-sa 'just_modules/sa.justfile'
mod gcp-role 'just_modules/role.justfile'
mod gcp-api 'just_modules/api.justfile'
mod gcp-image 'just_modules/image.justfile'
mod gcp-kms 'just_modules/kms.justfile'
mod gcp-pulumi 'just_modules/pulumi.justfile'
mod docs 'just_modules/docs.justfile'
mod local-pulumi 'just_modules/local-pulumi.justfile'
mod gcp-cluster 'just_modules/cluster.justfile'
mod k3d 'just_modules/k3d.justfile'
mod arangodb 'just_modules/arangodb.justfile'
mod postgres 'just_modules/postgres.justfile'
mod logto 'just_modules/logto.justfile'
mod gateway 'just_modules/gateway.justfile'
mod frontend 'just_modules/frontend.justfile'
mod dcr-mcp 'just_modules/dcr-mcp.justfile'
mod filestash 'just_modules/filestash.justfile'
mod minio 'just_modules/minio.justfile'
mod redis 'just_modules/redis.justfile'
mod nats 'just_modules/nats.justfile'
mod falcon 'just_modules/falcon.justfile'
mod docker 'just_modules/docker.justfile'
mod ci 'just_modules/ci.justfile'

# Variables

dagger_version := "v0.21.12"
container_module := "github.com/dictybase-docker/dagger-of-dcr/container-image@main"
bin_path := `mktemp -d`
action_bin := bin_path + "/actions"
dagger_bin := bin_path + "/dagger"
base_gha_download_url := "https://github.com/dictybase-docker/github-actions/releases/download/v2.10.2/action_2.10.2_"
gha_download_url := if os() == "macos" { base_gha_download_url + "darwin_arm64" } else { base_gha_download_url + "linux_amd64" }
file_suffix := ".tar.gz"
dagger_file := if os() == "macos" { "darwin_arm64" + file_suffix } else { "linux_amd64" + file_suffix }

# Main setup recipe
setup: install-gha-binary install-dagger-binary

# --- Setup Tools ---

[group('setup-tools')]
install-gha-binary:
    @curl -L -o {{ action_bin }} {{ gha_download_url }}
    @chmod +x {{ action_bin }}

[group('setup-tools')]
install-dagger-binary:
    {{ action_bin }} sd --dagger-version {{ dagger_version }} --dagger-bin-dir {{ bin_path }} --dagger-file {{ dagger_file }}

# Install a tool version in the active (or default) tool versions file.
#   - Target file resolves from ASDF_DEFAULT_TOOL_VERSIONS_FILENAME (exported by
#     `just cluster-env --env <env> --cluster <cluster>` for per-cluster pins); falls back to `.tool-versions`.
#   - Auto-installs the asdf plugin when missing.
#   - Installs the binary WITHOUT setting any version (installs are shared across clusters).
#   - Sets the version by editing only that tool's line in the target file —
#     `asdf set` updates or appends the single entry; the recipe never copies,
#     generates, or rewrites the manifest. The target file must already exist.
#   - Always runs at the repo root (where the version files live), regardless of invocation dir.

# Usage: just install-tool --name <tool> --version <v>
[arg("name", long="name", short="n", help="Tool name")]
[arg("version", long="version", short="v", help="Tool version")]
[group('setup-tools')]
install-tool name version:
    #!/usr/bin/env bash
    set -euo pipefail

    # Version files live at the repo root; write there regardless of invocation dir.
    cd "{{ justfile_directory() }}"

    versions_file="${ASDF_DEFAULT_TOOL_VERSIONS_FILENAME:-.tool-versions}"

    # Target must pre-exist — asdf set on a missing file would create a
    # one-tool partial manifest, violating the complete-copy invariant.
    if [[ ! -f "${versions_file}" ]]; then
        echo "Error: tool versions file '${versions_file}' does not exist."
        exit 1
    fi

    # 1. Plugin present? Auto-install if missing.
    # Note: no grep -q here — -q exits on first match, SIGPIPEs asdf (rc 141),
    # and pipefail would flip the branch. -x + >/dev/null reads all output.
    if ! asdf plugin list | grep -x '{{ quote(name) }}' >/dev/null; then
        echo "Installing asdf plugin {{ name }}..."
        asdf plugin add '{{ quote(name) }}'
    fi

    # 2. Binary installed? Install WITHOUT setting any version.
    if ! asdf list '{{ quote(name) }}' '{{ quote(version) }}' 2>/dev/null | tr -d ' *' | grep -x '{{ quote(version) }}' >/dev/null; then
        echo "Installing {{ name }} {{ version }}..."
        asdf install '{{ quote(name) }}' '{{ quote(version) }}'
    else
        echo "{{ name }} {{ version }} already installed"
    fi

    # 3. Set version in the active tool versions file — single-line edit only.
    echo "Setting {{ name }} {{ version }} in ${versions_file}..."
    asdf set '{{ quote(name) }}' '{{ quote(version) }}'
    echo "Done: {{ name }} {{ version }} → ${versions_file}"

# Install every tool pinned in the active tool versions file.
#   - Resolves the file from ASDF_DEFAULT_TOOL_VERSIONS_FILENAME (per-cluster)
#     or falls back to the repo-root .tool-versions (dev default).
#   - Adds each asdf plugin, then runs `asdf install` (no args) to install
#     every pinned binary in one pass.
# Usage: just install-tools  (at repo root for dev, or inside `just cluster-env`)
[group('setup-tools')]
install-tools:
    #!/usr/bin/env bash
    set -euo pipefail
    cd "{{ justfile_directory() }}"
    file="${ASDF_DEFAULT_TOOL_VERSIONS_FILENAME:-.tool-versions}"
    if [[ ! -f "${file}" ]]; then
        echo "Error: tool versions file '${file}' does not exist."
        echo "Create it first: just create-cluster-env --env <env> --cluster <cluster-name> --project <project-id>"
        exit 1
    fi
    echo "Installing plugins from ${file}..."
    grep -vE '^\s*(#|$)' "${file}" | cut -d' ' -f1 | while read -r tool; do
        asdf plugin add "${tool}" 2>/dev/null || true
    done
    echo "Installing all pinned versions from ${file}..."
    asdf install
    echo "Done: every tool in ${file} installed."

# Install every pinned asdf tool, then verify the full toolchain (core + asdf).
# Composite of install-tools + check-tools — run it inside `just cluster-env`.
# Usage: just prepare-tools
[group('setup-tools')]
prepare-tools: install-tools check-tools

# --- Development & Testing ---

# Run Golang tests using Dagger
[group('dev-tools')]
test:
    dagger -m github.com/dictybase-docker/dagger-of-dcr/golang@main call with-golang-version with-gotest-sum-formatter test --src "."

# Run bootstrap-bundle contract tests
[group('dev-tools')]
test-bootstrap:
    ./scripts/test-bootstrap-bundle.sh

# Run cluster registry contract tests (registry-show fail-closed behavior)
[group('dev-tools')]
[no-cd]
test-cluster-registry:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-cluster-registry.sh"

# Run register-cluster contract tests (registry entry from bootstrap artifacts)
[group('dev-tools')]
[no-cd]
test-register-cluster:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-register-cluster.sh"

# Run backend scaffold contract tests (scaffold-backend-stack guard behavior)
[group('dev-tools')]
[no-cd]
test-backend-scaffold:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-backend-scaffold.sh"

# Run backend prerequisite contract tests (check-backend-prereqs, verify-deployer-access)
[group('dev-tools')]
[no-cd]
test-backend-prereqs:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-backend-prereqs.sh"

# Run backend bootstrap-service contract tests (preflight ordering, mutation abort)
[group('dev-tools')]
[no-cd]
test-backend-bootstrap:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-backend-bootstrap.sh"

# Run ci recipe contract tests (deploy credentials, secret publish, variables)
[group('dev-tools')]
[no-cd]
test-ci-recipes:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-ci-recipes.sh"

test-pulumi-backend:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-pulumi-backend.sh"

test-datastore-recipes:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-datastore-recipes.sh"

test-cluster-validation:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-cluster-validation.sh"

test-cluster-pause-resume:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-cluster-pause-resume.sh"

test-gcp-converge:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-gcp-converge.sh"

test-pulumi-automation:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-pulumi-automation.sh"

# Run the preflight integration tests against the local k3d cluster.
# Needs the cluster running (just k3d start-cluster). Not part of `just check`.
# Usage: just test-preflight-integration [--name <k3d-cluster>]
[arg("name", long="name", short="n", help="k3d cluster name")]
[group('testing')]
[no-cd]
test-preflight-integration name="k3d-dev-cluster":
    #!/usr/bin/env bash
    set -euo pipefail
    cd "{{ justfile_directory() }}"

    if ! k3d cluster get {{ quote(name) }} >/dev/null 2>&1; then
        echo "ERROR: k3d cluster {{ name }} not found — start it with 'just k3d start-cluster'." >&2
        exit 1
    fi

    # `k3d kubeconfig get` prints YAML to stdout, not a path: write it to a
    # temp file and point KUBECONFIG at the file. Never switches global context.
    # k3d may emit server https://0.0.0.0:<port>; the k3d serverlb proxy
    # allowlists localhost hosts only, so rewrite it to 127.0.0.1.
    kubeconfig_file=$(mktemp /tmp/k3d-kubeconfig-XXXXXX)
    trap 'rm -f "${kubeconfig_file}"' EXIT
    k3d kubeconfig get {{ quote(name) }} | sed 's#0\.0\.0\.0#127.0.0.1#g' > "${kubeconfig_file}"

    KUBECONFIG="${kubeconfig_file}" gotestsum --format-hide-empty-pkg --format dots -- \
        -tags=integration -count=1 ./internal/preflight/backend/...

# Run tag workflow render contract tests (shape, ref pin, input-drift guard)
[group('dev-tools')]
[no-cd]
test-render-tag-deploy:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-render-tag-deploy.sh"

# Run backend services orchestration contract tests (aggregate loop, skips, tags)
[group('dev-tools')]
[no-cd]
test-backend-services:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-backend-services.sh"

# Run lint-recipes mechanical checks on all just recipes
[group('dev-tools')]
[no-cd]
lint-recipes:
    #!/usr/bin/env bash
    set -euo pipefail
    cd "{{ justfile_directory() }}"
    go run ./cmd/lint-recipes

# Run postgres logical recipe contract tests
[group('dev-tools')]
[no-cd]
test-postgres-logical:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-postgres-logical-recipes.sh"

# Run logto recipe contract tests
[group('dev-tools')]
[no-cd]
test-logto:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-logto-recipes.sh"

# Run minio CDN bucket recipe contract tests
[group('dev-tools')]
[no-cd]
test-minio-cdn:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-minio-cdn-recipes.sh"

# Run gateway recipe contract tests
[group('dev-tools')]
[no-cd]
test-gateway:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-gateway-recipes.sh"

# Run frontend recipe contract tests
[group('dev-tools')]
[no-cd]
test-frontend:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-frontend-recipes.sh"

# Run dcr-mcp recipe contract tests
[group('dev-tools')]
[no-cd]
test-dcr-mcp:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-dcr-mcp-recipes.sh"

# Run ArangoDB MCP wiring contract tests
[group('dev-tools')]
[no-cd]
test-arangodb-mcp:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-arangodb-mcp.sh"

# Run filestash recipe contract tests
[group('dev-tools')]
[no-cd]
test-filestash:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-filestash-recipes.sh"

# Run UniProt mapping recipe contract tests (deploy-loader namespace, verify-uniprot)
[group('dev-tools')]
test-uniprot-mapping:
    "{{ justfile_directory() }}/scripts/test-uniprot-mapping-recipes.sh"

# Run falcon recipe contract tests
[group('dev-tools')]
[no-cd]
test-falcon:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-falcon-recipes.sh"

# Run per-cluster tool-versions contract tests
[group('dev-tools')]
[no-cd]
test-tool-versions:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-tool-versions.sh"

# Test ArangoDB post-import orchestration with mocked Kubernetes/Pulumi calls.
[group('dev-tools')]
[no-cd]
test-arangodb-finalization:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-arangodb-finalization.sh"

# Test the single-database restore path (restore-database, import-database,
# configure-restore --database) with mocked Kubernetes/Pulumi calls.
[group('dev-tools')]
[no-cd]
test-arangodb-single-db-restore:
    #!/usr/bin/env bash
    set -euo pipefail
    "{{ justfile_directory() }}/scripts/test-arangodb-single-db-restore.sh"

# Run the real-cluster integration tests for internal/arangoprobe and
# internal/resticjob. Not part of `just check`: it needs an active k3d cluster
# with python:3.12-alpine, busybox:1.36, and restic/restic:0.17.0 imported.
# Usage: just test-arangodb-go-integration
[group('dev-tools')]
[no-cd]
test-arangodb-go-integration:
    #!/usr/bin/env bash
    set -euo pipefail
    cd "{{ justfile_directory() }}"
    go test -v -race -tags=integration -timeout=4m ./internal/arangoprobe/... ./internal/resticjob/...

# Run every mechanical gate: recipe lint, docs lint, contract tests, go build.
# One gate for humans and agents; CI runs the same command.
# No cloud credentials, Docker daemon, or asdf needed.
# Usage: just check
[group('dev-tools')]
[no-cd]
check: lint-recipes test-uniprot-mapping test-bootstrap test-postgres-logical test-logto test-gateway test-minio-cdn test-frontend test-dcr-mcp test-arangodb-mcp test-filestash test-falcon test-tool-versions test-arangodb-finalization test-arangodb-single-db-restore test-cluster-registry test-register-cluster test-backend-scaffold test-backend-prereqs test-backend-bootstrap test-backend-services test-ci-recipes test-pulumi-backend test-datastore-recipes test-cluster-validation test-cluster-pause-resume test-gcp-converge test-pulumi-automation test-render-tag-deploy build
    #!/usr/bin/env bash
    set -euo pipefail
    just docs docs-lint

# Run aider AI coding assistant with specific configuration
[group('dev-tools')]
aider:
    #!/usr/bin/env bash
    set -euxo pipefail
    export GOOGLE_APPLICATION_CREDENTIALS="{{ invocation_directory() }}/credentials/dcr-experiments-cloud-manager.json"
    aider --architect --model 'vertex_ai/claude-3-5-sonnet-v2@20241022' \
                   --no-auto-commits \
                   --no-auto-lint \
                   --vim --cache-prompts \
                   --cache-keepalive-pings 3 \
                   --watch-files

# Set an environment variable in .envrc.
# Usage: just set-env-var --name <name> --value <value>
[arg("name", long="name", short="n", help="Env var name")]
[arg("value", long="value", short="v", help="Env var value")]
[group('dev-tools')]
set-env-var name value: build
    ./bin/cluster-ops env set-var --name={{ quote(name) }} --value={{ quote(value) }}
    direnv allow
    # Verify the service account was created
    echo "Environmental variable" {{ quote(name) }} "has been set to" {{ quote(value) }}

# --- Build & Publish ---
# ref: Git reference (branch, tag, or commit hash) to use for the build
# user: Docker Hub username
# pass: Docker Hub password

# Build and publish the backup image to Docker Hub.
# Usage: just build-publish-backup-image --ref <ref> --user <user> --pass <pass>
[arg("ref", long="ref", short="r", help="Git ref (branch, tag, or commit)")]
[arg("user", long="user", short="u", help="Docker Hub username")]
[arg("pass", long="pass", short="p", help="Docker Hub password")]
[group('build')]
build-publish-backup-image ref user pass: setup
    #!/usr/bin/env bash
    set -euxo pipefail

    {{ quote(dagger_bin) }} call -m {{ quote(container_module) }} \
    with-ref --ref={{ quote(ref) }} \
    with-repository --repository dictybase-docker/cluster-ops \
    with-dockerfile --docker-file build/package/Dockerfile \
    with-image --image database-backup \
    with-namespace publish-from-repo \
    --user={{ quote(user) }} --password={{ quote(pass) }}

# --- Cluster Operations ---

# Create a per-cluster env file and asdf tool-version manifest.
# Does NOT write Git-owned identity (cluster name, state store, project, kubernetesVersion).
# Those live in config/kops/<cluster>/*.yaml.
# Usage: just create-cluster-env --env <env> --cluster <cluster> --project <id> [--credentials <sa.json>] [--ssh-key <pub>] [--kubeconfig <path>] [--force yes]
# Writes PROJECT_ID, the asdf manifest selector, plus any credential/path args that exist.
# Credentials may be added later with just cluster-cred. Does not write Git-owned
# identity (KOPS_CLUSTER_NAME, KOPS_STATE_STORE, BUCKET_NAME, KUBERNETES_VERSION).
[arg("env", long="env", short="e", help="Environment name (dev, staging, prod)")]
[arg("cluster", long="cluster", short="c", help="Short cluster name; used only as the env filename suffix")]
[arg("project", long="project", short="p", help="GCP project id (defaults to PROJECT_ID env var)")]
[arg("credentials", long="credentials", help="Path to the GCP service-account JSON (defaults to GOOGLE_APPLICATION_CREDENTIALS)")]
[arg("ssh_key", long="ssh-key", help="SSH public key path (defaults to SSH_KEY)")]
[arg("kubeconfig", long="kubeconfig", help="Kubeconfig path (defaults to KUBECONFIG or clusters/<cluster>/kubeconfig)")]
[arg("pulumi_gcp_credentials", long="pulumi-gcp-credentials", help="Pulumi GCP SA JSON path (defaults to credentials/<project-id>/pulumi-manager.json — never inherited from the shell)")]
[arg("pulumi_secret_provider", long="pulumi-secret-provider", help="Pulumi secrets provider URI (derived from project id, cluster name, cluster.yaml region — never inherited from the shell)")]
[arg("pulumi_backend_url", long="pulumi-backend-url", help="Pulumi state backend URI (defaults to gs://pulumi-state-<project-id> — never inherited from the shell)")]
[arg("pulumi_stack", long="pulumi-stack", help="Pulumi stack name for every project on this cluster (defaults to the cluster name — one unique stack per cluster)")]
[arg("force", long="force", pattern="yes|no", help="Overwrite an existing env file")]
[group('cluster-ops')]
create-cluster-env env="" cluster="" project="" credentials="" ssh_key="" kubeconfig="" pulumi_gcp_credentials="" pulumi_secret_provider="" pulumi_backend_url="" pulumi_stack="" force="no":
    #!/usr/bin/env bash
    set -euo pipefail

    env_name="{{ env }}"
    cluster_name="{{ cluster }}"
    if [ -z "${env_name}" ] || [ -z "${cluster_name}" ]; then
        echo "ERROR: --env and --cluster are required."
        exit 1
    fi

    dest="{{ justfile_directory() }}/.env.${env_name}.${cluster_name}"
    if [ -e "${dest}" ] && [ "{{ force }}" != "yes" ]; then
        echo "ERROR: ${dest} already exists. Pass --force yes to overwrite."
        exit 1
    fi

    project_id="{{ project }}"
    [ -z "${project_id}" ] && project_id="${PROJECT_ID:-}"
    if [ -z "${project_id}" ]; then
        cluster_manifest="{{ justfile_directory() }}/config/kops/${cluster_name}/cluster.yaml"
        if [ -f "${cluster_manifest}" ]; then
            project_id="$(grep -E '^[[:space:]]*project:[[:space:]]*' "${cluster_manifest}" | head -n 1 | awk '{print $2}' | tr -d '"'\''')"
        fi
    fi

    if [ -z "${project_id}" ]; then
        echo "ERROR: Could not determine GCP project id. Pass --project <id>, set PROJECT_ID, or define 'project:' in config/kops/${cluster_name}/cluster.yaml."
        exit 1
    fi

    tool_versions_file=".tool-versions.${env_name}.${cluster_name}"

    cred="{{ credentials }}"
    if [ -z "${cred}" ]; then
        cred="${GOOGLE_APPLICATION_CREDENTIALS:-}"
    fi
    if [ -z "${cred}" ]; then
        if [ -f "{{ justfile_directory() }}/credentials/${project_id}/kops-cluster-creator.json" ]; then
            cred="{{ justfile_directory() }}/credentials/${project_id}/kops-cluster-creator.json"
        elif [ -f "{{ justfile_directory() }}/credentials/kops-cluster-creator.json" ]; then
            cred="{{ justfile_directory() }}/credentials/kops-cluster-creator.json"
        fi
    fi
    if [ -n "${cred}" ]; then
        if [ ! -f "${cred}" ]; then
            echo "ERROR: credentials file not found: ${cred}"
            exit 1
        fi
        cred="$(cd "$(dirname "${cred}")" && pwd)/$(basename "${cred}")"
    fi

    ssh_key="{{ ssh_key }}"
    [ -z "${ssh_key}" ] && ssh_key="${SSH_KEY:-}"
    if [ -z "${ssh_key}" ]; then
        if [ -f "{{ justfile_directory() }}/clusters/${cluster_name}/${cluster_name}.pub" ]; then
            ssh_key="{{ justfile_directory() }}/clusters/${cluster_name}/${cluster_name}.pub"
        elif [ -f "{{ justfile_directory() }}/clusters/${project_id}/${project_id}.pub" ]; then
            ssh_key="{{ justfile_directory() }}/clusters/${project_id}/${project_id}.pub"
        elif [ -f "{{ justfile_directory() }}/credentials/${project_id}/k8sVM.pub" ]; then
            ssh_key="{{ justfile_directory() }}/credentials/${project_id}/k8sVM.pub"
        fi
    fi
    if [ -n "${ssh_key}" ] && [ ! -f "${ssh_key}" ]; then
        echo "ERROR: SSH public key not found: ${ssh_key}"
        exit 1
    fi
    if [ -n "${ssh_key}" ]; then
        ssh_key="$(cd "$(dirname "${ssh_key}")" && pwd)/$(basename "${ssh_key}")"
    fi

    kubeconfig="{{ kubeconfig }}"
    [ -z "${kubeconfig}" ] && kubeconfig="${KUBECONFIG:-}"
    if [ -z "${kubeconfig}" ]; then
        if [ -f "{{ justfile_directory() }}/clusters/${cluster_name}/kubeconfig" ]; then
            kubeconfig="{{ justfile_directory() }}/clusters/${cluster_name}/kubeconfig"
        elif [ -f "{{ justfile_directory() }}/clusters/${project_id}/kubeconfig" ]; then
            kubeconfig="{{ justfile_directory() }}/clusters/${project_id}/kubeconfig"
        else
            kubeconfig="{{ justfile_directory() }}/clusters/${cluster_name}/kubeconfig"
        fi
    fi

    # PULUMI_* values are always derived from this cluster's own project —
    # never inherited from the ambient shell. Inheriting lets one project's
    # values (e.g. a dcr-experiments credential path) bleed into another
    # project's env file, where bootstrap-backend would mint a pulumi-manager
    # key into the foreign key file and clobber it.
    pulumi_creds="{{ pulumi_gcp_credentials }}"
    if [ -z "${pulumi_creds}" ]; then
        pulumi_creds="{{ justfile_directory() }}/credentials/${project_id}/pulumi-manager.json"
    fi

    region="$(grep -E '^[[:space:]]*region:' "{{ quote(justfile_directory()) }}/config/kops/${cluster_name}/cluster.yaml" 2>/dev/null | head -n 1 | awk '{print $2}' || true)"
    [ -z "${region}" ] && region="us-central1"

    pulumi_kms="{{ pulumi_secret_provider }}"
    if [ -z "${pulumi_kms}" ]; then
        pulumi_kms="gcpkms://projects/${project_id}/locations/${region}/keyRings/${cluster_name}/cryptoKeys/${cluster_name}"
    fi

    pulumi_backend="{{ pulumi_backend_url }}"
    if [ -z "${pulumi_backend}" ]; then
        pulumi_backend="gs://pulumi-state-${project_id}"
    fi

    # One unique stack per cluster, named after the cluster — mirroring the env
    # file (.env.<env>.<cluster> → Pulumi.<cluster>.yaml). The shipped
    # Pulumi.<env>.yaml files are templates, not stacks: a new cluster gets its
    # own files via `just gcp-pulumi fork-stack --to-stack <cluster>`.
    pulumi_stack="{{ pulumi_stack }}"
    if [ -z "${pulumi_stack}" ]; then
        pulumi_stack="${cluster_name}"
    fi

    if [[ ! -f "${tool_versions_file}" ]]; then
        if [[ ! -f ".tool-versions" ]]; then
            echo "ERROR: .tool-versions not found at the repository root."
            exit 1
        fi
        cp ".tool-versions" "${tool_versions_file}"
        echo "Created ${tool_versions_file} from .tool-versions"
    else
        echo "Using existing ${tool_versions_file}"
    fi

    write_kv() {
        local key="$1" val="$2"
        if [ -z "${val}" ]; then
            return 0
        fi
        if [[ "${val}" == *$'\n'* ]]; then
            echo "ERROR: ${key} value must not contain newlines."
            exit 1
        fi
        printf '%s=%s\n' "${key}" "$(printf '%q' "${val}")"
    }

    umask 077
    tmp="$(mktemp "{{ justfile_directory() }}/.env.create.XXXXXX")"
    trap 'rm -f "${tmp}"' EXIT

    {
        echo "# Per-cluster operator environment for ${env_name}/${cluster_name}"
        echo "# PROJECT_ID, asdf manifest selector, plus credentials/paths. After bootstrap, cluster identity lives in config/kops/${cluster_name}/."
        echo "# Do not store KOPS_CLUSTER_NAME, KOPS_STATE_STORE, BUCKET_NAME, or KUBERNETES_VERSION here."
        echo "# Gitignored. Do not commit."
        write_kv PROJECT_ID "${project_id}"
        write_kv ASDF_DEFAULT_TOOL_VERSIONS_FILENAME "${tool_versions_file}"
        write_kv GOOGLE_APPLICATION_CREDENTIALS "${cred}"
        write_kv SSH_KEY "${ssh_key}"
        write_kv KUBECONFIG "${kubeconfig}"
        write_kv PULUMI_GCP_CREDENTIALS "${pulumi_creds}"
        write_kv PULUMI_SECRET_PROVIDER "${pulumi_kms}"
        write_kv PULUMI_BACKEND_URL "${pulumi_backend}"
        write_kv PULUMI_STACK "${pulumi_stack}"
    } > "${tmp}"

    mv "${tmp}" "${dest}"
    trap - EXIT
    echo "Wrote ${dest}"
    echo "Activate with: just cluster-env --env ${env_name} --cluster ${cluster_name}"

# Activate a per-cluster env file by sourcing it into a sub-shell.
# This is the recommended way to switch between clusters (dev/staging/prod).
# The sub-shell inherits credential/path vars; 'exit' or Ctrl-D returns to the parent shell.
#
# Usage: just cluster-env --env <env> --cluster <cluster>
# Example: just cluster-env --env dev --cluster my-cluster
[arg("env", long="env", short="e", help="Environment name (.env.<env>.<cluster>)")]
[arg("cluster", long="cluster", short="c", help="Cluster name")]
[group('cluster-ops')]
cluster-env env cluster:
    #!/usr/bin/env bash
    set -euo pipefail
    env_file="{{ justfile_directory() }}/.env.{{ env }}.{{ cluster }}"
    if [ ! -f "${env_file}" ]; then
        echo "ERROR: env file not found: ${env_file}"
        echo "Create it with: just create-cluster-env --env {{ env }} --cluster {{ cluster }}"
        exit 1
    fi
    set -a; source "${env_file}"; set +a

    # Session-only convenience exports. NEVER written to the .env.<env>.<cluster>
    # file itself — Git remains the source of truth for cluster identity after
    # bootstrap (see docs/reference/kops/cluster-env.md). These exist only so that
    # recipes invoked inside this shell can default --cluster / --env / --key
    # instead of the operator retyping them on every command.
    export CLUSTER_NAME="{{ cluster }}"
    export CLUSTER_ENV="{{ env }}"
    export CLUSTER_ENV_FILE="${env_file}"

    # Pin gcloud configuration selection to this sub-shell using CLOUDSDK_ACTIVE_CONFIG_NAME.
    # Prevents cross-terminal identity switching when other terminals activate configurations.
    sa_email=""
    if [ -n "${GOOGLE_APPLICATION_CREDENTIALS:-}" ] && [ -f "${GOOGLE_APPLICATION_CREDENTIALS}" ]; then
        sa_email=$(jq -r '.client_email // empty' "${GOOGLE_APPLICATION_CREDENTIALS}" 2>/dev/null || true)
    fi
    sa_user="${sa_email%@*}"
    if [ -n "${sa_user}" ] && [ -n "${PROJECT_ID:-}" ]; then
        export CLOUDSDK_ACTIVE_CONFIG_NAME="${PROJECT_ID}-${sa_user}"
    fi

    echo "=== Cluster Environment: {{ env }}/{{ cluster }} ==="
    echo "Source: ${env_file}"
    echo ""

    vars=(
        "CLUSTER_NAME"
        "CLUSTER_ENV"
        "CLUSTER_ENV_FILE"
        "PROJECT_ID"
        "GOOGLE_APPLICATION_CREDENTIALS"
        "KUBECONFIG"
        "SSH_KEY"
        "PULUMI_GCP_CREDENTIALS"
        "PULUMI_SECRET_PROVIDER"
        "PULUMI_BACKEND_URL"
        "PULUMI_STACK"
        "SA_MANAGER_KEY"
        "ASDF_DEFAULT_TOOL_VERSIONS_FILENAME"
        "CLOUDSDK_ACTIVE_CONFIG_NAME"
    )

    set_list=()
    unset_list=()

    for v in "${vars[@]}"; do
        val="${!v:-}"
        if [ -n "${val}" ]; then
            set_list+=("  ${v}=${val}")
        else
            unset_list+=("  ${v}")
        fi
    done

    echo "Set variables (${#set_list[@]}):"
    for item in "${set_list[@]}"; do
        echo "$item"
    done
    echo ""

    if [ ${#unset_list[@]} -gt 0 ]; then
        echo "Yet to be set (${#unset_list[@]}):"
        for item in "${unset_list[@]}"; do
            echo "$item"
        done
        echo ""
    fi

    echo "Type 'exit' or Ctrl-D to leave this environment."
    exec "$SHELL"

# Build the unified cluster-ops binary.
[group('setup-tools')]
build:
    go build -o bin/cluster-ops ./cmd/cluster-ops

# Update the GOOGLE_APPLICATION_CREDENTIALS line in a per-cluster env file.
# Thin wrapper — delegates platform-safe credential update to cluster-ops.
# Inside an active 'cluster-env' shell, --env/--cluster default from
# CLUSTER_ENV/CLUSTER_NAME so only --key needs to be typed.
#
# Usage: just cluster-cred --key <path> [--env <env>] [--cluster <cluster>]
# Example (inside cluster-env): just cluster-cred --key credentials/kops-cluster-creator.json
# Example (cold shell):         just cluster-cred --env dev --cluster my-cluster --key credentials/kops-cluster-creator.json
[arg("env", long="env", short="e", help="Environment name (defaults to CLUSTER_ENV env var)")]
[arg("key", long="key", short="k", help="Service account key path")]
[arg("cluster", long="cluster", short="c", help="Cluster name (defaults to CLUSTER_NAME env var)")]
[group('cluster-ops')]
cluster-cred env="" cluster="" key="": build
    #!/usr/bin/env bash
    set -euo pipefail

    e="{{ env }}"
    [ -z "${e}" ] && e="${CLUSTER_ENV:-}"
    c="{{ cluster }}"
    [ -z "${c}" ] && c="${CLUSTER_NAME:-}"
    k="{{ key }}"

    if [ -z "${e}" ] || [ -z "${c}" ]; then
        echo "ERROR: --env and --cluster are required outside an active cluster-env shell." >&2
        echo "Enter one with 'just cluster-env --env <env> --cluster <cluster>', or pass both flags." >&2
        exit 1
    fi
    if [ -z "${k}" ]; then
        echo "ERROR: --key is required." >&2
        exit 1
    fi

    ./bin/cluster-ops env set-cred "${e}" "${c}" "${k}"

# --- Pulumi Operations ---
# Setup Pulumi deployment environment
# Parameters:
#   project_id: GCP project ID
#   keyring_name: Name of the KMS keyring
#   key_name: Name of the KMS key
#   bucket_name: Name of the GCS bucket for Pulumi state

# location: Google Cloud region (optional, defaults to us-central1)
[arg("key_name", long="key-name", short="k", help="KMS key name")]
[arg("location", long="location", short="l", help="Google Cloud region")]
[arg("project_id", long="project-id", short="p", help="GCP project id (defaults to PROJECT_ID env var)")]
[arg("bucket_name", long="bucket-name", short="b", help="GCS bucket for Pulumi state")]
[arg("keyring_name", long="keyring-name", short="r", help="KMS keyring name")]
[group('pulumi-ops')]
initialize-pulumi project_id="" keyring_name key_name bucket_name location="us-central1":
    #!/usr/bin/env bash
    set -euo pipefail

    project_id="{{ project_id }}"
    [ -z "${project_id}" ] && project_id="${PROJECT_ID:-}"
    if [ -z "$project_id" ]; then
        echo "ERROR: no project id — set PROJECT_ID or pass --project-id."
        exit 1
    fi

    echo "Step 1: Creating Pulumi Manager Service Account Key"
    just gcp-sa create-sa --project "${project_id}" --sa-name pulumi-manager --roles-file gcs-files/roles-permissions/pulumi-manager-roles.txt --output-file credentials/pulumi-manager.json

    echo "Step 2: Setting PULUMI_GCP_CREDENTIALS environment variable"
    export PULUMI_GCP_CREDENTIALS="${PWD}/credentials/pulumi-manager.json"

    echo "Step 3: Creating Key Ring and Key for Pulumi secrets encryption"
    just gcp-kms create-keyring-and-key --project-id "${project_id}" --keyring-name {{ quote(keyring_name) }} --key-name {{ quote(key_name) }} --credentials-file credentials/pulumi-manager.json --location {{ quote(location) }}

    echo "Step 4: Initializing Pulumi State Store"
    just gcp-pulumi pulumi-gcs-setup --sa-json-path credentials/pulumi-manager.json --gcs-bucket {{ quote(bucket_name) }} --location {{ quote(location) }}
    echo "Pulumi deployment environment setup completed successfully!"

# Setup Pulumi deployment environment
# Parameters:
#   stack: Name of desired stack for initial pulumi projects
#   from-stack: Name of stack whose config to copy in the new stack
#   project_id: GCP project ID
#   keyring_name: Name of the KMS keyring
#   key_name: Name of the KMS key
#   bucket_name: Name of the GCS bucket for Pulumi state

# location: Google Cloud region (optional, defaults to us-central1)
[arg("stack", long="stack", short="s", help="Initial stack name")]
[arg("key_name", long="key-name", short="k", help="KMS key name")]
[arg("location", long="location", short="l", help="Google Cloud region")]
[arg("from-stack", long="from-stack", short="F", help="Stack to copy config from")]
[arg("project_id", long="project-id", short="p", help="GCP project id (defaults to PROJECT_ID env var)")]
[arg("bucket_name", long="bucket-name", short="b", help="GCS bucket for Pulumi state")]
[arg("keyring_name", long="keyring-name", short="r", help="KMS keyring name")]
[group('pulumi-ops')]
pulumi-init-and-deploy stack from-stack project_id="" keyring_name key_name bucket_name location="us-central1":
    #!/usr/bin/env bash
    set -euo pipefail

    project_id="{{ project_id }}"
    [ -z "${project_id}" ] && project_id="${PROJECT_ID:-}"
    if [ -z "$project_id" ]; then
        echo "ERROR: no project id — set PROJECT_ID or pass --project-id."
        exit 1
    fi

    just initialize-pulumi --project-id "${project_id}" --keyring-name {{ quote(keyring_name) }} --key-name {{ quote(key_name) }} --bucket-name {{ quote(bucket_name) }} --location {{ quote(location) }}
    export PULUMI_SECRET_PROVIDER="gcpkms://projects/${project_id}/locations/{{ location }}/keyRings/{{ keyring_name }}/cryptoKeys/{{ key_name }}"

    echo "Creating Initial Resources"
    just gcp-pulumi create-multiple-resources --stack {{ quote(stack) }} --from-stack {{ quote(from-stack) }} --resources-file "./pulumi-files/initial-resources.txt"
    just gcp-pulumi create-multiple-resources --stack {{ quote(stack) }} --from-stack {{ quote(from-stack) }} --resources-file "./pulumi-files/database-and-storage-resources.txt"

# ── verification & setup helpers ───────────────────────────────────────────────

# Verify every tool the cluster bootstrap depends on: core system tools plus the
# asdf-pinned binaries. Prints one line per tool with its version.
# Usage: just check-tools [--skip-asdf yes]
[arg("skip_asdf", long="skip-asdf", help="Set to 'yes' to check only core system tools")]
[group('setup-tools')]
check-tools skip_asdf="no":
    #!/usr/bin/env bash
    set -uo pipefail

    failures=0

    source "{{ justfile_directory() }}/scripts/lib/check-helpers.sh"
    CHECK_LABEL_WIDTH=10

    version_of() {
        case "$1" in
            go)       go version 2>/dev/null | awk '{print $3}' ;;
            just)     just --version 2>/dev/null | awk '{print $2}' ;;
            gcloud)   gcloud version 2>/dev/null | awk '/^Google Cloud SDK/ {print $NF; exit}' ;;
            jq)       jq --version 2>/dev/null ;;
            envsubst) envsubst --version 2>/dev/null | head -n1 | awk '{print $NF}' ;;
            kubectl)  kubectl version --client -o json 2>/dev/null | jq -r '.clientVersion.gitVersion' 2>/dev/null ;;
            kops)     kops version 2>/dev/null | awk '{print $NF; exit}' ;;
            pulumi)   pulumi version 2>/dev/null | head -n1 ;;
            velero)   velero version --client-only 2>/dev/null | awk '/Version/ {print $2; exit}' ;;
            helm)     helm version --short 2>/dev/null ;;
            k9s)      k9s version -s 2>/dev/null | awk '/Version/ {print $2; exit}' ;;
            mc)       mc --version 2>/dev/null | head -n1 | awk '{print $3}' ;;
            trivy)    trivy --version 2>/dev/null | awk '/^Version:/ {print $2; exit}' ;;
            *)        "$1" --version 2>/dev/null | head -n1 ;;
        esac
    }

    check() {
        local bin="$1" v=""
        if ! command -v "$bin" >/dev/null 2>&1; then
            bad "$bin" "not found on PATH"
            return
        fi
        v=$(version_of "$bin")
        [[ -z "$v" || "$v" == "null" ]] && v="(version unknown)"
        ok "$bin" "$v"
    }

    echo "Core system tools (install via your package manager):"
    for t in go just gcloud jq envsubst; do check "$t"; done

    if [[ "{{ skip_asdf }}" != "yes" ]]; then
        echo
        pinfile="${ASDF_DEFAULT_TOOL_VERSIONS_FILENAME:-.tool-versions}"
        echo "asdf-managed tools (pinned in ${pinfile}):"
        for t in kubectl kops pulumi velero helm k9s mc trivy; do check "$t"; done
    fi

    echo
    if [[ "$failures" -eq 0 ]]; then
        printf '\033[32mAll required tools present.\033[0m\n'
    else
        printf '\033[31m%d tool(s) missing.\033[0m Core tools: package manager. Pinned tools: just install-tools\n' "$failures"
        exit 1
    fi
