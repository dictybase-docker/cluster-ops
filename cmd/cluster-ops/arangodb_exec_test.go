package main

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"testing"

	A "github.com/IBM/fp-go/v2/array"
	IOE "github.com/IBM/fp-go/v2/ioeither"
	"github.com/dictybase-docker/cluster-ops/internal/kube"
	"github.com/dictybase-docker/cluster-ops/internal/resticjob"
	"github.com/stretchr/testify/require"
	"github.com/urfave/cli/v2"
)

// TestCliSubprocessHelper is not a test: the compiled test binary runs it as
// a stand-in for ./bin/cluster-ops. It wires the real arangodb command tree
// to a fake clientset and the TEST_ARANGO_URL server, and exits through the
// default urfave/cli exit handler, exactly like main().
func TestCliSubprocessHelper(t *testing.T) {
	if os.Getenv("GO_WANT_ARANGODB_HELPER") != "1" {
		t.SkipNow()
	}
	sep := slices.Index(os.Args, "--")
	helperArgs := append([]string{appName}, os.Args[sep+1:]...)
	cs := arangoClientset()
	deps := arangodbDeps{
		newClients: func(*cli.Context) IOE.IOEither[error, kube.Clients] {
			return IOE.Of[error](kube.Clients{Kube: cs})
		},
		openTunnel: urlOpener(os.Getenv("TEST_ARANGO_URL")),
		readLogs:   resticjob.KubeLogReader,
		stdout:     os.Stdout,
		stderr:     os.Stderr,
	}
	app := &cli.App{Name: appName, Commands: []*cli.Command{arangodbCommandWith(deps)}}
	if err := app.Run(helperArgs); err != nil {
		os.Exit(1)
	}
	os.Exit(0)
}

// helperBinary compiles this package's test binary and wraps it in a script
// named cluster-ops that runs only TestCliSubprocessHelper. The caller sets
// TEST_ARANGO_URL in the environment of each run.
func helperBinary(t *testing.T) string {
	t.Helper()
	if testing.Short() {
		t.Skip("compiles the test binary")
	}
	dir := t.TempDir()
	testBin := filepath.Join(dir, "cluster-ops.test")
	build := exec.Command("go", "test", "-c", "-o", testBin, ".")
	out, err := build.CombinedOutput()
	require.NoError(t, err, string(out))
	wrapper := filepath.Join(dir, appName)
	script := "#!/usr/bin/env bash\n" +
		"exec env GO_WANT_ARANGODB_HELPER=1 \"" + testBin +
		"\" -test.run='^TestCliSubprocessHelper$' -- \"$@\"\n"
	require.NoError(t, os.WriteFile(wrapper, []byte(script), 0o755)) //nolint:gosec // test helper script
	return wrapper
}

func exitCodeOf(err error) int {
	if exitErr, ok := errors.AsType[*exec.ExitError](err); ok {
		return exitErr.ExitCode()
	}
	if err != nil {
		return -1
	}
	return 0
}

func arangoServers(t *testing.T) (full, empty, unauthorized string) {
	t.Helper()
	fullSrv := httptest.NewServer(fakeArango(
		`{"error":false,"code":200,"result":["_system","content"]}`,
		`{"error":false,"code":200,"result":[{"name":"serialized_json","isSystem":false}]}`,
	))
	t.Cleanup(fullSrv.Close)
	emptySrv := httptest.NewServer(fakeArango("", `{"error":false,"code":200,"result":[]}`))
	t.Cleanup(emptySrv.Close)
	authSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
	}))
	t.Cleanup(authSrv.Close)
	return fullSrv.URL, emptySrv.URL, authSrv.URL
}

type exitCase struct {
	name string
	url  string
	args []string
	want int
}

func exitCases(full, empty, unauthorized string) []exitCase {
	exists := []string{subDBExists, argNamespace, testArangoNS, argDatabase}
	has := []string{subDBHasCollections, argNamespace, testArangoNS, argDatabase}
	return []exitCase{
		{"present", full, append(exists, dbContent), 0},
		{"missing", full, append(exists, "order"), 3},
		{"non-empty", full, append(has, dbContent), 0},
		{"empty", empty, append(has, dbContent), 4},
		{"401 auth failure", unauthorized, append(exists, dbContent), 1},
	}
}

// justCases run the private recipes, which must pass the binary's exit
// code through unchanged.
func justCases(full, empty string) []exitCase {
	target := []string{argNamespace, testArangoNS, "--server", cmdArangoDB, "--stack", "dcr-kube1", argDatabase}
	return []exitCase{
		{"just present", full, A.ArrayConcatAll([]string{"_database-exists"}, target, []string{dbContent}), 0},
		{"just missing", full, A.ArrayConcatAll([]string{"_database-exists"}, target, []string{"order"}), 3},
		{"just empty", empty, A.ArrayConcatAll([]string{"_database-has-collections"}, target, []string{dbContent}), 4},
	}
}

func TestArangoDBBinaryExitCodes(t *testing.T) {
	bin := helperBinary(t)
	full, empty, unauthorized := arangoServers(t)
	for _, tc := range exitCases(full, empty, unauthorized) {
		cmd := exec.Command(bin, append([]string{cmdArangoDB}, tc.args...)...)
		cmd.Env = append(os.Environ(), "TEST_ARANGO_URL="+tc.url)
		out, err := cmd.CombinedOutput()
		require.Equal(t, tc.want, exitCodeOf(err), "%s: %s", tc.name, out)
	}

	justBin, err := exec.LookPath("just")
	if err != nil {
		t.Skip("just is not installed")
	}
	for _, tc := range justCases(full, empty) {
		cmd := exec.Command(justBin, append([]string{cmdArangoDB}, tc.args...)...)
		cmd.Dir = filepath.Join("..", "..")
		cmd.Env = append(os.Environ(),
			"TEST_ARANGO_URL="+tc.url, "CLUSTER_OPS_BIN="+bin, "PULUMI_STACK=dcr-kube1")
		out, err := cmd.CombinedOutput()
		require.Equal(t, tc.want, exitCodeOf(err), "%s: %s", tc.name, out)
	}
}
