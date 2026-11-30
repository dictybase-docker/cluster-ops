# Go Migration Plans

Replace brittle shell in `just_modules/*.justfile` and `scripts/` with Go in
`cmd/cluster-ops` — client-go, the official GCP SDKs, and terratest only for
the port-forward tunnel and k3d integration tests.

| Plan | Scope | Status |
|------|-------|--------|
| [Phase 1 implementation](checks-phase1-implementation.md) | Shared foundation + the four backend deploy-gate checks, task by task | Ready to execute — verified on a clean branch copy |
| [Review fixes](review-fixes.md) | Defects found reviewing port-forward, wait/poll and checks phase 2, task by task | Ready to execute — replay-verified on a copy of `bd0fdee` |
| [Checks and probes](checks-probes.md) | All check/verify/validate recipes; phases 1–3 | Partly executed via [checks-remaining-implementation.md](checks-remaining-implementation.md) (stragglers + cluster validation) |
| [Port-forward](port-forward.md) | The 8 `kubectl port-forward` invocations | Proposed — needs phase 1 |
| [Wait and poll](wait-poll.md) | `sleep`/`until` loops and `kubectl wait` → `internal/waitfor` | Proposed — needs phase 1 |
| [GCP converge](gcp-converge.md) | `gcloud` mutations → describe-then-create in `internal/gcp` | Proposed |
| [Pulumi Automation API](pulumi-automation.md) | Pulumi CLI orchestration → `internal/pulumiauto` | Optional — go/no-go criteria inside |
| [ArangoDB probes and restic Jobs](arangodb-probes-and-restic-jobs.md) | `_pod-output`, `_arangosh-probe`, `_database-exists`, `_database-has-collections`, `_restic-snapshots-json`, `_restic-ls` → `internal/arangoprobe` + `internal/resticjob` | Implemented — unit, subprocess, and contract gates pass; the k3d integration tests (`just test-arangodb-go-integration`) are not run yet |

Order: phase 1 first — it creates `internal/preflight`, `internal/kube` and
`internal/registry`, which every other plan builds on.
