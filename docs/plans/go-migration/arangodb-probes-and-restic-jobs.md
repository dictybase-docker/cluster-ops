# ArangoDB Probes and Restic Read-Only Jobs Implementation Plan

**Status:** Implemented. The unit, subprocess, and contract gates pass. The k3d integration tests (`just test-arangodb-go-integration`) are not run yet.

> For agent workers: Use `superpowers:subagent-driven-development` or `superpowers:executing-plans` to execute each task in sequence. Mark each checkbox (`- [ ]`) when the step is complete.

**Goal:** Replace `_pod-output`, `_arangosh-probe`, `_database-exists`, `_database-has-collections`, `_restic-snapshots-json`, and `_restic-ls` in `just_modules/arangodb.justfile` with compiled Go subcommands under `cmd/cluster-ops`.

**Architecture:** Database checks open a context-aware port-forward session with `kube.Forward` (`LocalPort: 0`) and query the ArangoDB HTTP REST API directly with zero cluster pods. Restic checks run `PreflightSecret` and create a typed `batch/v1` `Job` (`backoffLimit: 0`, `activeDeadlineSeconds`, `ttlSecondsAfterFinished: 60`). Parallel `Pod` and `Job` observers watch the `Job` with `watchtools.UntilWithSync`, read bounded logs, and run best-effort client deletion. Server-side TTL deletes remaining objects. Private `just` recipes build and execute `./bin/cluster-ops` directly. As a result, exit codes `0`, `1`, `3`, and `4` return unmodified.

**Tech Stack:** Go 1.26, `github.com/IBM/fp-go/v2`, `k8s.io/client-go` v0.37.2, `github.com/urfave/cli/v2`, `github.com/stretchr/testify/require`, `golangci-lint`, and `gopls`.

**Spec:** [`docs/plans/go-migration/port-forward.md`](port-forward.md) and [`docs/reference/arangodb/restore-database.md`](../../reference/arangodb/restore-database.md).

## Table of Contents

