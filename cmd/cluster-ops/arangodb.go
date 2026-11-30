package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	E "github.com/IBM/fp-go/v2/either"
	F "github.com/IBM/fp-go/v2/function"
	IO "github.com/IBM/fp-go/v2/io"
	IOE "github.com/IBM/fp-go/v2/ioeither"
	L "github.com/IBM/fp-go/v2/optics/lens"
	O "github.com/IBM/fp-go/v2/option"
	P "github.com/IBM/fp-go/v2/predicate"
	"github.com/dictybase-docker/cluster-ops/internal/arangoprobe"
	"github.com/dictybase-docker/cluster-ops/internal/kube"
	"github.com/dictybase-docker/cluster-ops/internal/resticjob"
	"github.com/urfave/cli/v2"
)

const (
	flagServer   = "server"
	flagDatabase = "database"
	flagSecret   = "secret"
	flagImage    = "image"
	flagTimeout  = "timeout"
	flagSnapshot = "snapshot"
	flagPath     = "path"
)

// arangodbDeps are the effects the arangodb subcommands need. Production
// wires real clients, kube.Forward, and API-server logs; tests swap them.
type arangodbDeps struct {
	newClients func(*cli.Context) IOE.IOEither[error, kube.Clients]
	openTunnel arangoprobe.TunnelOpener
	readLogs   func(kube.Clients) resticjob.LogReader
	stdout     io.Writer
	stderr     io.Writer
}

// actionInput is the boundary record of one subcommand run.
type actionInput struct {
	ctx  context.Context
	cli  *cli.Context
	deps arangodbDeps
}

var (
	inputCtxLens = L.MakeLens(
		func(in actionInput) context.Context { return in.ctx },
		func(in actionInput, v context.Context) actionInput { in.ctx = v; return in },
	)
	inputCliLens = L.MakeLens(
		func(in actionInput) *cli.Context { return in.cli },
		func(in actionInput, v *cli.Context) actionInput { in.cli = v; return in },
	)
	inputDepsLens = L.MakeLens(
		func(in actionInput) arangodbDeps { return in.deps },
		func(in actionInput, v arangodbDeps) actionInput { in.deps = v; return in },
	)
)

func arangodbCommand() *cli.Command {
	return arangodbCommandWith(arangodbDeps{
		newClients: newClientsIOE,
		openTunnel: arangoprobe.ForwardTunnelOpener(arangoprobe.DefaultTunnelTimeout),
		readLogs:   resticjob.KubeLogReader,
		stdout:     os.Stdout,
		stderr:     os.Stderr,
	})
}

func arangoProbeFlags() []cli.Flag {
	return append(kubeFlags(),
		&cli.StringFlag{Name: flagNamespace, Aliases: []string{"n"}, Required: true, Usage: usageNamespace},
		&cli.StringFlag{Name: flagServer, Value: arangoprobe.DefaultService, Usage: "Coordinator Service name"},
		&cli.StringFlag{Name: flagDatabase, Aliases: []string{"d"}, Required: true, Usage: "Database name"},
		&cli.StringFlag{
			Name: flagSecret, Value: arangoprobe.DefaultSecret,
			Usage: "Secret holding the root password (key: password)",
		},
	)
}

func resticFlags(extra ...cli.Flag) []cli.Flag {
	return append(append(kubeFlags(),
		&cli.StringFlag{Name: flagNamespace, Aliases: []string{"n"}, Required: true, Usage: usageNamespace},
		&cli.StringFlag{Name: bucketFlag, Aliases: []string{"b"}, Required: true, Usage: "GCS restic bucket"},
		&cli.StringFlag{
			Name: flagSecret, Value: "dictycr",
			Usage: "Secret holding resticPass/gcsProject/gcsCredentials",
		},
		&cli.StringFlag{Name: flagImage, Value: resticjob.DefaultImage, Usage: "restic image reference"},
		&cli.IntFlag{Name: flagTimeout, Value: 300, Usage: "Seconds the restic Job may run"},
	), extra...)
}

