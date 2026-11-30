package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	IOE "github.com/IBM/fp-go/v2/ioeither"
	"github.com/dictybase-docker/cluster-ops/internal/arangoprobe"
	"github.com/dictybase-docker/cluster-ops/internal/kube"
	"github.com/dictybase-docker/cluster-ops/internal/resticjob"
	"github.com/stretchr/testify/require"
	"github.com/urfave/cli/v2"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"
)

const (
	testArangoNS        = "prod"
	cmdArangoDB         = "arangodb"
	subDBExists         = "db-exists"
	subDBHasCollections = "db-has-collections"
	argNamespace        = "--namespace"
	argDatabase         = "--database"
	subResticLs         = "restic-ls"
	dbContent           = "content"
)

func testSecret(name string, data map[string][]byte) *corev1.Secret {
	sec := &corev1.Secret{}
	sec.Name = name
	sec.Namespace = testArangoNS
	sec.Data = data
	return sec
}

// fakeArango answers the two coordinator endpoints the probes call.
func fakeArango(databases, collections string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		user, pass, _ := r.BasicAuth()
		if user != "root" || pass != "s3cret" {
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = io.WriteString(w, `{"error":true,"code":401}`)
			return
		}
		switch {
		case r.URL.Path == "/_db/_system/_api/database":
			_, _ = io.WriteString(w, databases)
		case strings.HasSuffix(r.URL.Path, "/_api/collection"):
			_, _ = io.WriteString(w, collections)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}
}

func urlOpener(url string) arangoprobe.TunnelOpener {
	return func(
		context.Context, kube.Clients, string, string, int,
	) IOE.IOEither[error, arangoprobe.TunnelEndpoint] {
		return IOE.Of[error](arangoprobe.TunnelEndpoint{
			BaseURL: url,
			Close:   func() IOE.IOEither[error, struct{}] { return IOE.Of[error](struct{}{}) },
		})
	}
}

type cliRun struct {
	stdout, stderr bytes.Buffer
	err            error
}

func (r *cliRun) exitCode() int {
	if r.err == nil {
		return 0
	}
	if exit, ok := errors.AsType[cli.ExitCoder](r.err); ok {
		return exit.ExitCode()
	}
	return 1
}

func runArangodb(
	t *testing.T, cs *fake.Clientset, opener arangoprobe.TunnelOpener, logs string, args ...string,
) *cliRun {
	t.Helper()
	out := &cliRun{}
	deps := arangodbDeps{
		newClients: func(*cli.Context) IOE.IOEither[error, kube.Clients] {
			return IOE.Of[error](kube.Clients{Kube: cs})
		},
		openTunnel: opener,
		readLogs: func(kube.Clients) resticjob.LogReader {
			return func(context.Context, string, string, string) ([]byte, error) { return []byte(logs), nil }
		},
		stdout: &out.stdout,
		stderr: &out.stderr,
	}
	app := &cli.App{
		Name:           appName,
		Commands:       []*cli.Command{arangodbCommandWith(deps)},
		ExitErrHandler: func(*cli.Context, error) {},
		Writer:         io.Discard,
		ErrWriter:      io.Discard,
	}
	out.err = app.Run(append([]string{appName, cmdArangoDB}, args...))
	return out
}

func arangoClientset() *fake.Clientset {
	return fake.NewClientset(testSecret(arangoprobe.DefaultSecret, map[string][]byte{"password": []byte("s3cret")}))
}

func TestArangoDBSubcommandsRegistered(t *testing.T) {
	names := map[string]bool{}
	for _, sub := range arangodbCommand().Subcommands {
		names[sub.Name] = true
	}
	for _, want := range []string{subDBExists, subDBHasCollections, "restic-snapshots", subResticLs} {
		require.True(t, names[want], "missing subcommand %s", want)
	}
}

func TestArangoDBRequiresFlags(t *testing.T) {
	for _, args := range [][]string{
		{subDBExists, argNamespace, testArangoNS},
		{subDBHasCollections, argDatabase, dbContent},
		{"restic-snapshots", argNamespace, testArangoNS},
		{subResticLs, argNamespace, testArangoNS, "--bucket", "b", "--secret", "s", "--snapshot", "latest"},
	} {
		res := runArangodb(t, fake.NewClientset(), urlOpener("http://unused"), "", args...)
		require.Error(t, res.err, "%v", args)
	}
}

func TestArangoDBDbExistsExitCodes(t *testing.T) {
	srv := httptest.NewServer(fakeArango(`{"error":false,"code":200,"result":["_system","content"]}`, ""))
	defer srv.Close()

	res := runArangodb(t, arangoClientset(), urlOpener(srv.URL), "",
		subDBExists, argNamespace, testArangoNS, argDatabase, dbContent)
	require.Equal(t, 0, res.exitCode(), res.stderr.String())
	require.Equal(t, "Database 'content' exists on arangodb.\n", res.stdout.String())

	res = runArangodb(t, arangoClientset(), urlOpener(srv.URL), "",
		subDBExists, argNamespace, testArangoNS, argDatabase, "order")
	require.Equal(t, 3, res.exitCode())
	require.Equal(t, "Database 'order' does not exist on arangodb.\n", res.stdout.String())

	res = runArangodb(t, fake.NewClientset(), urlOpener(srv.URL), "",
		subDBExists, argNamespace, testArangoNS, argDatabase, dbContent)
	require.Equal(t, 1, res.exitCode(), "missing Secret")
	require.Contains(t, res.stderr.String(), "Error:")
}

