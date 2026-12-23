#!/usr/bin/env bash
# Contract tests for pause-cluster and resume-cluster recipes in just_modules/cluster.justfile.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

tmp="$(mktemp -d)"
mock_bin="${tmp}/bin"
mkdir -p "${mock_bin}"
calls="${tmp}/calls.log"
state_dir="${tmp}/state"
mkdir -p "${state_dir}"
cleanup() { rm -rf "${tmp}"; }
trap cleanup EXIT

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

cat > "${mock_bin}/gcloud" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
echo "gcloud $*" >> "${MOCK_CALLS_LOG}"

sub1="${1:-}"
sub2="${2:-}"
sub3="${3:-}"
sub4="${4:-}"

if [ "${sub1} ${sub2} ${sub3} ${sub4}" = "compute instance-groups managed list" ]; then
    cat "${MOCK_MIGS_JSON}"
    exit 0
fi

if [ "${sub1} ${sub2} ${sub3}" = "compute instance-templates list" ]; then
    cat "${MOCK_TPLS_JSON}"
    exit 0
fi

if [ "${sub1} ${sub2} ${sub3} ${sub4}" = "compute instance-groups managed resize" ]; then
    exit 0
fi

if [ "${sub1} ${sub2} ${sub3} ${sub4}" = "compute instance-groups managed wait-until" ]; then
    exit 0
fi

echo "unexpected gcloud invocation: $*" >&2
exit 1
MOCK
chmod +x "${mock_bin}/gcloud"

export MOCK_CALLS_LOG="${calls}"
export MOCK_MIGS_JSON="${state_dir}/migs.json"
export MOCK_TPLS_JSON="${state_dir}/templates.json"
export PATH="${mock_bin}:${PATH}"

# Clear ambient cluster-env vars so tests stay isolated.
unset CLUSTER_NAME PROJECT_ID KOPS_CLUSTER_NAME KOPS_STATE_STORE || true

write_dcr_experiments_fixtures() {
    cat > "${MOCK_MIGS_JSON}" <<'JSON'
[
  {"name":"c-control-plane-us-central1-c-dictycr-dev-staging-dcr-ex-abc123","zone":"https://www.googleapis.com/compute/v1/projects/dcr-experiments/zones/us-central1-c","targetSize":1,"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-experiments/global/instanceTemplates/tpl-exp-cp"},
  {"name":"c-control-plane-us-central1-c-other-cluster-xyz999","zone":"https://www.googleapis.com/compute/v1/projects/dcr-experiments/zones/us-central1-c","targetSize":1,"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-experiments/global/instanceTemplates/tpl-other-cp"},
  {"name":"c-nodes-us-central1-c-dictycr-dev-staging-dcr-ex-def456","zone":"https://www.googleapis.com/compute/v1/projects/dcr-experiments/zones/us-central1-c","targetSize":4,"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-experiments/global/instanceTemplates/tpl-exp-nodes"}
]
JSON
    cat > "${MOCK_TPLS_JSON}" <<'JSON'
[
  {"name":"tpl-exp-cp","selfLink":"https://www.googleapis.com/compute/v1/projects/dcr-experiments/global/instanceTemplates/tpl-exp-cp","properties":{"metadata":{"items":[{"key":"cluster-name","value":"dictycr-dev-staging-dcr-experiments-k8s.local"},{"key":"startup-script","value":"#!/bin/bash\necho nodeup\n"}]}}},
  {"name":"tpl-other-cp","selfLink":"https://www.googleapis.com/compute/v1/projects/dcr-experiments/global/instanceTemplates/tpl-other-cp","properties":{"metadata":{"items":[{"key":"cluster-name","value":"other-cluster-k8s.local"},{"key":"startup-script","value":"#!/bin/bash\necho nodeup\n"}]}}},
  {"name":"tpl-exp-nodes","selfLink":"https://www.googleapis.com/compute/v1/projects/dcr-experiments/global/instanceTemplates/tpl-exp-nodes","properties":{"metadata":{"items":[{"key":"cluster-name","value":"dictycr-dev-staging-dcr-experiments-k8s.local"},{"key":"startup-script","value":"#!/bin/bash\necho nodeup\n"}]}}}
]
JSON
}

