package arangoprobe

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	E "github.com/IBM/fp-go/v2/either"
	F "github.com/IBM/fp-go/v2/function"
	IOE "github.com/IBM/fp-go/v2/ioeither"
	"github.com/dictybase-docker/cluster-ops/internal/kube"
	"github.com/stretchr/testify/require"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

const testNS = "prod"

func passwordSecret(data map[string][]byte) *corev1.Secret {
	sec := &corev1.Secret{}
	sec.Name = DefaultSecret
	sec.Namespace = testNS
	sec.Data = data
	return sec
}

func secretConfig(t *testing.T, objs ...*corev1.Secret) Config {
	t.Helper()
	cs := fake.NewClientset()
	for _, o := range objs {
		_, err := cs.CoreV1().Secrets(o.Namespace).Create(context.Background(), o, metav1.CreateOptions{})
		require.NoError(t, err)
	}
	return F.Pipe5(
		Config{},
		ConfigClientsLens.Set(kube.Clients{Kube: cs}),
		ConfigNamespaceLens.Set(testNS),
		ConfigSecretNameLens.Set(DefaultSecret),
		ConfigPasswordKeyLens.Set(DefaultPasswordKey),
		ConfigUserLens.Set(DefaultUser),
	)
}

func requireKind(t *testing.T, err error, want ErrorKind) ProbeError {
	t.Helper()
	pe, ok := errors.AsType[*ProbeError](err)
	require.True(t, ok, "want *ProbeError, got %T: %v", err, err)
	require.Equal(t, want, pe.Kind, "error: %v", err)
	return *pe
}

func TestValidateDBNameAcceptsArangoNames(t *testing.T) {
	for _, name := range []string{"content", "_system", "cgm_ddb", "a-1"} {
		got, err := E.UnwrapError(ValidateDBName(name))
		require.NoError(t, err, name)
		require.Equal(t, name, got)
	}
}

func TestValidateDBNameRejectsInvalidNames(t *testing.T) {
	for _, name := range []string{"", "1bad", "bad/name", "bad?x=1", "a" + strings.Repeat("b", 64)} {
		_, err := E.UnwrapError(ValidateDBName(name))
		require.Error(t, err, name)
		requireKind(t, err, KindInvalidInput)
	}
}

func TestReadRootPasswordReturnsSecretValue(t *testing.T) {
	cfg := secretConfig(t, passwordSecret(map[string][]byte{DefaultPasswordKey: []byte("s3cret")}))
	got, err := E.UnwrapError(ReadRootPassword(context.Background(), cfg)())
	require.NoError(t, err)
	require.Equal(t, "s3cret", got)
}

func TestReadRootPasswordFailsOnMissingSecret(t *testing.T) {
	cfg := secretConfig(t)
	_, err := E.UnwrapError(ReadRootPassword(context.Background(), cfg)())
	pe := requireKind(t, err, KindSecret)
	require.Equal(t, kube.ReasonNotFound, kube.Classify(pe.Cause))
}

func TestReadRootPasswordFailsOnMissingOrEmptyKey(t *testing.T) {
	for name, data := range map[string]map[string][]byte{
		"missing key": {"other": []byte("x")},
		"empty value": {DefaultPasswordKey: {}},
	} {
		cfg := secretConfig(t, passwordSecret(data))
		_, err := E.UnwrapError(ReadRootPassword(context.Background(), cfg)())
		requireKind(t, err, KindSecret)
		require.NotContains(t, err.Error(), "s3cret", name)
	}
}

func TestExitCodeForError(t *testing.T) {
	for _, kind := range []ErrorKind{
		KindInvalidInput, KindSecret, KindTunnel, KindHTTP, KindMalformedResponse, KindOversizedOutput,
	} {
		require.Equal(t, ExitError, ExitCodeForError(NewProbeError(kind, Config{}, nil)), "kind %d", kind)
	}
	require.Equal(t, ExitEmpty, ExitCodeForError(NewProbeError(KindEmptyDatabase, Config{}, nil)))
	require.Equal(t, ExitError, ExitCodeForError(errors.New("plain")))
}

