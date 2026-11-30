package arangoprobe

import (
	"context"
	"errors"
	"strings"
	"testing"

	E "github.com/IBM/fp-go/v2/either"
	F "github.com/IBM/fp-go/v2/function"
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
	cfg := secretConfig(t, passwordSecret(map[string][]byte{"password": []byte("s3cret")}))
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
		"empty value": {"password": {}},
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