// arangodbCommandWith builds the command tree over explicit dependencies.
// Exit codes: 0 ok, 1 error, 3 database absent, 4 database empty.
func arangodbCommandWith(deps arangodbDeps) *cli.Command {
	return &cli.Command{
		Name:  "arangodb",
		Usage: "Read-only ArangoDB and restic probes for the arangodb recipes",
		Subcommands: []*cli.Command{
			{
				Name:   "db-exists",
				Usage:  "Exit 0 when the database exists, 3 when it is absent, 1 on error",
				Flags:  arangoProbeFlags(),
				Action: F.Bind1st(dbExistsAction, deps),
			},
			{
				Name:   "db-has-collections",
				Usage:  "Exit 0 when the database holds a non-system collection, 4 when it holds none, 1 on error",
				Flags:  arangoProbeFlags(),
				Action: F.Bind1st(dbHasCollectionsAction, deps),
			},
			{
				Name:   "restic-snapshots",
				Usage:  "Print `restic snapshots --json` of a bucket, run as a Job in the namespace",
				Flags:  resticFlags(),
				Action: F.Bind1st(resticSnapshotsAction, deps),
			},
			{
				Name:  "restic-ls",
				Usage: "Print the snapshot entries at or below a path; fail when there are none",
				Flags: resticFlags(
					&cli.StringFlag{Name: flagSnapshot, Required: true, Usage: "Snapshot id, or latest"},
					&cli.StringFlag{Name: flagPath, Required: true, Usage: "Absolute path inside the snapshot"},
				),
				Action: F.Bind1st(resticLsAction, deps),
			},
		},
	}
}

func newActionInput(ctx context.Context, c *cli.Context, deps arangodbDeps) actionInput {
	return F.Pipe3(
		actionInput{},
		inputCtxLens.Set(ctx),
		inputCliLens.Set(c),
		inputDepsLens.Set(deps),
	)
}

func flagOf(in actionInput, name string) string { return inputCliLens.Get(in).String(name) }

func clientsOf(in actionInput) IOE.IOEither[error, kube.Clients] {
	return inputDepsLens.Get(in).newClients(inputCliLens.Get(in))
}

// printLine writes one line; a failed write to stdout or stderr is not
// actionable, so it is ignored.
func printLine(w io.Writer, format string, args ...any) {
	_, _ = fmt.Fprintf(w, format+"\n", args...)
}

func exitCoder(code int) error { return cli.Exit("", code) }

// exitWith maps 0 to success and any other code to a cli.ExitCoder.
func exitWith(code int) error {
	return F.Pipe2(code, O.FromPredicate(P.IsNonZero[int]()), O.Fold(F.Constant[error](nil), exitCoder))
}

// ---------- ArangoDB probes ----------

type presenceReport struct {
	format string
	code   int
}

var presenceReports = map[arangoprobe.Presence]presenceReport{
	arangoprobe.DatabasePresent: {"Database '%s' exists on %s.", arangoprobe.ExitOK},
	arangoprobe.DatabaseAbsent:  {"Database '%s' does not exist on %s.", arangoprobe.ExitAbsent},
}

func probeConfig(in actionInput, clients kube.Clients) arangoprobe.Config {
	return F.Pipe9(
		arangoprobe.Config{},
		arangoprobe.ConfigClientsLens.Set(clients),
		arangoprobe.ConfigOpenerLens.Set(inputDepsLens.Get(in).openTunnel),
		arangoprobe.ConfigNamespaceLens.Set(flagOf(in, flagNamespace)),
		arangoprobe.ConfigServiceLens.Set(flagOf(in, flagServer)),
		arangoprobe.ConfigDatabaseLens.Set(flagOf(in, flagDatabase)),
		arangoprobe.ConfigSecretNameLens.Set(flagOf(in, flagSecret)),
		arangoprobe.ConfigUserLens.Set(arangoprobe.DefaultUser),
		arangoprobe.ConfigPasswordKeyLens.Set(arangoprobe.DefaultPasswordKey),
		arangoprobe.ConfigHTTPTimeoutLens.Set(arangoprobe.DefaultHTTPTimeout),
	)
}

func probeConfigOf(in actionInput) IOE.IOEither[error, arangoprobe.Config] {
	return F.Pipe1(clientsOf(in), IOE.Map[error](F.Bind1st(probeConfig, in)))
}

