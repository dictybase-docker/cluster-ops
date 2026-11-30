#!/usr/bin/env bash
# Contract tests for the UniProt mapping recipes:
#   - `just arangodb deploy-loader` resolves the namespace from the stack file
#   - `just redis verify-uniprot` checks the two Redis mapping hashes
#
# kubectl and `just gcp-pulumi` are mocked on PATH. yq runs for real against
# the committed stack files and a throwaway fixture stack.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

just_bin="$(command -v just)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/uniprot-test.XXXXXX")"
calls="${tmp}/calls.log"
nons_stack="up-contract-$$"
nons_cfg="load-uniprot-mapping/Pulumi.${nons_stack}.yaml"
cleanup() { rm -rf "${tmp}" "${nons_cfg}"; }
trap cleanup EXIT
mkdir -p "${tmp}/bin"

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

# `just gcp-pulumi ...` is mocked; every other just call runs for real.
cat >"${tmp}/bin/just" <<MOCK
#!/usr/bin/env bash
if [[ "\${1:-}" == "gcp-pulumi" ]]; then
    echo "just \$*" >>"\${MOCK_CALLS_LOG}"
    exit 0
fi
exec "${just_bin}" "\$@"
MOCK
cat >"${tmp}/bin/kubectl" <<'MOCK'
#!/usr/bin/env bash
echo "kubectl $*" >>"${MOCK_CALLS_LOG}"
case "$*" in
    *"HLEN GENE2UNIPROT/gene"*)
        [[ "${MOCK_EXEC:-ok}" == "fail" ]] && { echo "error: pod not found" >&2; exit 1; }
        printf '%s\n' "${MOCK_GENE_LEN:-16059}" ;;
    *"HLEN UNIPROT2NAME/uniprot"*)
        [[ "${MOCK_EXEC:-ok}" == "fail" ]] && exit 1
        printf '%s\n' "${MOCK_UNIPROT_LEN:-11895}" ;;
esac
exit 0
MOCK
chmod +x "${tmp}/bin"/*
export MOCK_CALLS_LOG="${calls}"
export PATH="${tmp}/bin:${PATH}"
unset PULUMI_STACK

printf 'config:\n  load-uniprot-mapping:properties:\n    appName: load-uniprot-mapping\n' >"${nons_cfg}"

echo "=== 1. deploy-loader takes the namespace from the stack file ==="
for pair in "experiments:dev" "dcr-kube1:prod"; do
    stack="${pair%%:*}" want="${pair##*:}"
    : >"${calls}"
    out=$(just arangodb deploy-loader --folder load-uniprot-mapping --stack "${stack}" 2>&1) ||
        fail "${stack}: deploy-loader failed: ${out}"
    grep -q "kubectl get jobs -n ${want}" "${calls}" || fail "${stack}: expected namespace ${want}: $(cat "${calls}")"
    grep -q "gcp-pulumi create-resource --folder load-uniprot-mapping --stack ${stack}" "${calls}" ||
        fail "${stack}: no apply: $(cat "${calls}")"
done
echo "  namespace from stack: PASS"

echo "=== 2. deploy-loader rejects a namespace mismatch before any mutation ==="
: >"${calls}"
if out=$(just arangodb deploy-loader --folder load-uniprot-mapping --stack dcr-kube1 --namespace dev 2>&1); then
    fail "mismatch accepted: ${out}"
fi
printf '%s' "${out}" | grep -q "does not match properties.namespace 'prod'" || fail "no mismatch error: ${out}"
grep -q "gcp-pulumi" "${calls}" && fail "mutation ran before the mismatch check: $(cat "${calls}")"
echo "  mismatch: PASS"

echo "=== 3. deploy-loader fails on a missing stack file or namespace ==="
: >"${calls}"
if out=$(just arangodb deploy-loader --folder load-uniprot-mapping --stack no-such-stack 2>&1); then
    fail "missing stack file accepted: ${out}"
fi
printf '%s' "${out}" | grep -q "Pulumi.no-such-stack.yaml does not exist" || fail "no missing-file error: ${out}"
if out=$(just arangodb deploy-loader --folder load-uniprot-mapping --stack "${nons_stack}" 2>&1); then
    fail "missing namespace accepted: ${out}"
fi
printf '%s' "${out}" | grep -q "properties.namespace is not set" || fail "no missing-namespace error: ${out}"
grep -q "gcp-pulumi" "${calls}" && fail "mutation ran without a namespace: $(cat "${calls}")"
echo "  missing config: PASS"

echo "=== 4. verify-uniprot passes on positive hash counts ==="
: >"${calls}"
out=$(just redis verify-uniprot --stack dcr-kube1 2>&1) || fail "verify-uniprot failed: ${out}"
grep -q "kubectl -n prod exec deploy/redis -c redis -- redis-cli HLEN GENE2UNIPROT/gene" "${calls}" ||
    fail "wrong exec: $(cat "${calls}")"
printf '%s' "${out}" | grep -q "PASS  GENE2UNIPROT/gene: 16059 fields" || fail "no gene count: ${out}"
printf '%s' "${out}" | grep -q "PASS  UNIPROT2NAME/uniprot: 11895 fields" || fail "no uniprot count: ${out}"
echo "  positive counts: PASS"

echo "=== 5. verify-uniprot fails on empty, malformed, or failed reads ==="
for case in "MOCK_GENE_LEN=0" "MOCK_UNIPROT_LEN=ERR" "MOCK_EXEC=fail"; do
    if out=$(env "${case}" just redis verify-uniprot --stack dcr-kube1 2>&1); then
        fail "${case} accepted: ${out}"
    fi
    printf '%s' "${out}" | grep -q "FAIL" || fail "${case}: no FAIL line: ${out}"
done
if out=$(just redis verify-uniprot --stack dcr-kube1 --namespace dev 2>&1); then
    fail "verify-uniprot mismatch accepted: ${out}"
fi
printf '%s' "${out}" | grep -q "does not match properties.namespace 'prod'" || fail "no mismatch error: ${out}"
echo "  failure cases: PASS"

echo "uniprot mapping recipe contract tests PASSED"