// httpHarness serves canned ArangoDB replies and counts tunnel closes.
type httpHarness struct {
	srv    *httptest.Server
	closes atomic.Int32
	auth   atomic.Value // "user:pass" seen on the last request
}

func newHarness(t *testing.T, handler http.HandlerFunc) *httpHarness {
	t.Helper()
	h := &httpHarness{}
	h.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		user, pass, _ := r.BasicAuth()
		h.auth.Store(user + ":" + pass)
		handler(w, r)
	}))
	t.Cleanup(h.srv.Close)
	return h
}

func (h *httpHarness) opener(
	context.Context, kube.Clients, string, string, int,
) IOE.IOEither[error, TunnelEndpoint] {
	closeFn := func() IOE.IOEither[error, struct{}] {
		h.closes.Add(1)
		return IOE.Of[error](struct{}{})
	}
	return IOE.Of[error](F.Pipe2(
		TunnelEndpoint{},
		endpointBaseURLLens.Set(h.srv.URL),
		endpointCloseLens.Set(closeFn),
	))
}

func (h *httpHarness) config(t *testing.T, db string) Config {
	t.Helper()
	return F.Pipe3(
		secretConfig(t, passwordSecret(map[string][]byte{DefaultPasswordKey: []byte("s3cret")})),
		ConfigOpenerLens.Set(h.opener),
		ConfigDatabaseLens.Set(db),
		ConfigServiceLens.Set(DefaultService),
	)
}

func replyJSON(status int, body string) http.HandlerFunc {
	return func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_, _ = io.WriteString(w, body)
	}
}

func TestCheckDatabaseExistsPresent(t *testing.T) {
	h := newHarness(t, func(w http.ResponseWriter, r *http.Request) {
		require.Equal(t, "/_db/_system/_api/database", r.URL.Path)
		replyJSON(http.StatusOK, `{"error":false,"code":200,"result":["_system","content"]}`)(w, r)
	})
	got, err := E.UnwrapError(CheckDatabaseExists(context.Background(), h.config(t, "content"))())
	require.NoError(t, err)
	require.Equal(t, DatabasePresent, got)
	require.Equal(t, "root:s3cret", h.auth.Load())
	require.Equal(t, int32(1), h.closes.Load())
}

func TestCheckDatabaseExistsAbsent(t *testing.T) {
	h := newHarness(t, replyJSON(http.StatusOK, `{"error":false,"code":200,"result":["_system","order"]}`))
	got, err := E.UnwrapError(CheckDatabaseExists(context.Background(), h.config(t, "content"))())
	require.NoError(t, err)
	require.Equal(t, DatabaseAbsent, got)
	require.Equal(t, int32(1), h.closes.Load())
}

func TestCheckDatabaseExistsRejectsUntrustedReplies(t *testing.T) {
	for name, tc := range map[string]struct {
		handler http.HandlerFunc
		kind    ErrorKind
	}{
		"empty object": {replyJSON(http.StatusOK, `{}`), KindMalformedResponse},
		"html":         {replyJSON(http.StatusOK, `<html>decoy</html>`), KindMalformedResponse},
		"missing _system": {
			replyJSON(http.StatusOK, `{"error":false,"code":200,"result":["other"]}`), KindMalformedResponse,
		},
		"missing code": {
			replyJSON(http.StatusOK, `{"error":false,"result":["_system","content"]}`), KindMalformedResponse,
		},
		"wrong code": {
			replyJSON(http.StatusOK, `{"error":false,"code":201,"result":["_system","content"]}`), KindMalformedResponse,
		},
		"error true": {
			replyJSON(http.StatusOK, `{"error":true,"code":200,"result":["_system"]}`), KindMalformedResponse,
		},
		"404 html":         {replyJSON(http.StatusNotFound, `<html>nope</html>`), KindHTTP},
		"401 unauthorized": {replyJSON(http.StatusUnauthorized, `{"error":true,"code":401}`), KindHTTP},
		"403 forbidden":    {replyJSON(http.StatusForbidden, `{"error":true,"code":403}`), KindHTTP},
		"oversized": {
			replyJSON(http.StatusOK, `{"error":false,"result":["_system"],"pad":"`+strings.Repeat("x", MaxHTTPBodyBytes)+`"}`),
			KindOversizedOutput,
		},
	} {
		h := newHarness(t, tc.handler)
		_, err := E.UnwrapError(CheckDatabaseExists(context.Background(), h.config(t, "content"))())
		requireKind(t, err, tc.kind)
		require.Equal(t, ExitError, ExitCodeForError(err), name)
		require.Equal(t, int32(1), h.closes.Load(), name)
	}
}