func reportProbeError(in actionInput, err error) IO.IO[error] {
	return func() error {
		printLine(inputDepsLens.Get(in).stderr, "Error: %v", err)
		return exitWith(arangoprobe.ExitCodeForError(err))
	}
}

func reportPresence(in actionInput, presence arangoprobe.Presence) IO.IO[error] {
	return func() error {
		report := presenceReports[presence]
		printLine(inputDepsLens.Get(in).stdout, report.format, flagOf(in, flagDatabase), flagOf(in, flagServer))
		return exitWith(report.code)
	}
}

func reportCollections(in actionInput, count int) IO.IO[error] {
	return func() error {
		printLine(
			inputDepsLens.Get(in).stdout,
			"Verified: database '%s' exists on %s with %d non-system collection(s).",
			flagOf(in, flagDatabase), flagOf(in, flagServer), count,
		)
		return nil
	}
}

// dbExistsAction prints the presence line; exit 3 means "absent".
func dbExistsAction(deps arangodbDeps, c *cli.Context) error {
	ctx, stop := signalContext()
	defer stop()
	in := newActionInput(ctx, c, deps)
	return F.Pipe2(
		probeConfigOf(in),
		IOE.Chain(F.Bind1st(arangoprobe.CheckDatabaseExists, ctx)),
		IOE.Fold(F.Bind1st(reportProbeError, in), F.Bind1st(reportPresence, in)),
	)()
}

// dbHasCollectionsAction verifies a restored database; exit 4 means "empty".
func dbHasCollectionsAction(deps arangodbDeps, c *cli.Context) error {
	ctx, stop := signalContext()
	defer stop()
	in := newActionInput(ctx, c, deps)
	return F.Pipe2(
		probeConfigOf(in),
		IOE.Chain(F.Bind1st(arangoprobe.CheckDatabaseHasCollections, ctx)),
		IOE.Fold(F.Bind1st(reportProbeError, in), F.Bind1st(reportCollections, in)),
	)()
}

// ---------- restic Jobs ----------

func resticSpec(in actionInput, args []string, runID string) resticjob.Spec {
	return F.Pipe6(
		resticjob.Spec{},
		resticjob.SpecNamespaceLens.Set(flagOf(in, flagNamespace)),
		resticjob.SpecSecretNameLens.Set(flagOf(in, flagSecret)),
		resticjob.SpecImageLens.Set(flagOf(in, flagImage)),
		resticjob.SpecRunIDLens.Set(runID),
		resticjob.SpecArgsLens.Set(args),
		resticjob.SpecTimeoutLens.Set(time.Duration(inputCliLens.Get(in).Int(flagTimeout))*time.Second),
	)
}

func snapshotsSpec(in actionInput, runID string) resticjob.Spec {
	return resticSpec(in, resticjob.SnapshotsArgs(flagOf(in, bucketFlag)), runID)
}

func lsSpec(in actionInput, path, runID string) resticjob.Spec {
	return resticSpec(
		in,
		resticjob.LsArgs(flagOf(in, bucketFlag), flagOf(in, flagSnapshot), path),
		runID,
	)
}

func collectWith(in actionInput, spec resticjob.Spec, clients kube.Clients) IOE.IOEither[error, resticjob.RunResult] {
	return resticjob.RunAndCollect(inputCtxLens.Get(in), clients, inputDepsLens.Get(in).readLogs(clients), spec)
}

func runResticJob(in actionInput, spec resticjob.Spec) IOE.IOEither[error, resticjob.RunResult] {
	return F.Pipe1(clientsOf(in), IOE.Chain(F.Bind12of3(collectWith)(in, spec)))
}

func printWarning(in actionInput, warning string) {
	if warning != "" {
		printLine(inputDepsLens.Get(in).stderr, "Warning: %s", warning)
	}
}

// warnCleanup reports a failed best-effort Job deletion; stdout and the
// exit code stay unchanged.
func warnCleanup(in actionInput, res resticjob.RunResult) IO.IO[struct{}] {
	return IO.FromImpure(func() { printWarning(in, res.CleanupWarning) })
}

var asResticError = O.FromValidation(errors.AsType[*resticjob.JobError])

func resticKind(je *resticjob.JobError) resticjob.ErrorKind { return je.Kind }

