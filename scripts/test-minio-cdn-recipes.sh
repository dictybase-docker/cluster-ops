#!/usr/bin/env bash
# Contract tests for the public CDN bucket recipes:
#   - `just minio configure-cdn-bucket`
#   - `just minio verify-cdn-bucket`
#
# go, kubectl, mc, gh, curl and openssl are mocked on PATH. The go mock runs
# the child after `--` of `forward run` like the real command. The tests
# check preflight order, secret handling, policy scope and rerun behavior.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

tmp="$(mktemp -d)"
mock_bin="${tmp}/bin"
mkdir -p "${mock_bin}"
calls="${tmp}/calls.log"
cleanup() { rm -rf "${tmp}"; }
trap cleanup EXIT

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

cat > "${mock_bin}/go" <<'MOCK'
#!/usr/bin/env bash
echo "go $*" >> "${MOCK_CALLS_LOG}"
if [[ "$*" == *" forward run "* ]]; then
    while [[ $# -gt 0 && "$1" != "--" ]]; do shift; done
    shift
    export FORWARD_PORT=45678
    exec "$@"
fi
MOCK
cat > "${mock_bin}/kubectl" <<'MOCK'
#!/usr/bin/env bash
echo "kubectl $*" >> "${MOCK_CALLS_LOG}"
case "$*" in
    *"{.data.rootUser}"*) printf 'rootuser' | base64 ;;
    *"{.data.rootPassword}"*) printf 'rootpass' | base64 ;;
esac
MOCK
cat > "${mock_bin}/mc" <<'MOCK'
#!/usr/bin/env bash
stdin=""
[[ "$1 $2 $3" == "admin user add" || "$1 $2" == "alias set" ]] && stdin=$(cat | tr '\n' ' ')
echo "mc $* STDIN=${stdin} HOST=${MC_HOST_minio_dst:-unset}" >> "${MOCK_CALLS_LOG}"
case "$1 $2 $3" in
    "admin policy create") cp "$6" "${MOCK_POLICY_COPY}" ;;
    "anonymous set-json "*) cp "$3" "${MOCK_ANON_COPY}" ;;
    "admin user info")
        [[ "${MOCK_USER_EXISTS:-no}" == "yes" ]] || exit 1
        if [[ "$*" == *--json* ]]; then
            printf '{"policyName":"%s"}\n' "${MOCK_USER_POLICY:-}"
        fi ;;
esac
case "$1 $2" in
    "version info") echo "cdn/widgets versioning is enabled" ;;
esac
exit 0
MOCK
cat > "${mock_bin}/gh" <<'MOCK'
#!/usr/bin/env bash
stdin=""
[[ "$1 $2" == "secret set" ]] && stdin=$(cat)
echo "gh $* STDIN=${stdin}" >> "${MOCK_CALLS_LOG}"
case "$1 $2" in
    "repo view") exit "${MOCK_GH_REPO_EXIT:-0}" ;;
    "variable list") echo '[{"name":"MINIO_ENDPOINT","value":"https://storage.example.org"},{"name":"MINIO_BUCKET","value":"widgets"}]' ;;
    "secret list") printf 'MINIO_ACCESS_KEY\nMINIO_SECRET_KEY\n' ;;
esac
exit 0
MOCK
cat > "${mock_bin}/curl" <<'MOCK'
#!/usr/bin/env bash
echo "curl $*" >> "${MOCK_CALLS_LOG}"
case "$*" in
    *"-D -"*) printf 'HTTP/1.1 200 OK\r\ncontent-type: application/javascript\r\naccess-control-allow-origin: https://example.org\r\n' ;;
    *"/widgets/ "*|*"/widgets/") printf '403' ;;
    *"%{http_code}"*) printf '200' ;;