func TestCheckDatabaseExistsValidatesBeforeTunnel(t *testing.T) {
	h := newHarness(t, replyJSON(http.StatusOK, `{}`))
	_, err := E.UnwrapError(CheckDatabaseExists(context.Background(), h.config(t, "bad/name"))())
	requireKind(t, err, KindInvalidInput)
	require.Equal(t, int32(0), h.closes.Load())
}

func TestCheckDatabaseHasCollectionsCountsUserCollections(t *testing.T) {
	h := newHarness(t, func(w http.ResponseWriter, r *http.Request) {
		require.Equal(t, "/_db/content/_api/collection", r.URL.Path)
		require.Equal(t, "true", r.URL.Query().Get("excludeSystem"))
		replyJSON(http.StatusOK, `{"error":false,"code":200,"result":[
			{"name":"serialized_json","isSystem":false},{"name":"_analyzers","isSystem":true}]}`)(w, r)
	})
	got, err := E.UnwrapError(CheckDatabaseHasCollections(context.Background(), h.config(t, "content"))())
	require.NoError(t, err)
	require.Equal(t, 1, got)
	require.Equal(t, int32(1), h.closes.Load())
}

func TestCheckDatabaseHasCollectionsEmpty(t *testing.T) {
	for _, body := range []string{
		`{"error":false,"code":200,"result":[{"name":"_analyzers","isSystem":true}]}`,
		`{"error":false,"code":200,"result":[]}`,
	} {
		h := newHarness(t, replyJSON(http.StatusOK, body))
		_, err := E.UnwrapError(CheckDatabaseHasCollections(context.Background(), h.config(t, "content"))())
		requireKind(t, err, KindEmptyDatabase)
		require.Equal(t, ExitEmpty, ExitCodeForError(err))
	}
}

func TestCheckDatabaseHasCollectionsFailures(t *testing.T) {
	for name, tc := range map[string]struct {
		handler http.HandlerFunc
		kind    ErrorKind
	}{
		"missing result": {replyJSON(http.StatusOK, `{}`), KindMalformedResponse},
		"missing code": {
			replyJSON(http.StatusOK, `{"error":false,"result":[{"name":"a","isSystem":false}]}`), KindMalformedResponse,
		},
		"entry without name": {
			replyJSON(http.StatusOK, `{"error":false,"code":200,"result":[{"isSystem":false}]}`), KindMalformedResponse,
		},
		"entry without isSystem": {
			replyJSON(http.StatusOK, `{"error":false,"code":200,"result":[{"name":"a"}]}`), KindMalformedResponse,
		},
		"missing database": {
			replyJSON(http.StatusNotFound, `{"error":true,"errorNum":1228,"code":404}`), KindHTTP,
		},
	} {
		h := newHarness(t, tc.handler)
		_, err := E.UnwrapError(CheckDatabaseHasCollections(context.Background(), h.config(t, "content"))())
		requireKind(t, err, tc.kind)
		require.Equal(t, ExitError, ExitCodeForError(err), name)
		require.Equal(t, int32(1), h.closes.Load(), name)
	}
}

func TestCheckDatabaseHasCollectionsHonorsCancel(t *testing.T) {
	h := newHarness(t, func(_ http.ResponseWriter, r *http.Request) {
		<-r.Context().Done()
	})
	ctx, cancel := context.WithCancel(context.Background())
	time.AfterFunc(100*time.Millisecond, cancel)
	start := time.Now()
	_, err := E.UnwrapError(CheckDatabaseHasCollections(ctx, h.config(t, "content"))())
	require.Error(t, err)
	require.ErrorIs(t, err, context.Canceled)
	require.Less(t, time.Since(start), 5*time.Second)
	require.Equal(t, int32(1), h.closes.Load())
}