write_dcr_kube1_fixtures() {
    local cp_size="$1" nodes_a="$2" nodes_b="$3" nodes_c="$4" db_a="$5" db_b="$6" db_c="$7"
    cat > "${MOCK_MIGS_JSON}" <<JSON
[
  {"name":"a-control-plane-us-central1-a-dcr-kube1-k8s-local-001","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-a","targetSize":${cp_size},"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-cp-a"},
  {"name":"b-control-plane-us-central1-b-dcr-kube1-k8s-local-002","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-b","targetSize":${cp_size},"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-cp-b"},
  {"name":"c-control-plane-us-central1-c-dcr-kube1-k8s-local-003","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-c","targetSize":${cp_size},"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-cp-c"},
  {"name":"a-nodes-dcr-kube1-k8s-local-101","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-a","targetSize":${nodes_a},"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-nodes"},
  {"name":"a-nodes-extra-dcr-kube1-k8s-local-999","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-a","targetSize":0,"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-nodes-extra"},
  {"name":"b-nodes-dcr-kube1-k8s-local-102","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-b","targetSize":${nodes_b},"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-nodes"},
  {"name":"c-nodes-dcr-kube1-k8s-local-103","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-c","targetSize":${nodes_c},"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-nodes"},
  {"name":"a-stateless-web-dcr-kube1-k8s-local-201","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-a","targetSize":0,"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-web"},
  {"name":"b-stateless-web-dcr-kube1-k8s-local-202","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-b","targetSize":0,"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-web"},
  {"name":"c-stateless-web-dcr-kube1-k8s-local-203","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-c","targetSize":0,"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-web"},
  {"name":"a-stateful-db-dcr-kube1-k8s-local-301","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-a","targetSize":${db_a},"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-db"},
  {"name":"b-stateful-db-dcr-kube1-k8s-local-302","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-b","targetSize":${db_b},"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-db"},
  {"name":"c-stateful-db-dcr-kube1-k8s-local-303","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-c","targetSize":${db_c},"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-db"},
  {"name":"a-batch-spot-dcr-kube1-k8s-local-401","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-a","targetSize":0,"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-spot"},
  {"name":"b-batch-spot-dcr-kube1-k8s-local-402","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-b","targetSize":0,"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-spot"},
  {"name":"c-batch-spot-dcr-kube1-k8s-local-403","zone":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/zones/us-central1-c","targetSize":0,"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-spot"}
]
JSON
    cat > "${MOCK_TPLS_JSON}" <<'JSON'
[
  {"name":"tpl-cp-a","selfLink":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-cp-a","properties":{"metadata":{"items":[{"key":"cluster-name","value":"dcr-kube1-k8s.local"},{"key":"startup-script","value":"#!/bin/bash\necho nodeup\n"}]}}},
  {"name":"tpl-cp-b","selfLink":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-cp-b","properties":{"metadata":{"items":[{"key":"cluster-name","value":"dcr-kube1-k8s.local"},{"key":"startup-script","value":"#!/bin/bash\necho nodeup\n"}]}}},
  {"name":"tpl-cp-c","selfLink":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-cp-c","properties":{"metadata":{"items":[{"key":"cluster-name","value":"dcr-kube1-k8s.local"},{"key":"startup-script","value":"#!/bin/bash\necho nodeup\n"}]}}},
  {"name":"tpl-nodes","selfLink":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-nodes","properties":{"metadata":{"items":[{"key":"cluster-name","value":"dcr-kube1-k8s.local"},{"key":"startup-script","value":"#!/bin/bash\necho nodeup\n"}]}}},
  {"name":"tpl-nodes-extra","selfLink":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-nodes-extra","properties":{"metadata":{"items":[{"key":"cluster-name","value":"dcr-kube1-k8s.local"},{"key":"startup-script","value":"#!/bin/bash\necho nodeup\n"}]}}},
  {"name":"tpl-web","selfLink":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-web","properties":{"metadata":{"items":[{"key":"cluster-name","value":"dcr-kube1-k8s.local"},{"key":"startup-script","value":"#!/bin/bash\necho nodeup\n"}]}}},
  {"name":"tpl-db","selfLink":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-db","properties":{"metadata":{"items":[{"key":"cluster-name","value":"dcr-kube1-k8s.local"},{"key":"startup-script","value":"#!/bin/bash\necho nodeup\n"}]}}},
  {"name":"tpl-spot","selfLink":"https://www.googleapis.com/compute/v1/projects/dcr-kube1/global/instanceTemplates/tpl-spot","properties":{"metadata":{"items":[{"key":"cluster-name","value":"dcr-kube1-k8s.local"},{"key":"startup-script","value":"#!/bin/bash\necho nodeup\n"}]}}}
]
JSON
}

echo "=== 1. cross-cluster / project mismatch fails closed with zero mutations ==="
write_dcr_experiments_fixtures
: > "${calls}"
if CLUSTER_NAME=dcr-kube1 PROJECT_ID=dcr-kube1 just gcp-cluster pause-cluster --cluster dcr-experiments --confirm yes >/dev/null 2>&1; then
    fail "pause-cluster must reject --cluster conflicting with active cluster-env"
fi
if grep -q "managed resize" "${calls}"; then
    fail "no resize should happen on cluster-env conflict: $(cat "${calls}")"
fi
if just gcp-cluster pause-cluster --cluster dcr-experiments --project dcr-kube1 --confirm yes >/dev/null 2>&1; then
    fail "pause-cluster must reject mismatched --project"
fi
if grep -q "managed resize" "${calls}"; then
    fail "no resize should happen on project mismatch: $(cat "${calls}")"
fi
echo "  mismatch guards: PASS"

echo "=== 2. dcr-experiments 63-char truncated MIG pause ordering ==="
write_dcr_experiments_fixtures
: > "${calls}"
CLUSTER_NAME=dcr-experiments PROJECT_ID=dcr-experiments \
    just gcp-cluster pause-cluster --confirm yes >/dev/null
if grep -q "other-cluster" "${calls}"; then
    fail "pause-cluster touched other-cluster MIG: $(cat "${calls}")"
fi
cp_resize_line=$(grep -n "managed resize c-control-plane-us-central1-c-dictycr-dev-staging-dcr-ex-abc123 --size=0" "${calls}" | cut -d: -f1)
cp_wait_line=$(grep -n "managed wait-until --stable c-control-plane-us-central1-c-dictycr-dev-staging-dcr-ex-abc123" "${calls}" | cut -d: -f1)
node_resize_line=$(grep -n "managed resize c-nodes-us-central1-c-dictycr-dev-staging-dcr-ex-def456 --size=0" "${calls}" | cut -d: -f1)
[ -n "${cp_resize_line}" ] && [ -n "${cp_wait_line}" ] && [ -n "${node_resize_line}" ] \
    || fail "missing expected pause calls: $(cat "${calls}")"
[ "${cp_resize_line}" -lt "${cp_wait_line}" ] && [ "${cp_wait_line}" -lt "${node_resize_line}" ] \
    || fail "Master wait-until --stable must precede Node resize: $(cat "${calls}")"
echo "  dcr-experiments pause ordering: PASS"

echo "=== 3. dcr-kube1 multi-zone resume distributes minSize and boots masters first ==="
write_dcr_kube1_fixtures 0 0 0 0 0 0 0
: > "${calls}"
CLUSTER_NAME=dcr-kube1 PROJECT_ID=dcr-kube1 \
    just gcp-cluster resume-cluster >/dev/null
grep -q "managed resize a-control-plane-us-central1-a-dcr-kube1-k8s-local-001 --size=1" "${calls}" \
    || fail "missing cp-a resume: $(cat "${calls}")"
grep -q "managed resize b-control-plane-us-central1-b-dcr-kube1-k8s-local-002 --size=1" "${calls}" \
    || fail "missing cp-b resume: $(cat "${calls}")"
grep -q "managed resize c-control-plane-us-central1-c-dcr-kube1-k8s-local-003 --size=1" "${calls}" \
    || fail "missing cp-c resume: $(cat "${calls}")"
grep -q "managed resize a-nodes-dcr-kube1-k8s-local-101 --size=1" "${calls}" \
    || fail "missing nodes-a resume: $(cat "${calls}")"
grep -q "managed resize b-nodes-dcr-kube1-k8s-local-102 --size=1" "${calls}" \
    || fail "missing nodes-b resume: $(cat "${calls}")"
if grep -q "c-nodes-dcr-kube1-k8s-local-103" "${calls}"; then
    fail "nodes-c should stay 0 when minSize=2 across 3 zones: $(cat "${calls}")"
fi
grep -q "managed resize a-stateful-db-dcr-kube1-k8s-local-301 --size=1" "${calls}" \
    || fail "missing stateful-db-a resume: $(cat "${calls}")"
if grep -q "stateless-web\|batch-spot" "${calls}"; then
    fail "0-minSize pools must be skipped: $(cat "${calls}")"
fi
last_cp_wait=$(grep -n "managed wait-until --stable [abc]-control-plane-" "${calls}" | tail -n1 | cut -d: -f1)
first_node_resize=$(grep -n "managed resize [abc]-nodes-" "${calls}" | head -n1 | cut -d: -f1)
[ "${last_cp_wait}" -lt "${first_node_resize}" ] \
    || fail "Master wait-until must precede Node resize on resume: $(cat "${calls}")"
echo "  dcr-kube1 multi-zone resume: PASS"

echo "=== 4. resume-cluster never shrinks already-running / autoscaled MIGs ==="
write_dcr_kube1_fixtures 1 0 0 3 1 1 1
: > "${calls}"
CLUSTER_NAME=dcr-kube1 PROJECT_ID=dcr-kube1 \
    just gcp-cluster resume-cluster >/dev/null
if grep -q "managed resize" "${calls}"; then
    fail "resume-cluster must not resize when current totals >= minSize: $(cat "${calls}")"
fi
echo "  autoscaled non-shrink guard: PASS"

echo "=== 5. missing MIG match fails in preflight before any mutation ==="
cat > "${MOCK_MIGS_JSON}" <<'JSON'
[
  {"name":"c-control-plane-us-central1-c-dictycr-dev-staging-dcr-ex-abc123","zone":"https://www.googleapis.com/compute/v1/projects/dcr-experiments/zones/us-central1-c","targetSize":1,"instanceTemplate":"https://www.googleapis.com/compute/v1/projects/dcr-experiments/global/instanceTemplates/tpl-exp-cp"}
]
JSON
cat > "${MOCK_TPLS_JSON}" <<'JSON'
[
  {"name":"tpl-exp-cp","selfLink":"https://www.googleapis.com/compute/v1/projects/dcr-experiments/global/instanceTemplates/tpl-exp-cp","properties":{"metadata":{"items":[{"key":"cluster-name","value":"dictycr-dev-staging-dcr-experiments-k8s.local"},{"key":"kube-env","value":"INSTANCE_GROUP_NAME: control-plane-us-central1-c\n"}]}}}
]
JSON
: > "${calls}"
if CLUSTER_NAME=dcr-experiments PROJECT_ID=dcr-experiments just gcp-cluster pause-cluster --confirm yes >/dev/null 2>&1; then
    fail "pause-cluster must fail when a MIG is missing"
fi
if grep -q "managed resize" "${calls}"; then
    fail "preflight failure must prevent Master resize: $(cat "${calls}")"
fi
echo "  preflight-before-mutation: PASS"

echo "cluster pause/resume contract tests PASSED"