- [Global Constraints](#global-constraints)
- [Review Focus](#review-focus)
- [Why This Migration Exists](#why-this-migration-exists)
- [File Structure](#file-structure)
- [Task 1: Create `internal/arangoprobe` Types, Validation, Secret Reader, and `kube.Forward` Opener](#task-1-create-internalarangoprobe-types-validation-secret-reader-and-kubeforward-opener)
- [Task 2: Implement Bounded HTTP `CheckDatabaseExists` and `CheckDatabaseHasCollections`](#task-2-implement-bounded-http-checkdatabaseexists-and-checkdatabasehascollections)
- [Task 3: Create `internal/resticjob` Types, Job Builder, Secret Preflight, and NDJSON Parsers](#task-3-create-internalresticjob-types-job-builder-secret-preflight-and-ndjson-parsers)
- [Task 4: Implement `ExecuteJob` Parallel Watchers, Outcome Separation, and Best-Effort Cleanup](#task-4-implement-executejob-parallel-watchers-outcome-separation-and-best-effort-cleanup)
- [Task 5: Wire `cluster-ops arangodb` Subcommands and Real-Binary Exit-Code Tests](#task-5-wire-cluster-ops-arangodb-subcommands-and-real-binary-exit-code-tests)
- [Task 6: Rewire `just_modules/arangodb.justfile` and Add Contract and k3d Integration Tests](#task-6-rewire-just_modulesarangodbjustfile-and-add-contract-and-k3d-integration-tests)
- [Acceptance Criteria](#acceptance-criteria)
- [Rollback](#rollback)

## Global Constraints

- **Load `fp-go` skills and lessons before any Go edit:** Call `memory_lessons(category="fp-go")`. Load `fp-go`, `fp-go-pipe-flow`, `fp-go-predicates`, `fp-go-lens`, `fp-go-http`, and `fp-go-loom`. Use only `Option`, `Either`, `IO`, and `IOEither`, with `L.MakeLens` accessors in flat `F.PipeN` pipelines. Use predicates, not pure boolean `if` branches. Do not copy legacy imperative code. Keep `cmd/cluster-ops/` `urfave/cli` definitions plain.
- **Run all gates on every `.go` change:** Run the four `rg` checks in `~/.pi/agent/AGENTS.md`. Those checks cover nested calls, direct combinator calls, populated struct literals, and `slices.Concat`. Audit unexported helpers for single-use wrappers. Run `golangci-lint fmt`, `golangci-lint run ./...`, and `go test -race ./...`. Also run `gopls check -severity=hint` across all tracked non-generated first-party `.go` files.
- **Execute the compiled binary for custom exit codes:** Do not use `go run`. `go run` converts `os.Exit(3)` and `os.Exit(4)` into exit code `1` and writes `exit status 3` to stderr. Every `just` wrapper must execute `./bin/cluster-ops` (or `$CLUSTER_OPS_BIN` in tests) directly.
- **Bind cluster identity explicitly:** Read kubeconfig, context, namespace, Service, and Secret from explicit flags or `just cluster-env` variables. Do not read ambient `gcloud` configuration or ambient `$PULUMI_STACK` inside `internal/` packages.
- **Keep secrets out of `argv` and URLs:** Send ArangoDB credentials in the HTTP `Authorization` header. Mount restic credentials through Kubernetes `secretKeyRef` environment variables and read-only Secret volumes.

## Review Focus

- **Pass `just` exit codes with a test binary, not a production backdoor:** Wrappers execute `./bin/cluster-ops` directly, not `go run`. Production code reads root credentials from the Kubernetes Secret into local process memory and sends them only over the loopback port-forward socket. Production exposes zero endpoint-override environment variables. `cmd/cluster-ops/arangodb_exec_test.go` compiles a `go test -c` helper binary that runs `arangodbCommandWith(testDeps)` through `just` (`CLUSTER_OPS_BIN`). This binary makes sure that `just` returns exit codes `0`, `1`, `3`, and `4`.
- **Decoy or malformed HTTP `200` on port 8529:** JSON decoders use pointer fields (`Error *bool`, `Code *int`, `Result *[]string`). Empty `{}` or HTML does not decode to `error: false`. Also, `db-exists` must find `"_system"` in `Result` before exit `3`.
- **Pinned `restic/restic:0.17.0` `ls --json` exits `0` on a missing path:** Live tests on `gs://restic-arangodb-backup-dcr-experiments` showed this behavior. A missing path exits `0` and prints only the `"struct_type":"snapshot"` header line. `FilterSnapshotPaths` must find a valid snapshot header. It rejects malformed NDJSON lines, examines path boundaries, and fails when zero node lines match.
- **Truncated logs or oversized HTTP bodies:** HTTP reads (`4 MiB + 1`) and log reads (`16 MiB + 1`) read one byte past the cap. Both fail explicitly with `KindOversizedOutput` when the stream reaches the cap.
- **Job failure before pod creation and concurrent runs:** Parallel `Job` and `Pod` watches find `JobFailed` conditions (`QuotaExceeded`, `DeadlineExceeded`) even when zero pods exist. `GenerateRunID` appends 4 random hex bytes (`restic-ls-<unix>-<8hex>`), and the pod filter examines `metav1.IsControlledBy(pod, createdJob)`.

---

## Why This Migration Exists

Commit `11513a9` removed `kubectl run --rm -i` attach races. The shell helper starts a detached pod, polls `.status.phase`, reads `kubectl logs`, and deletes the pod in a `trap`. Six operational weaknesses remain:

1. **Slow failure on broken configuration:** A missing Secret or invalid image leaves `.status.phase` in `Pending` for the full 300-second timeout.
2. **Hidden authorization errors:** The shell loop starts a new `kubectl` process every 2 seconds and discards `401` and `403` errors with `2>/dev/null || true`.
3. **Untyped JSON overrides and text filters:** Shell recipes assemble pod JSON strings with `jq` and filter `restic` text output with `awk` and `grep`.
4. **No server-side garbage collection:** A bare `Pod` has no TTL controller. As a result, `SIGKILL` or laptop disconnect leaves orphan pods in `prod`. Client deletion is always best-effort. Thus server-side `activeDeadlineSeconds` and `ttlSecondsAfterFinished` must give secondary cleanup.
5. **Unnecessary pods for ArangoDB checks:** `_arangosh-probe` starts a pod and reads `arangodb-cluster/Pulumi.<stack>.yaml`, which is not present on `arangodb-single` clusters (`dcr-experiments`). The coordinator HTTP API returns that metadata in milliseconds with zero pods.
6. **Fragile shell mocks:** `scripts/test-arangodb-single-db-restore.sh` simulates `kubectl` pod state transitions in bash, not typed Go unit tests.

Note: `internal/preflight/datastore/arangodb.go` (`arangoAppProbe`) also creates bare `arango-app-check-*` pods without deletion. That file is outside the scope of this plan. A separate follow-up task will migrate it.

---

## File Structure

**Create:**
- `internal/arangoprobe/types.go` — `Config`, `TunnelEndpoint`, `TunnelOpener`, `Presence`, `ErrorKind`, `ProbeError`, timeout and size constants, exit-code constants, and `Config` lenses.
- `internal/arangoprobe/probe.go` — `ValidateDBName`, `ReadRootPassword`, `ForwardTunnelOpener` (over `kube.Forward` with dial timer), `CheckDatabaseExists`, and `CheckDatabaseHasCollections`.
- `internal/arangoprobe/probe_test.go` — `httptest.Server` and `kubernetes/fake` tests for status codes, `{}` zero-value traps, oversized responses, decoy servers, collection filters, Secret errors, context cancellation, and session closure.
- `internal/arangoprobe/integration_test.go` — `//go:build integration` k3d test that exercises real `ForwardTunnelOpener` (`kube.Forward`) against an in-cluster HTTP pod behind a `Service` on port 8529.
- `internal/resticjob/types.go` — `Spec` (with optional `ExtraVolumes` and `ExtraVolumeMounts` for test fixtures), `LogReader`, `RunResult`, `ErrorKind`, `JobError`, Secret key constants, label constants, `GenerateRunID`, and `Spec` lenses.
- `internal/resticjob/job.go` — `PreflightSecret`, `SnapshotsArgs`, `LsArgs`, and `BuildJob` (`batchv1.Job` with `backoffLimit: 0`, `activeDeadlineSeconds`, `ttlSecondsAfterFinished: 60`, container `"restic"`, `GOOGLE_APPLICATION_CREDENTIALS`, and Secret volume items).
- `internal/resticjob/watch.go` — `KubeLogReader`, `ExecuteJob`, and `RunAndCollect` with joined `Pod` + `Job` `UntilWithSync` observers, pod-exit arbitration over `JobFailed`, and bounded logs. `ExecuteJob` runs UID-preconditioned best-effort client deletion, while server-side TTL deletes remaining objects.
- `internal/resticjob/parse.go` — `ValidateSnapshotPath`, `ParseSnapshotsJSON`, and `FilterSnapshotPaths` (for `restic 0.17.0` NDJSON).
- `internal/resticjob/resticjob_test.go` — `kubernetes/fake` tests for initial-list completed pods, phase transitions, `CreateContainerConfigError`, `ErrImagePull`, `watch.Deleted`, `401`/`403`, `JobFailed` arbitration, log errors, and UID-preconditioned cleanup.
- `internal/resticjob/integration_test.go` — `//go:build integration` k3d tests for real `restic/restic:0.17.0` execution on a mounted volume, concurrent run isolation, `CreateContainerConfigError` fast-fail, `ActiveDeadlineSeconds` deadline termination, and `TTLSecondsAfterFinished` cleanup.
- `cmd/cluster-ops/arangodb.go` — `arangodbDeps`, `arangodbCommandWith(deps)`, `arangodbCommand()`, and exit-code conversion (no production endpoint-override environment variable).
- `cmd/cluster-ops/arangodb_test.go` — CLI flag validation and `cli.ExitCoder` exit-code unit tests (`0`, `1`, `3`, `4`).
- `cmd/cluster-ops/arangodb_exec_test.go` — Subprocess test (`go test -c` helper entrypoint) that wires `arangodbCommandWith(testDeps)` into `&cli.App{}`. This test makes sure that `just` returns exit codes `0`, `1`, `3`, and `4`.

**Modify:**
- `cmd/cluster-ops/main.go` — Register `arangodbCommand()` in `app.Commands`.
- `just_modules/arangodb.justfile` — Add private `_cluster-ops` binary runner, delete `_pod-output` and `_arangosh-probe`, and rewrite `_database-exists`, `_database-has-collections`, `_restic-snapshots-json`, and `_restic-ls`.
- `scripts/test-arangodb-single-db-restore.sh` — Point `CLUSTER_OPS_BIN` at a fast shim for composite sequence and cleanup checks. Assert zero `kubectl run` lines across `just_modules/`.
- `Justfile` — Add opt-in `test-arangodb-go-integration` recipe outside `just check`.
- `docs/plans/go-migration/README.md` — Register this plan row.

---

## Task 1: Create `internal/arangoprobe` Types, Validation, Secret Reader, and `kube.Forward` Opener

**Files:**
- Create: `internal/arangoprobe/types.go`
- Create: `internal/arangoprobe/probe.go`
- Test: `internal/arangoprobe/probe_test.go`

**Interfaces:**
- Consumes: `kube.Clients`, `kube.Classify`, `kube.Forward`, and `kube.ForwardOpts` from `internal/kube/`.
- Produces:
  - Constants:
    - `ExitOK = 0`, `ExitError = 1`, `ExitAbsent = 3`, `ExitEmpty = 4`
    - `DefaultHTTPTimeout = 10 * time.Second`, `DefaultTunnelTimeout = 30 * time.Second`, `MaxHTTPBodyBytes = 4 << 20`
    - `DefaultService = "arangodb"`, `DefaultSecret = "arangodb-pass"`, `DefaultPasswordKey = "password"`, `DefaultUser = "root"`, `ArangoPort = 8529`
  - Types:
    - `type Presence int` (`DatabaseAbsent`, `DatabasePresent`)
    - `type ErrorKind int` (`KindInvalidInput`, `KindSecret`, `KindTunnel`, `KindHTTP`, `KindMalformedResponse`, `KindOversizedOutput`, `KindEmptyDatabase`)
    - `type ProbeError struct { Kind ErrorKind; HTTPStatus int; Database, Service string; Cause error }` (`Error() string`, `Unwrap() error`)
    - `type TunnelEndpoint struct { BaseURL string; Close func() IOE.IOEither[error, struct{}] }`
    - `type TunnelOpener func(ctx context.Context, clients kube.Clients, namespace, service string, remotePort int) IOE.IOEither[error, TunnelEndpoint]`
    - `type Config struct { Clients kube.Clients; Opener TunnelOpener; Namespace, Service, Database, SecretName, User, PasswordKey string; HTTPTimeout, TunnelTimeout time.Duration }`
  - Functions:
    - `ValidateDBName(name string) E.Either[error, string]`
    - `ReadRootPassword(ctx context.Context, cfg Config) IOE.IOEither[error, string]`
    - `ForwardTunnelOpener(dialTimeout time.Duration) TunnelOpener`
    - `ExitCodeForError(err error) int`

- [ ] **Step 1: Write the initial red tests in `internal/arangoprobe/probe_test.go`**

Do a test of `ValidateDBName`, `ReadRootPassword`, and `ExitCodeForError`:
- Valid names: `"content"`, `"_system"`, `"cgm_ddb"`, and `"a-1"`.
- Invalid names: `""`, `"1bad"`, `"bad/name"`, `"bad?x=1"`, and a 65-character string (`KindInvalidInput`).
- Secret reader with `fake.NewClientset`: valid `"password"` returns the string. A missing Secret, missing key, or empty value returns `KindSecret` (with `kube.Classify` reason for missing Secret).
- `ExitCodeForError`: returns `4` only for `KindEmptyDatabase`, and `1` for every other `ErrorKind` or plain error.

- [ ] **Step 2: Run the tests to make sure that they fail**

Run: `go test ./internal/arangoprobe/... -v`
Expected: FAIL because package `internal/arangoprobe` does not exist yet.

- [ ] **Step 3: Implement `types.go`, `ValidateDBName`, `ReadRootPassword`, and `ForwardTunnelOpener`**

Use `kube.Forward(sessionCtx, clients, opts)` (`LocalPort: 0`, `PersistentReconnect: false`), not `kube.OpenServiceTunnel` (which takes no `context.Context`). Create `sessionCtx, cancelSession := context.WithCancel(ctx)` and arm `dialTimer := time.AfterFunc(dialTimeout, cancelSession)` before `kube.Forward` starts. Call `dialTimer.Stop()` once `kube.Forward` returns a ready `*kube.Session`. As a result, `sessionCtx` stays open for the HTTP request. `TunnelEndpoint.Close` calls `session.Close()` and `cancelSession()`. Define `L.MakeLens` accessors for all `Config` and `kube.ForwardOpts` fields.

- [ ] **Step 4: Run linter and unit tests**

Run: `golangci-lint fmt && golangci-lint run ./internal/arangoprobe/... && go test -race ./internal/arangoprobe/...`
Expected: PASS with 0 issues.

- [ ] **Step 5: Commit**

```bash
git add internal/arangoprobe/types.go internal/arangoprobe/probe.go internal/arangoprobe/probe_test.go
git commit -m "feat(arangoprobe): add probe types, db validation, secret reader, and forward opener"
```

---

## Task 2: Implement Bounded HTTP `CheckDatabaseExists` and `CheckDatabaseHasCollections`

**Files:**
- Modify: `internal/arangoprobe/probe.go`
- Modify: `internal/arangoprobe/probe_test.go`

**Interfaces:**
- Consumes: `Config`, `TunnelOpener`, `ValidateDBName`, `ReadRootPassword`, and `ProbeError` from Task 1.
- Produces:
  - `CheckDatabaseExists(ctx context.Context, cfg Config) IOE.IOEither[error, Presence]`
  - `CheckDatabaseHasCollections(ctx context.Context, cfg Config) IOE.IOEither[error, int]`

- [ ] **Step 1: Add initial red HTTP tests in `internal/arangoprobe/probe_test.go`**

Use `httptest.NewServer` and a test `TunnelOpener` that records `Close` calls:
- `CheckDatabaseExists`:
  1. `200` `{"error":false,"code":200,"result":["_system","content"]}` for `"content"` -> `Right(DatabasePresent)`, examines `BasicAuth` header (`root` + Secret password), and closes session once.
  2. `200` `{"error":false,"code":200,"result":["_system","order"]}` for `"content"` -> `Right(DatabaseAbsent)`.
  3. `200` `{}`, `200` HTML, `200` `{"error":false,"code":200,"result":["other"]}` (missing `"_system"`), or `404` HTML -> `Left` (`KindMalformedResponse` or `KindHTTP`, `ExitCodeForError == 1`).
  4. `401` or `403` -> `Left` (`KindHTTP`, `ExitCodeForError == 1`).
  5. Body larger than `MaxHTTPBodyBytes` (`4 MiB + 1`) -> `Left` (`KindOversizedOutput`).
- `CheckDatabaseHasCollections`:
  1. `GET /_db/content/_api/collection?excludeSystem=true` with `serialized_json` (`isSystem:false`) and `_analyzers` (`isSystem:true`) -> `Right(1)`.
  2. System-only collections or `[]` -> `Left` (`KindEmptyDatabase`, `ExitCodeForError == 4`).
  3. `200` `{}` (missing `"result"` field) -> `Left` (`KindMalformedResponse`, `ExitCodeForError == 1`, not `4`).
  4. `404` `{"error":true,"errorNum":1228,"code":404}` -> `Left` (`KindHTTP`, `ExitCodeForError == 1`).
  5. Canceled `ctx` stops the in-flight HTTP request and runs `Close`.

- [ ] **Step 2: Run the tests to make sure that they fail**

Run: `go test ./internal/arangoprobe/... -v`
Expected: FAIL with undefined `CheckDatabaseExists` and `CheckDatabaseHasCollections`.

- [ ] **Step 3: Implement `CheckDatabaseExists` and `CheckDatabaseHasCollections`**

Implementation requirements:
- Derive `reqCtx` from `ctx` with `cfg.HTTPTimeout` (`DefaultHTTPTimeout` when zero). Build requests with `http.NewRequestWithContext(reqCtx, http.MethodGet, url, nil)`, or use `github.com/IBM/fp-go/v2/ioeither/http` with a context-bound request builder. Set `BasicAuth` (`cfg.User`, `pass`) and `Accept: application/json`.
- Always `defer resp.Body.Close()`. Read with `io.LimitReader(resp.Body, MaxHTTPBodyBytes+1)` and return `KindOversizedOutput` when `len(body) > MaxHTTPBodyBytes`.
- Decode into structs with pointer fields (`Error *bool`, `Result *[]string` / `Result *[]collectionEntry`). As a result, missing keys fail with `KindMalformedResponse`.
- Wrap the session lifecycle with `IOE.WithResource`. This makes sure that `Close` executes on both `Right` and `Left`.

- [ ] **Step 4: Run all gates on `internal/arangoprobe`**

Run: `golangci-lint fmt && golangci-lint run ./internal/arangoprobe/... && go test -race ./internal/arangoprobe/... && gopls check -severity=hint internal/arangoprobe/*.go`
Expected: PASS with 0 diagnostics.

- [ ] **Step 5: Commit**

```bash
git add internal/arangoprobe/probe.go internal/arangoprobe/probe_test.go
git commit -m "feat(arangoprobe): implement bounded HTTP database and collection probes"
```

---

## Task 3: Create `internal/resticjob` Types, Job Builder, Secret Preflight, and NDJSON Parsers

**Files:**
- Create: `internal/resticjob/types.go`
- Create: `internal/resticjob/job.go`
- Create: `internal/resticjob/parse.go`
- Test: `internal/resticjob/resticjob_test.go`

**Interfaces:**
- Consumes: `kube.Clients`, `corev1`, `batchv1`, and `metav1`.
- Produces:
  - Constants:
    - `DefaultImage = "restic/restic:0.17.0"`, `ContainerName = "restic"`
    - `DefaultJobTimeout = 300 * time.Second`, `DefaultLogTimeout = 15 * time.Second`, `DefaultCleanupTimeout = 10 * time.Second`, `DefaultTTLSeconds = int32(60)`, `MaxLogBytes = 16 << 20`
    - `KeyResticPass = "resticPass"`, `KeyGCSProject = "gcsProject"`, `KeyGCSCredentials = "gcsCredentials"`
    - `CredsVolumeName = "gcs-credentials"`, `CredsMountDir = "/var/secret"`, `CredsMountFile = "/var/secret/gcs-credentials"`
    - `LabelManagedBy = "app.kubernetes.io/managed-by"`, `LabelManagedByValue = "cluster-ops"`, `LabelComponent = "app.kubernetes.io/component"`, `LabelComponentValue = "restic-probe"`, `LabelRunID = "cluster-ops.dictybase.org/run-id"`
  - Types:
    - `type ErrorKind int` (`KindInvalidInput`, `KindSecret`, `KindAuth`, `KindPodConfig`, `KindImagePull`, `KindPodDeleted`, `KindJobFailed`, `KindNonZeroExit`, `KindLogRead`, `KindOversizedOutput`, `KindMalformedOutput`, `KindPathNotFound`, `KindTimeout`)
    - `type JobError struct { Kind ErrorKind; JobName, PodName, Reason, Logs, CleanupWarning string; ExitCode int; Cause error }` (`Error() string`, `Unwrap() error`)
    - `type Spec struct { Namespace, SecretName, Image, RunID string; Command, Args []string; ExtraVolumes []corev1.Volume; ExtraVolumeMounts []corev1.VolumeMount; Timeout time.Duration; TTLSeconds int32 }`
  - Functions:
    - `GenerateRunID(prefix string) E.Either[error, string]` (`<prefix>-<unixSec>-<8hex>`, DNS-1123 <= 63 chars)
    - `SnapshotsArgs(bucket string) []string` (`[]string{"-r", "gs:" + bucket + ":/", "--no-lock", "snapshots", "--json"}`)
    - `LsArgs(bucket, snapshot, targetPath string) []string` (`[]string{"-r", "gs:" + bucket + ":/", "--no-lock", "ls", "--json", snapshot, targetPath}`)
    - `PreflightSecret(ctx context.Context, clients kube.Clients, ns, secretName string) IOE.IOEither[error, struct{}]`
    - `BuildJob(spec Spec) *batchv1.Job`
    - `ValidateSnapshotPath(p string) E.Either[error, string]`
    - `ParseSnapshotsJSON(raw []byte) E.Either[error, []byte]`
    - `FilterSnapshotPaths(raw []byte, targetPath string) E.Either[error, []string]`

- [ ] **Step 1: Write initial red tests in `internal/resticjob/resticjob_test.go`**

Cover these exact cases:
- `GenerateRunID("restic-ls")`: produces two distinct DNS-1123 names when called twice in the same microsecond.
- `PreflightSecret`: passes when `resticPass`, `gcsProject`, and `gcsCredentials` are present and non-empty. Fails with `KindSecret` and reports all missing or empty keys.
- `BuildJob`:
  - Sets `Name = spec.RunID`, `BackoffLimit = 0`, `TTLSecondsAfterFinished = 60` (or `spec.TTLSeconds` when positive), `ActiveDeadlineSeconds = int64(spec.Timeout.Seconds())`, and `RestartPolicy = RestartPolicyNever`.
  - Sets container `Name = "restic"`, `Image = spec.Image`, `Command = spec.Command` (empty in production, custom in fixture tests), and `Args = spec.Args`.
  - Sets `Env` to `RESTIC_PASSWORD` (`secretKeyRef`: `<secretName>/resticPass`), `GOOGLE_PROJECT_ID` (`secretKeyRef`: `<secretName>/gcsProject`), and literal `GOOGLE_APPLICATION_CREDENTIALS=/var/secret/gcs-credentials`.
  - Sets `Volumes` to the `gcs-credentials` Secret volume (`Items: [{Key: "gcsCredentials", Path: "gcs-credentials"}]`) plus `spec.ExtraVolumes`.
  - Sets `VolumeMounts` to `{Name: "gcs-credentials", MountPath: "/var/secret", ReadOnly: true}` plus `spec.ExtraVolumeMounts` (empty in production, set in local integration fixtures).
  - Sets `app.kubernetes.io/managed-by=cluster-ops`, `app.kubernetes.io/component=restic-probe`, and `cluster-ops.dictybase.org/run-id=<RunID>` on both `Job.Labels` and `PodTemplateSpec.Labels`.
- `ValidateSnapshotPath`: accepts `"/arangodump/content"`, removes a final `"/"` to `"/arangodump/content"`, and rejects `""`, `"/"`, `"relative/path"`, and `"/bad$chars"`.
- `ParseSnapshotsJSON`: accepts `[]` and a valid `restic 0.17.0` snapshots array, and rejects empty bytes, `{}` object, and truncated JSON (`KindMalformedOutput`).
- `FilterSnapshotPaths` (with exact `restic 0.17.0` NDJSON lines):
  1. Snapshot header + `/arangodump/content` + `/arangodump/content/ENCRYPTION` + `/arangodump/content_extra` -> `Right([]string{"/arangodump/content", "/arangodump/content/ENCRYPTION"})`.
  2. Snapshot header alone (`restic 0.17.0` missing-path behavior) -> `Left` (`KindPathNotFound`).
  3. Node lines without a `"struct_type":"snapshot"` header, or a truncated final JSON line -> `Left` (`KindMalformedOutput`).

- [ ] **Step 2: Run the tests to make sure that they fail**

Run: `go test ./internal/resticjob/... -v`
Expected: FAIL because package `internal/resticjob` does not exist yet.

- [ ] **Step 3: Implement `types.go`, `job.go`, and `parse.go`**

Use `crypto/rand` (4 bytes -> 8 hex chars) in `GenerateRunID`. Set `scanner.Buffer(make([]byte, 0, 64*1024), 1024*1024)` in `FilterSnapshotPaths`. Examine `scanner.Err()` after the loop. Thus oversized lines fail with `KindMalformedOutput`. Define `L.MakeLens` accessors for `Spec`.

- [ ] **Step 4: Run linter and unit tests**

Run: `golangci-lint fmt && golangci-lint run ./internal/resticjob/... && go test -race ./internal/resticjob/...`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add internal/resticjob/types.go internal/resticjob/job.go internal/resticjob/parse.go internal/resticjob/resticjob_test.go
git commit -m "feat(resticjob): add typed batch Job builder, secret preflight, and restic 0.17 parsers"
```

---

## Task 4: Implement `ExecuteJob` Parallel Watchers, Outcome Separation, and Best-Effort Cleanup

**Files:**
- Create: `internal/resticjob/watch.go`
- Modify: `internal/resticjob/resticjob_test.go`

**Interfaces:**
- Consumes: `Spec`, `BuildJob`, `PreflightSecret`, `JobError`, and constants from Task 3, plus `watchtools.UntilWithSync` from `k8s.io/client-go/tools/watch`.
- Produces:
  - `type LogReader func(ctx context.Context, namespace, podName, containerName string) ([]byte, error)`
  - `KubeLogReader(clients kube.Clients) LogReader`
  - `type RunResult struct { Stdout []byte; ExitCode int; CleanupWarning string }`
  - `ExecuteJob(ctx context.Context, clients kube.Clients, readLogs LogReader, spec Spec) IOE.IOEither[error, RunResult]`: creates `Job`, watches `Job` and `Pod`, reads logs, and runs best-effort client deletion. Server-side TTL deletes remaining objects. `ExecuteJob` skips `PreflightSecret`. As a result, tests can trigger `CreateContainerConfigError`.
  - `RunAndCollect(ctx context.Context, clients kube.Clients, readLogs LogReader, spec Spec) IOE.IOEither[error, RunResult]` (`PreflightSecret` composed before `ExecuteJob`)

- [ ] **Step 1: Add initial red watcher tests in `internal/resticjob/resticjob_test.go`**

Use `fake.NewClientset()` reactors and an injected `LogReader`:
1. **Pod `Succeeded` on initial `List`:** `ExecuteJob` finds the completed pod in initial sync and reads `Stdout`. It then deletes the `Job` and returns `Right`.
2. **Pod transitions `Pending` -> `Running` -> `Succeeded`:** returns `Stdout` and deletes the `Job` with `DeletePropagationBackground`.
3. **UID ownership filter:** The observer ignores a foreign pod in the same namespace. That pod has `job-name=<runID>` and a different controller `UID`.
4. **Immediate config failure at `RestartCount == 0`:** `Waiting.Reason = "CreateContainerConfigError"` returns `Left` (`KindPodConfig`) in under 1 second and deletes the `Job`.
5. **Image pull classification:** `ErrImagePull` followed by `Succeeded` returns `Right`. `ImagePullBackOff` or `InvalidImageName` stops immediately with `KindImagePull`.
6. **Unexpected pod deletion (`watch.Deleted`):** The cluster removes or deletes the Pod before `Succeeded` or `Failed`. `ExecuteJob` returns `Left` (`KindPodDeleted`) immediately.
7. **List/watch `401`/`403` and transient disconnect:** `apierrors.NewForbidden` on either watch cancels `watchCtx` and returns `Left` (`KindAuth`) immediately. A closed watch channel without an auth error reconnects and completes when `Succeeded` arrives.
8. **Job failure and terminated-pod arbitration:**
   - Zero pods exist and `Job` reports `JobFailed` (`Reason: "QuotaExceeded"`). `ExecuteJob` cancels the `Pod` watch, joins both goroutines, and returns `Left` (`KindJobFailed` with `"QuotaExceeded"`).
   - The controlled pod has `Terminated.ExitCode = 3` when `JobFailed` arrives. Arbitration keeps `Terminated.ExitCode` (`3`) and logs (`KindNonZeroExit`), not a generic `JobFailed` error.
9. **Outcome separation:**
   - `PodFailed` (`ExitCode: 3`) + `LogReader` returns `"Fatal: wrong password"` -> `Left` (`KindNonZeroExit`, `ExitCode == 3`, `Logs` preserved).
   - `PodFailed` (`ExitCode: 3`) + `LogReader` fails -> `Left` (`KindNonZeroExit`, `ExitCode == 3` preserved, `Cause` notes log error).
   - `PodSucceeded` (`ExitCode: 0`) + `LogReader` fails -> `Left` (`KindLogRead`, `ExitCode == 0`, not empty `Right` stdout).
   - `PodSucceeded` (`ExitCode: 0`) + `LogReader` returns `MaxLogBytes + 1` bytes -> `Left` (`KindOversizedOutput`).
   - `Jobs.Delete` fails after `PodSucceeded` -> `Right` keeps `Stdout` and sets `RunResult.CleanupWarning`. `Jobs.Delete` fails after `PodFailed` -> `Left` keeps `JobError.Kind` and `ExitCode` and sets `JobError.CleanupWarning`.
10. **Canceled parent context:** Cancel `ctx` while the Pod is `Running`. `ExecuteJob` returns the context error and calls `Jobs(ns).Delete` on a fresh background context.

- [ ] **Step 2: Run the tests to make sure that they fail**

Run: `go test ./internal/resticjob/... -v`
Expected: FAIL with undefined `ExecuteJob`, `RunAndCollect`, and `KubeLogReader`.

- [ ] **Step 3: Implement `internal/resticjob/watch.go`**

Implementation requirements:
- `ExecuteJob` creates `createdJob` with `BatchV1().Jobs(spec.Namespace).Create`, then derives `watchCtx, cancelWatch := context.WithTimeout(ctx, spec.Timeout)` (`defer cancelWatch()`).
- Start two coordinated `watchtools.UntilWithSync` observers under `watchCtx` and join both with `sync.WaitGroup` before `ExecuteJob` returns on any path:
  1. **Pod observer** on `Pods(spec.Namespace)` (`LabelSelector: "job-name=" + createdJob.Name`): `metav1.IsControlledBy(pod, createdJob)` must be true when `createdJob.UID != ""`. It stops on `PodSucceeded`, `PodFailed`, terminal `Waiting.Reason` (`CreateContainerConfigError`, `CreateContainerError`, `InvalidImageName`, `RunContainerError`, `ImagePullBackOff`, `ErrImageNeverPull`), or `watch.Deleted`, and cancels `watchCtx`.
  2. **Job observer** on `Jobs(spec.Namespace)` (`FieldSelector: "metadata.name=" + createdJob.Name`): `job.UID == createdJob.UID` must be true when non-empty. It cancels `watchCtx` when `batchv1.JobFailed` (`Status == ConditionTrue`) or `watch.Deleted` arrives.
- **Arbitration after `wg.Wait()`:** If the `Pod` observer captured a terminal pod outcome, use it. If `JobFailed` canceled `watchCtx` first, do one `Pods(spec.Namespace).List` filtered by `metav1.IsControlledBy(pod, createdJob)`. This check keeps the `ExitCode` and logs of a terminated container and overrides `KindJobFailed`.
- Wrap `ListFunc` and `WatchFunc` on both `cache.ListWatch` structs. Classify errors with `kube.Classify(err)` and cancel `watchCtx` with `KindAuth` on `ReasonUnauthorized` or `ReasonForbidden`. Let `Reflector` retry transient transport disconnects until `watchCtx` expires.
- In `KubeLogReader`, stream `Pods(ns).GetLogs(pod, &corev1.PodLogOptions{Container: ContainerName}).Stream(logCtx)` under `DefaultLogTimeout` (`15s`) through `io.LimitReader(stream, MaxLogBytes+1)`. Return `KindOversizedOutput` when `len(buf) > MaxLogBytes`.
- Run best-effort `Jobs(ns).Delete` on `context.WithTimeout(context.Background(), DefaultCleanupTimeout)` with `metav1.DeletePropagationBackground` and `Preconditions: &metav1.Preconditions{UID: &createdJob.UID}` (when `createdJob.UID != ""`). Attach any non-`NotFound` error string to `RunResult.CleanupWarning` or `JobError.CleanupWarning`. Server-side `ttlSecondsAfterFinished` gives secondary cleanup.

- [ ] **Step 4: Run all gates on `internal/resticjob`**

Run: `golangci-lint fmt && golangci-lint run ./internal/resticjob/... && go test -race ./internal/resticjob/... && gopls check -severity=hint internal/resticjob/*.go`
Expected: PASS with 0 issues.

- [ ] **Step 5: Commit**

```bash
git add internal/resticjob/watch.go internal/resticjob/resticjob_test.go
git commit -m "feat(resticjob): implement parallel Job and Pod watchers with bounded logs"
```

---

## Task 5: Wire `cluster-ops arangodb` Subcommands and Real-Binary Exit-Code Tests

**Files:**
- Create: `cmd/cluster-ops/arangodb.go`
- Create: `cmd/cluster-ops/arangodb_test.go`
- Create: `cmd/cluster-ops/arangodb_exec_test.go`
- Modify: `cmd/cluster-ops/main.go`

**Interfaces:**
- Consumes: `internal/arangoprobe`, `internal/resticjob`, `kubeFlags()`, `signalContext()`, and `newClientsIOE(c)`.
- Produces:
  - `type arangodbDeps struct { newClients func(*cli.Context) IOE.IOEither[error, kube.Clients]; openTunnel arangoprobe.TunnelOpener; readLogs resticjob.LogReader; stdout, stderr io.Writer }`
  - `arangodbCommandWith(deps arangodbDeps) *cli.Command` and `arangodbCommand() *cli.Command`: production `arangodbCommand()` wires `ForwardTunnelOpener(arangoprobe.DefaultTunnelTimeout)` with no environment-variable override. It reads root credentials into local process memory from the Kubernetes Secret and sends them only over the loopback port-forward socket.
  - Subcommands under `cluster-ops arangodb`:
    1. `db-exists --namespace <ns> [--server arangodb] --database <db> [--secret arangodb-pass]` -> stdout `Database '<db>' exists on <server>.` (exit `0`), stdout `Database '<db>' does not exist on <server>.` (exit `3`), or stderr error (exit `1`).
    2. `db-has-collections --namespace <ns> [--server arangodb] --database <db> [--secret arangodb-pass]` -> stdout `Verified: database '<db>' exists on <server> with <N> non-system collection(s).` (exit `0`), stderr empty-database error (exit `4`), or stderr error (exit `1`).
    3. `restic-snapshots --namespace <ns> --bucket <bucket> [--secret dictycr] [--image restic/restic:0.17.0] [--timeout 300]` -> validated JSON array on stdout (exit `0`), `CleanupWarning` on stderr when non-empty, or stderr error (exit `1`).
    4. `restic-ls --namespace <ns> --bucket <bucket> --secret <secret> --snapshot <id|latest> --path </arangodump/db> [--image restic/restic:0.17.0] [--timeout 300]` -> matched paths on stdout (exit `0`), `CleanupWarning` on stderr, or `list-snapshots-in-cluster` remedy on `KindPathNotFound` (exit `1`).

- [ ] **Step 1: Write initial red CLI unit and subprocess tests in `arangodb_test.go` and `arangodb_exec_test.go`**

1. In `arangodb_test.go`, use `arangodbCommandWith(fakeDeps)`. Do a test of flag validation, stderr `CleanupWarning` output, and `cli.ExitCoder` codes (`0`, `1`, `3`, `4`).
2. In `arangodb_exec_test.go` (standard Go test-binary helper pattern, no production test hooks):
   - Add `TestCliSubprocessHelper(t *testing.T)`: when `os.Getenv("GO_WANT_ARANGODB_HELPER") != "1"`, call `t.SkipNow()`. Otherwise extract CLI arguments after `--` from `os.Args` and prepend `"cluster-ops"` as `argv[0]`. Build `arangodbDeps` with `fake.NewClientset` (Secret `arangodb-pass`) and a test `TunnelOpener` for `os.Getenv("TEST_ARANGO_URL")`. Run `(&cli.App{Name: "cluster-ops", Commands: []*cli.Command{arangodbCommandWith(deps)}}).Run(helperArgs)` with the default `urfave/cli` exit handler. Call `os.Exit(0)` when `Run` returns `nil`.
   - Compile the test binary once with `exec.Command("go", "test", "-c", "-o", testBin, ".")`. Write a 3-line wrapper script `$tmp/cluster-ops` that runs `exec env GO_WANT_ARANGODB_HELPER=1 TEST_ARANGO_URL="<arangoSrv.URL>" "$testBin" -test.run=^TestCliSubprocessHelper$ -- "$@"`.
   - Start `arangoSrv := httptest.NewServer(...)` for `/_db/_system/_api/database` and `/_db/<db>/_api/collection`. Run `$tmp/cluster-ops` across four cases. Assert `err == nil` (exit `0`) for present and non-empty cases. Assert `exec.ExitError.ExitCode()` equals `3` (missing), `4` (empty), and `1` (401 auth failure).

- [ ] **Step 2: Run the tests to make sure that they fail**

Run: `go test ./cmd/cluster-ops/... -run TestArangoDB -v`
Expected: FAIL because `arangodbCommand` does not exist yet.

- [ ] **Step 3: Implement `cmd/cluster-ops/arangodb.go` and register `arangodbCommand()` in `cmd/cluster-ops/main.go`**

For `DatabaseAbsent`, write `Database '<db>' does not exist on <server>.\n` to `deps.stdout` and return `cli.Exit("", arangoprobe.ExitAbsent)` (`3`). Whenever `RunResult.CleanupWarning` or `JobError.CleanupWarning` is non-empty, write `Warning: <msg>\n` to `deps.stderr` and keep stdout and exit code unchanged.

- [ ] **Step 4: Run linter, build, unit + subprocess tests, and `gopls`**

Run: `golangci-lint fmt && golangci-lint run ./... && go test -race ./cmd/cluster-ops/... && go build -o bin/cluster-ops ./cmd/cluster-ops && gopls check -severity=hint cmd/cluster-ops/*.go`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add cmd/cluster-ops/arangodb.go cmd/cluster-ops/arangodb_test.go cmd/cluster-ops/arangodb_exec_test.go cmd/cluster-ops/main.go
git commit -m "feat(cli): add cluster-ops arangodb subcommands with subprocess exit-code tests"
```

---

## Task 6: Rewire `just_modules/arangodb.justfile` and Add Contract and k3d Integration Tests

**Files:**
- Modify: `just_modules/arangodb.justfile`
- Modify: `scripts/test-arangodb-single-db-restore.sh`
- Modify: `cmd/cluster-ops/arangodb_exec_test.go`
- Create: `internal/arangoprobe/integration_test.go`
- Create: `internal/resticjob/integration_test.go`
- Modify: `Justfile`
- Modify: `docs/plans/go-migration/README.md`

**Interfaces:**
- Consumes: `./bin/cluster-ops arangodb` subcommands from Task 5.
- Produces:
  - Private helper `_cluster-ops *args:` in `just_modules/arangodb.justfile`: when `${CLUSTER_OPS_BIN:-}` is unset, runs `go build -o ./bin/cluster-ops ./cmd/cluster-ops` and sets `CLUSTER_OPS_BIN=./bin/cluster-ops`, then runs `exec "$CLUSTER_OPS_BIN" "$@"`.
  - `_database-exists namespace server database stack:` -> runs `_require-stack` for caller compatibility, then `exec just arangodb _cluster-ops arangodb db-exists --namespace {{ quote(namespace) }} --server {{ quote(server) }} --database {{ quote(database) }}`.
  - `_database-has-collections namespace server database stack:` -> runs `_require-stack`, then `exec just arangodb _cluster-ops arangodb db-has-collections --namespace {{ quote(namespace) }} --server {{ quote(server) }} --database {{ quote(database) }}`.
  - `_restic-snapshots-json namespace bucket secret image="restic/restic:0.17.0":` -> `exec just arangodb _cluster-ops arangodb restic-snapshots --namespace {{ quote(namespace) }} --bucket {{ quote(bucket) }} --secret {{ quote(secret) }} --image {{ quote(image) }}`.
  - `_restic-ls namespace bucket secret snapshot path image="restic/restic:0.17.0":` -> `exec just arangodb _cluster-ops arangodb restic-ls --namespace {{ quote(namespace) }} --bucket {{ quote(bucket) }} --secret {{ quote(secret) }} --snapshot {{ quote(snapshot) }} --path {{ quote(path) }} --image {{ quote(image) }}`.
  - Deletion of `_pod-output` and `_arangosh-probe`.

- [ ] **Step 1: Update `scripts/test-arangodb-single-db-restore.sh` and `cmd/cluster-ops/arangodb_exec_test.go` first**

1. In `cmd/cluster-ops/arangodb_exec_test.go`, invoke `just arangodb _database-exists` and `just arangodb _database-has-collections` with `CLUSTER_OPS_BIN="$tmp/cluster-ops"` and `PULUMI_STACK=dcr-kube1`. Assert that `just` exits `3` for a missing database and `4` for an empty database.
2. In `scripts/test-arangodb-single-db-restore.sh`, replace the `MOCK_KUBECTL` pod simulation with `CLUSTER_OPS_BIN="$MOCK_BIN/cluster-ops"`. That shim records `cluster-ops $*` in `$MOCK_CALLS` and returns exact exit codes (`0`, `3`, `4`, `1`) and stdout lines. Keep all 10 composite sequence and cleanup assertions. In section 11, assert that `grep -rn 'kubectl run' just_modules/` finds zero matches.

- [ ] **Step 2: Run the contract test to make sure that it fails before the `just_modules/arangodb.justfile` edit**

Run: `just test-arangodb-single-db-restore`
Expected: FAIL because `just_modules/arangodb.justfile` contains `kubectl run`, `_pod-output`, and `_arangosh-probe`.

- [ ] **Step 3: Rewrite `just_modules/arangodb.justfile`, create `internal/arangoprobe/integration_test.go` and `internal/resticjob/integration_test.go`, and update `Justfile` and `README.md`**

- Delete `_pod-output` and `_arangosh-probe`, add `_cluster-ops`, and rewire `_database-exists`, `_database-has-collections`, `_restic-snapshots-json`, and `_restic-ls` in `just_modules/arangodb.justfile`.
- Create `internal/arangoprobe/integration_test.go` (`//go:build integration`) in a disposable namespace (`t.Cleanup` deletes it) with `python:3.12-alpine` preloaded through `k3d image import`. Deploy a `python:3.12-alpine` pod (`python3 -c` inline `http.server` script), a `Service` on port 8529, and Secret `arangodb-pass`. Make the script examine `Authorization: Basic ...` and return HTTP `401` when credentials do not match. Return `{"error":false,"code":200,"result":["_system","content"]}` on `/_db/_system/_api/database`. Return `{"error":false,"code":200,"result":[{"name":"serialized_json","isSystem":false}]}` on `/_db/content/_api/collection?excludeSystem=true`. Make sure that `ForwardTunnelOpener(30*time.Second)`, `CheckDatabaseExists`, and `CheckDatabaseHasCollections` operate over real port-forward transport.
- Create `internal/resticjob/integration_test.go` (`//go:build integration`) in a disposable k3d namespace (`t.Cleanup` deletes it). Preload `busybox:1.36` and `restic/restic:0.17.0` with `k3d image import`:
  1. **Real `restic/restic:0.17.0` execution on a PVC:**
     - Create a `1Gi` `ReadWriteOnce` `PersistentVolumeClaim` (`restic-it-repo`). Create a Secret with `resticPass`, `gcsProject`, and dummy `gcsCredentials`.
     - Create one setup `Job` that mounts PVC `restic-it-repo` at `/repo` and an `emptyDir` volume at `/arangodump`. Add a `busybox:1.36` `initContainer` on `/arangodump` with `Command: ["sh", "-c"]` and `Args: ["mkdir -p /arangodump/mydb && touch /arangodump/mydb/ENCRYPTION"]`. Run the `restic/restic:0.17.0` container with `RESTIC_PASSWORD` from the Secret. Give it `Command: ["sh", "-c"]` and `Args: ["restic -r /repo init && restic -r /repo backup /arangodump/mydb"]`.
     - Call `ExecuteJob` twice with `Spec.Command` empty and `ExtraVolumes` / `ExtraVolumeMounts` that mount PVC `restic-it-repo` at `/repo`. Pass `Args` `["-r", "/repo", "--no-lock", "snapshots", "--json"]` and `["-r", "/repo", "--no-lock", "ls", "--json", "latest", "/arangodump/mydb"]`. Examine stdout with `ParseSnapshotsJSON` and `FilterSnapshotPaths`.
  2. **Concurrent run isolation:** Launch two `ExecuteJob` calls (`Spec.Image: "busybox:1.36"`, `Spec.Command: []string{"sh", "-c"}`) in parallel goroutines. Assert distinct `RunID` names, independent outputs, and cleanup of both `Job` objects.
  3. **Missing-Secret `CreateContainerConfigError` fast-fail:** Call `ExecuteJob` directly (without `PreflightSecret`) with `SecretName: "definitely-missing-secret"` and `Timeout: 120 * time.Second`. Assert `Left` with `KindPodConfig` in under 20 seconds and cleanup of the `Job`.
  4. **`ActiveDeadlineSeconds` termination and `TTLSecondsAfterFinished` cleanup:** Create `BuildJob` directly with no `Jobs.Delete` call. Set `Spec.Image: "busybox:1.36"`, `Spec.Command: []string{"sh", "-c"}`, `Spec.Args: []string{"sleep 60"}`, `Timeout: 3 * time.Second`, and `TTLSeconds: 2`. Poll until the `Job` records `JobFailed` (`Reason == "DeadlineExceeded"`), then poll again until the TTL controller deletes the `Job`.
- Add `test-arangodb-go-integration` to `Justfile` outside `just check`:
  ```just
  # Run real-cluster integration tests for internal/arangoprobe and internal/resticjob (requires active k3d cluster with python:3.12-alpine, busybox:1.36, and restic/restic:0.17.0 imported).
  test-arangodb-go-integration:
      go test -v -race -tags=integration -timeout=4m ./internal/arangoprobe/... ./internal/resticjob/...
  ```
- Update the row status in `docs/plans/go-migration/README.md` from `Proposed (implementation unverified)` once all gates pass.

- [ ] **Step 4: Run all gates**

Run:
```bash
golangci-lint fmt
golangci-lint run ./...
go test -race ./...
while IFS= read -r f; do
    case "$f" in vendor/*|*/vendor/*|.worktrees/*|worktrees/*) continue ;; esac
    if head -n 5 "$f" | grep -E '// Code generated .* DO NOT EDIT\.' >/dev/null; then
        continue
    fi
    out=$(gopls check -severity=hint "$f" 2>&1) || { printf '%s\n' "$out" >&2; exit 1; }
    if [[ -n "$out" ]]; then
        printf '%s\n' "$out" >&2
        exit 1
    fi
done < <(git ls-files '*.go')
just check
```
When a k3d cluster with `python:3.12-alpine`, `busybox:1.36`, and `restic/restic:0.17.0` imported is active, also run:
```bash
just test-arangodb-go-integration
```
Expected: Exit code `0` on every gate and zero `kubectl run` matches in `just_modules/`. `docs/plans/` is exempt from `scripts/docs-lint.sh`. Examine TOC anchors and STE rules on the plan explicitly.

- [ ] **Step 5: Commit**

```bash
git add just_modules/arangodb.justfile scripts/test-arangodb-single-db-restore.sh cmd/cluster-ops/arangodb_exec_test.go internal/arangoprobe/integration_test.go internal/resticjob/integration_test.go Justfile docs/plans/go-migration/README.md
git commit -m "refactor(arangodb): replace kubectl probe pods with compiled cluster-ops commands"
```

---

## Acceptance Criteria

- `rg 'kubectl run|_pod-output|_arangosh-probe' just_modules/` returns zero matches.
- `just arangodb _database-exists` returns exit `0` when present, `3` when missing, and `1` on errors. `arangodb_exec_test.go` makes sure that `just` and `./bin/cluster-ops` return these exit codes end-to-end.
- `just arangodb _database-has-collections` returns exit `0` when non-system collections exist, `4` when zero exist, and `1` on missing database or API failure. `arangodb_exec_test.go` makes sure that `just` and `./bin/cluster-ops` return these exit codes.
- Single-database `restore-database` and `import-database` work on both `arangodb-cluster` (`dcr-kube1`) and `arangodb-single` (`dcr-experiments`) stacks, with no `arangodb-cluster/Pulumi.<stack>.yaml` lookup.
- Every restic check runs as a `batch/v1` `Job` with `backoffLimit: 0`, `activeDeadlineSeconds`, and `ttlSecondsAfterFinished: 60`. Parallel `Job` and `Pod` observers fail fast on `CreateContainerConfigError` and `ImagePullBackOff` at `RestartCount == 0` and reject truncated logs. They run best-effort client deletion on a fresh context, while server-side TTL deletes remaining objects.
- `golangci-lint run ./...`, `go test -race ./...`, `gopls check -severity=hint` across all first-party `.go` files, and `just check` pass with zero errors.

## Rollback

Each task commits atomically:
- To revert the `just` cutover and retain the Go packages for diagnosis, `git revert` the Task 6 commit. That restores `_pod-output` and `_arangosh-probe` from commit `11513a9` and leaves Pulumi stack state and cluster resources untouched.
- The Kubernetes TTL controller removes any completed `restic-*` `Job` after `ttlSecondsAfterFinished: 60`. To remove one specific `Job` earlier, run `kubectl delete job <job-name> -n <ns>`. This keeps other active runs untouched.