func TestArangoDBDbHasCollectionsExitCodes(t *testing.T) {
	full := httptest.NewServer(fakeArango("",
		`{"error":false,"code":200,"result":[{"name":"serialized_json","isSystem":false}]}`))
	defer full.Close()
	empty := httptest.NewServer(fakeArango("", `{"error":false,"code":200,"result":[]}`))
	defer empty.Close()

	res := runArangodb(t, arangoClientset(), urlOpener(full.URL), "",
		subDBHasCollections, argNamespace, testArangoNS, argDatabase, dbContent)
	require.Equal(t, 0, res.exitCode(), res.stderr.String())
	require.Equal(t,
		"Verified: database 'content' exists on arangodb with 1 non-system collection(s).\n",
		res.stdout.String())

	res = runArangodb(t, arangoClientset(), urlOpener(empty.URL), "",
		subDBHasCollections, argNamespace, testArangoNS, argDatabase, dbContent)
	require.Equal(t, 4, res.exitCode())
	require.Contains(t, res.stderr.String(), "no non-system collection")
}

// resticClientset completes every created Job with a Succeeded pod and can
// fail the cleanup delete.
func resticClientset(t *testing.T, deleteErr error) *fake.Clientset {
	t.Helper()
	cs := fake.NewClientset(testSecret("dictycr", map[string][]byte{
		resticjob.KeyResticPass: []byte("p"), resticjob.KeyGCSProject: []byte("g"),
		resticjob.KeyGCSCredentials: []byte("{}"),
	}))
	cs.PrependReactor("create", "jobs", func(action k8stesting.Action) (bool, runtime.Object, error) {
		job, ok := action.(k8stesting.CreateAction).GetObject().(*batchv1.Job)
		require.True(t, ok)
		job.UID = "uid-1"
		pod := &corev1.Pod{}
		pod.Name = job.Name + "-pod"
		pod.Namespace = job.Namespace
		pod.Labels = map[string]string{"job-name": job.Name}
		pod.OwnerReferences = []metav1.OwnerReference{
			*metav1.NewControllerRef(job, batchv1.SchemeGroupVersion.WithKind("Job")),
		}
		pod.Status.Phase = corev1.PodSucceeded
		require.NoError(t, cs.Tracker().Add(pod))
		return false, nil, nil
	})
	cs.PrependReactor("delete", "jobs", func(k8stesting.Action) (bool, runtime.Object, error) {
		return deleteErr != nil, nil, deleteErr
	})
	return cs
}

func TestArangoDBResticSnapshotsPrintsArrayAndWarning(t *testing.T) {
	logs := `[{"id":"aaaa","time":"2026-09-25T10:00:00Z"}]`
	res := runArangodb(t, resticClientset(t, errors.New("apiserver down")), urlOpener(""), logs,
		"restic-snapshots", argNamespace, testArangoNS, "--bucket", "b", "--secret", "dictycr")
	require.Equal(t, 0, res.exitCode(), res.stderr.String())
	require.Equal(t, logs+"\n", res.stdout.String())
	require.Contains(t, res.stderr.String(), "Warning:")
	require.Contains(t, res.stderr.String(), "apiserver down")
}

func TestArangoDBResticLsPrintsMatchesOrRemedy(t *testing.T) {
	header := `{"struct_type":"snapshot","id":"aaaa"}`
	node := `{"struct_type":"node","path":"/arangodump/mydb"}`
	args := []string{
		subResticLs, argNamespace, testArangoNS, "--bucket", "b", "--secret", "dictycr",
		"--snapshot", "latest", "--path", "/arangodump/mydb",
	}
	res := runArangodb(t, resticClientset(t, nil), urlOpener(""), header+"\n"+node+"\n", args...)
	require.Equal(t, 0, res.exitCode(), res.stderr.String())
	require.Equal(t, "/arangodump/mydb\n", res.stdout.String())

	res = runArangodb(t, resticClientset(t, nil), urlOpener(""), header+"\n", args...)
	require.Equal(t, 1, res.exitCode())
	require.Contains(t, res.stderr.String(), "list-snapshots-in-cluster")
}

func TestArangoDBResticLsRejectsBadPathBeforeAnyJob(t *testing.T) {
	cs := resticClientset(t, nil)
	res := runArangodb(t, cs, urlOpener(""), "",
		subResticLs, argNamespace, testArangoNS, "--bucket", "b", "--secret", "dictycr",
		"--snapshot", "latest", "--path", "relative/path")
	require.Equal(t, 1, res.exitCode())
	jobs, err := cs.BatchV1().Jobs(testArangoNS).List(context.Background(), metav1.ListOptions{})
	require.NoError(t, err)
	require.Empty(t, jobs.Items)
}