esac
exit 0
MOCK
printf '#!/usr/bin/env bash\necho SECRETKEY123\n' > "${mock_bin}/openssl"
chmod +x "${mock_bin}"/*
export MOCK_CALLS_LOG="${calls}" MOCK_POLICY_COPY="${tmp}/policy.json" MOCK_ANON_COPY="${tmp}/anon.json"
export PATH="${mock_bin}:${PATH}" PULUMI_STACK=dcr-kube1

cfg() {
    just minio configure-cdn-bucket --bucket widgets --repo dictyBase/dcr-widgets \
        --endpoint https://storage.example.org "$@"
}

# 1. Missing or bad flags fail before any change.
for args in "--bucket widgets --endpoint https://storage.example.org" \
            "--bucket widgets --repo a/b --endpoint http://storage.example.org" \
            "--bucket Bad_Name --repo a/b --endpoint https://storage.example.org" \
            "--bucket widgets --repo a/b --endpoint https://storage.example.org --rotate-secret maybe"; do
    : > "${calls}"
    # shellcheck disable=SC2086
    if just minio configure-cdn-bucket $args >/dev/null 2>&1; then fail "bad flags accepted: $args"; fi
    grep -qE '^(mc|gh secret|gh variable|go )' "${calls}" && fail "mutation before validation: $args"
done

# 2. Namespace mismatch with the stack config fails before any change.
: > "${calls}"
if cfg --namespace dev >/dev/null 2>&1; then fail "namespace mismatch accepted"; fi
grep -q '^mc ' "${calls}" && fail "mc ran after a namespace mismatch"

# 3. Unreadable GitHub repository fails before any change.
: > "${calls}"
if MOCK_GH_REPO_EXIT=1 cfg >/dev/null 2>&1; then fail "unreadable repo accepted"; fi
grep -q '^mc ' "${calls}" && fail "mc ran after gh repo view failed"

# 4. New user: bucket, scoped policies, secret to GitHub first, then MinIO.
: > "${calls}"
out=$(cfg 2>&1) || fail "configure failed: ${out}"
grep -q 'SECRETKEY123' <<<"${out}" && fail "secret key printed to output"
grep -q '^mc mb --ignore-existing minio_dst/widgets' "${calls}" || fail "bucket not created"
grep -q '^mc version enable minio_dst/widgets' "${calls}" || fail "version history not enabled"
grep -q 'HOST=http://rootuser:rootpass@localhost:45678' "${calls}" || fail "root alias not passed through env"
grep -q 'rootpass' <(grep -v 'HOST=' "${calls}") && fail "root password leaked into argv"
jq -e '.Statement | length == 1 and .[0].Action == ["s3:GetObject"] and .[0].Resource == ["arn:aws:s3:::widgets/*"]' \
    "${MOCK_ANON_COPY}" >/dev/null || fail "anonymous policy is not GetObject on widgets/* only"
jq -e '[.Statement[].Resource[]] | all(startswith("arn:aws:s3:::widgets"))' "${MOCK_POLICY_COPY}" >/dev/null \
    || fail "publish policy reaches outside the bucket"
grep -q '^gh secret set MINIO_ACCESS_KEY -R dictyBase/dcr-widgets STDIN=widgets-ci$' "${calls}" || fail "access key secret wrong"
grep -q '^gh secret set MINIO_SECRET_KEY -R dictyBase/dcr-widgets STDIN=SECRETKEY123$' "${calls}" || fail "secret key secret wrong"
grep -q '^mc admin user add minio_dst STDIN=widgets-ci SECRETKEY123' "${calls}" || fail "user not added through stdin"
grep -q '^mc admin policy attach minio_dst widgets-publish --user widgets-ci' "${calls}" || fail "policy not attached"
sec_line=$(grep -n '^gh secret set MINIO_SECRET_KEY' "${calls}" | cut -d: -f1)
add_line=$(grep -n '^mc admin user add' "${calls}" | cut -d: -f1)
[[ "${sec_line}" -lt "${add_line}" ]] || fail "GitHub secret must be written before the MinIO user"
grep -q '^gh variable set MINIO_ENDPOINT -R dictyBase/dcr-widgets -b https://storage.example.org' "${calls}" || fail "endpoint variable missing"
grep -q '^gh variable set MINIO_BUCKET -R dictyBase/dcr-widgets -b widgets' "${calls}" || fail "bucket variable missing"
pre_line=$(grep -n '^gh repo view' "${calls}" | cut -d: -f1)
mb_line=$(grep -n '^mc mb' "${calls}" | cut -d: -f1)
[[ "${pre_line}" -lt "${mb_line}" ]] || fail "preflight must precede the first mutation"

# 5. Rerun with an existing user: no new secret, no second attach.
: > "${calls}"
out=$(MOCK_USER_EXISTS=yes MOCK_USER_POLICY=widgets-publish cfg 2>&1) || fail "rerun failed: ${out}"
grep -q '^gh secret set' "${calls}" && fail "rerun overwrote GitHub secrets"
grep -q '^mc admin user add' "${calls}" && fail "rerun reset the user secret"
grep -q '^mc admin policy attach' "${calls}" && fail "rerun attached the policy twice"

# 6. Rotate replaces the secret of an existing user.
: > "${calls}"
MOCK_USER_EXISTS=yes MOCK_USER_POLICY=widgets-publish cfg --rotate-secret yes >/dev/null 2>&1 || fail "rotate failed"
grep -q '^gh secret set MINIO_SECRET_KEY' "${calls}" || fail "rotate did not write the GitHub secret"
grep -q '^mc admin user add' "${calls}" || fail "rotate did not update the MinIO user"

# 7. Verify passes on a good setup and cleans the probe object.
: > "${calls}"
out=$(MOCK_USER_EXISTS=yes MOCK_USER_POLICY=widgets-publish \
    just minio verify-cdn-bucket --bucket widgets --repo dictyBase/dcr-widgets \
    --endpoint https://storage.example.org 2>&1) || fail "verify failed: ${out}"
grep -q 'All checks passed.' <<<"${out}" || fail "verify did not report success"
grep -q '^mc rm --versions --force --recursive cdn/widgets/_verify/' "${calls}" || fail "probe object not removed"

# 8. Verify fails when the user lacks the policy.
if MOCK_USER_EXISTS=yes MOCK_USER_POLICY=readwrite \
    just minio verify-cdn-bucket --bucket widgets --repo dictyBase/dcr-widgets \
    --endpoint https://storage.example.org >/dev/null 2>&1; then fail "verify passed without the policy"; fi

# 9. No minio recipe hardcodes a namespace default; every one resolves it.
if grep -nE '^[a-z][a-z0-9_-]* .*namespace="[^"]+"' just_modules/minio.justfile; then
    fail "a minio recipe hardcodes a namespace default"
fi
for r in deploy import-bucket verify deploy-backup source-secret-value configure-source-secrets configure-restore; do
    body=$(awk -v r="$r" '$0 ~ "^"r" " {on=1; next} on && /^[^ \t#\[]/ {exit} on' just_modules/minio.justfile)
    grep -q '_resolve-namespace' <<<"${body}" || fail "$r does not resolve the namespace"
done

# 10. The namespace comes from properties.namespace, and a mismatch fails.
[[ "$(PULUMI_STACK=experiments just minio _resolve-namespace)" == "dev" ]] || fail "experiments namespace is not dev"
[[ "$(PULUMI_STACK=dcr-kube1 just minio _resolve-namespace)" == "prod" ]] || fail "dcr-kube1 namespace is not prod"
if PULUMI_STACK=experiments just minio _resolve-namespace --namespace prod >/dev/null 2>&1; then
    fail "a --namespace that does not match the stack config passed"
fi

echo "minio CDN bucket recipe tests passed"
