package arangoprobe

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"time"

	E "github.com/IBM/fp-go/v2/either"
	F "github.com/IBM/fp-go/v2/function"
	IO "github.com/IBM/fp-go/v2/io"
	IOE "github.com/IBM/fp-go/v2/ioeither"
	O "github.com/IBM/fp-go/v2/option"
	P "github.com/IBM/fp-go/v2/predicate"
	R "github.com/IBM/fp-go/v2/record"
	S "github.com/IBM/fp-go/v2/string"
	"github.com/dictybase-docker/cluster-ops/internal/kube"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// dbNamePattern is the ArangoDB "traditional" database name rule the shell
// recipes enforced: a letter or underscore, then up to 63 letters, digits,
// underscores, or hyphens. It also keeps the name safe inside a URL path.
var dbNamePattern = regexp.MustCompile(`^[a-zA-Z_][a-zA-Z0-9_-]{0,63}$`)

var (
	errInvalidDBName = errors.New(
		"must start with a letter or underscore and hold at most 64 letters, digits, underscores, or hyphens",
	)
	errEmptyPassword = errors.New("the password key is missing or empty")

	// asProbeError finds a *ProbeError anywhere in an error chain.
	asProbeError = O.FromValidation(errors.AsType[*ProbeError])

	isEmptyDatabaseErr = F.Pipe1(
		F.Pipe1(KindEmptyDatabase, P.IsStrictEqual[ErrorKind]()),
		P.ContraMap(probeErrorKind),
	)
)

func probeErrorKind(e *ProbeError) ErrorKind { return e.Kind }

func invalidDBName(name string) error {
	pe := F.Pipe3(
		ProbeError{},
		probeKindLens.Set(KindInvalidInput),
		probeDatabaseLens.Set(name),
		probeCauseLens.Set(errInvalidDBName),
	)
	return &pe
}

// ValidateDBName accepts a valid ArangoDB database name.
func ValidateDBName(name string) E.Either[error, string] {
	return F.Pipe1(name, E.FromPredicate(dbNamePattern.MatchString, invalidDBName))
}

// ExitCodeForError maps a probe failure to the CLI exit code: 4 for an empty
// database, 1 for every other failure.
func ExitCodeForError(err error) int {
	return F.Pipe3(
		err,
		asProbeError,
		O.Filter(isEmptyDatabaseErr),
		O.Fold(F.Constant(ExitError), F.Constant1[*ProbeError](ExitEmpty)),
	)
}

func getSecret(ctx context.Context, cfg Config) IOE.IOEither[error, *corev1.Secret] {
	return IOE.TryCatchError(func() (*corev1.Secret, error) {
		return ConfigClientsLens.Get(cfg).Kube.CoreV1().
			Secrets(ConfigNamespaceLens.Get(cfg)).
			Get(ctx, ConfigSecretNameLens.Get(cfg), metav1.GetOptions{})
	})
}

func secretError(cfg Config, cause error) error {
	return NewProbeError(KindSecret, cfg, fmt.Errorf(
		"read Secret %s/%s key %q: %w",
		ConfigNamespaceLens.Get(cfg), ConfigSecretNameLens.Get(cfg), ConfigPasswordKeyLens.Get(cfg), cause,
	))
}

func secretData(sec *corev1.Secret) map[string][]byte { return sec.Data }

func bytesToString(b []byte) string { return string(b) }

func passwordFromSecret(cfg Config, sec *corev1.Secret) E.Either[error, string] {
	return F.Pipe5(
		sec,
		secretData,
		R.Lookup[[]byte](ConfigPasswordKeyLens.Get(cfg)),
		O.Map(bytesToString),
		O.Filter(S.IsNonEmpty),
		E.FromOption[string](F.Pipe2(errEmptyPassword, F.Bind1st(secretError, cfg), F.Constant[error])),
	)
}

// ReadRootPassword reads the root password from cfg's Secret into process
// memory. A missing Secret, key, or empty value fails with KindSecret; the
// Kubernetes API error stays in the chain for kube.Classify.
func ReadRootPassword(ctx context.Context, cfg Config) IOE.IOEither[error, string] {
	return F.Pipe2(
		getSecret(ctx, cfg),
		IOE.MapLeft[*corev1.Secret](F.Bind1st(secretError, cfg)),
		IOE.ChainEitherK(F.Bind1st(passwordFromSecret, cfg)),
	)
}

// ForwardTunnelOpener opens tunnels with kube.Forward on a free local port.
// The forward must become ready within dialTimeout; after that the session
// lives until Close or until the parent context ends.
func ForwardTunnelOpener(dialTimeout time.Duration) TunnelOpener {
	return func(
		ctx context.Context, clients kube.Clients, namespace, service string, remotePort int,
	) IOE.IOEither[error, TunnelEndpoint] {
		return openForwardTunnel(
			dialTimeout, ctx, clients,
			F.Pipe3(
				kube.ForwardOpts{},
				forwardNamespaceLens.Set(namespace),
				forwardServiceLens.Set(service),
				forwardRemotePortLens.Set(remotePort),
			),
		)
	}
}

func closeSession(sess *kube.Session, cancel context.CancelFunc) func() IOE.IOEither[error, struct{}] {
	return F.Pipe2(
		IO.FromImpure(func() {
			sess.Close()
			cancel()
		}),
		IOE.FromIO[error, struct{}],
		F.Constant[IOE.IOEither[error, struct{}]],
	)
}

func sessionEndpoint(sess *kube.Session, cancel context.CancelFunc) TunnelEndpoint {
	return F.Pipe2(
		TunnelEndpoint{},
		endpointBaseURLLens.Set(fmt.Sprintf("http://127.0.0.1:%d", sess.LocalPort)),
		endpointCloseLens.Set(closeSession(sess, cancel)),
	)
}

func tunnelError(opts kube.ForwardOpts, cause error) error {
	pe := F.Pipe3(
		ProbeError{},
		probeKindLens.Set(KindTunnel),
		probeServiceLens.Set(fmt.Sprintf("%s/%s", forwardNamespaceLens.Get(opts), forwardServiceLens.Get(opts))),
		probeCauseLens.Set(cause),
	)
	return &pe
}

// openForwardTunnel arms a dial timer that cancels the session context when
// the forward is not ready in time. Once ready, the timer is stopped so the
// session context stays open for the HTTP request.
func openForwardTunnel(
	dialTimeout time.Duration, ctx context.Context, clients kube.Clients, opts kube.ForwardOpts,
) IOE.IOEither[error, TunnelEndpoint] {
	return IOE.TryCatchError(func() (TunnelEndpoint, error) {
		sessionCtx, cancelSession := context.WithCancel(ctx)
		dialTimer := time.AfterFunc(dialTimeout, cancelSession)
		forward := kube.Forward(sessionCtx, clients, opts)
		sess, err := E.UnwrapError(forward())
		stopped := dialTimer.Stop()
		if err != nil {
			cancelSession()
			return TunnelEndpoint{}, tunnelError(opts, dialFailure(err, stopped, dialTimeout))
		}
		if !stopped {
			sess.Close()
			cancelSession()
			return TunnelEndpoint{}, tunnelError(opts, dialFailure(context.Canceled, false, dialTimeout))
		}
		return sessionEndpoint(sess, cancelSession), nil
	})
}

func dialFailure(err error, timerStopped bool, dialTimeout time.Duration) error {
	if timerStopped {
		return err
	}
	return fmt.Errorf("port-forward not ready within %s: %w", dialTimeout, err)
}