func resticCleanupWarning(je *resticjob.JobError) string { return je.CleanupWarning }

var isPathNotFound = F.Flow3(
	asResticError,
	O.Map(resticKind),
	O.Fold(F.Constant(false), F.Pipe1(resticjob.KindPathNotFound, P.IsStrictEqual[resticjob.ErrorKind]())),
)

func reportResticError(in actionInput, err error) IO.IO[error] {
	return func() error {
		printWarning(in, F.Pipe3(err, asResticError, O.Map(resticCleanupWarning), O.GetOrElse(F.Constant(""))))
		printLine(inputDepsLens.Get(in).stderr, "Error: %v", err)
		return exitWith(arangoprobe.ExitError)
	}
}

// reportLsError adds the remedy for a snapshot that lacks the path.
func reportLsError(in actionInput, err error) IO.IO[error] {
	return func() error {
		if isPathNotFound(err) {
			stderr := inputDepsLens.Get(in).stderr
			printLine(stderr, "Error: snapshot '%s' in gs://%s contains no '%s'.",
				flagOf(in, flagSnapshot), flagOf(in, bucketFlag), flagOf(in, flagPath))
			printLine(stderr, "       Check the database name spelling, and pick a snapshot that holds it:")
			printLine(stderr, "       just arangodb list-snapshots-in-cluster --namespace %s --bucket %s --secret %s",
				flagOf(in, flagNamespace), flagOf(in, bucketFlag), flagOf(in, flagSecret))
		}
		return reportResticError(in, err)()
	}
}

func printStdout(in actionInput, out []byte) IO.IO[error] {
	return func() error {
		printLine(inputDepsLens.Get(in).stdout, "%s", out)
		return nil
	}
}

func printPaths(in actionInput, paths []string) IO.IO[error] {
	return printStdout(in, []byte(strings.Join(paths, "\n")))
}

func resultStdout(res resticjob.RunResult) []byte { return res.Stdout }

func filterLsOutput(path string, res resticjob.RunResult) E.Either[error, []string] {
	return resticjob.FilterSnapshotPaths(resultStdout(res), path)
}

// resticSnapshotsAction prints the validated `restic snapshots --json`
// array of the bucket.
func resticSnapshotsAction(deps arangodbDeps, c *cli.Context) error {
	ctx, stop := signalContext()
	defer stop()
	in := newActionInput(ctx, c, deps)
	return F.Pipe6(
		IOE.Of[error]("restic-snapshots"),
		IOE.ChainEitherK(resticjob.GenerateRunID),
		IOE.Map[error](F.Bind1st(snapshotsSpec, in)),
		IOE.Chain(F.Bind1st(runResticJob, in)),
		IOE.ChainFirstIOK[error](F.Bind1st(warnCleanup, in)),
		IOE.ChainEitherK(F.Flow2(resultStdout, resticjob.ParseSnapshotsJSON)),
		IOE.Fold(F.Bind1st(reportResticError, in), F.Bind1st(printStdout, in)),
	)()
}

func listSnapshotPath(in actionInput, path string) IOE.IOEither[error, []string] {
	return F.Pipe5(
		IOE.Of[error]("restic-ls"),
		IOE.ChainEitherK(resticjob.GenerateRunID),
		IOE.Map[error](F.Bind12of3(lsSpec)(in, path)),
		IOE.Chain(F.Bind1st(runResticJob, in)),
		IOE.ChainFirstIOK[error](F.Bind1st(warnCleanup, in)),
		IOE.ChainEitherK(F.Bind1st(filterLsOutput, path)),
	)
}

// resticLsAction validates the path before any Job exists, then prints
// the snapshot entries at or below it.
func resticLsAction(deps arangodbDeps, c *cli.Context) error {
	ctx, stop := signalContext()
	defer stop()
	in := newActionInput(ctx, c, deps)
	return F.Pipe3(
		IOE.Of[error](flagOf(in, flagPath)),
		IOE.ChainEitherK(resticjob.ValidateSnapshotPath),
		IOE.Chain(F.Bind1st(listSnapshotPath, in)),
		IOE.Fold(F.Bind1st(reportLsError, in), F.Bind1st(printPaths, in)),
	)()
}
