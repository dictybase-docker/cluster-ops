package arangoprobe

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"time"

	A "github.com/IBM/fp-go/v2/array"
	E "github.com/IBM/fp-go/v2/either"
	F "github.com/IBM/fp-go/v2/function"
	IO "github.com/IBM/fp-go/v2/io"
	IOE "github.com/IBM/fp-go/v2/ioeither"
	J "github.com/IBM/fp-go/v2/json"
	N "github.com/IBM/fp-go/v2/number"
	L "github.com/IBM/fp-go/v2/optics/lens"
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
	// stylecheck:allow-trycatch-iferr the dial timer must be stopped and the session released on every branch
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

// request is one authorized GET against the coordinator, carried through the
// pipeline as state.
type request struct {
	ctx      context.Context
	cfg      Config
	path     string
	password string
}

// reply is the raw HTTP outcome, read with a one-byte-over cap.
type reply struct {
	status int
	body   []byte
}

// databaseList is GET /_db/_system/_api/database. Pointer fields make a
// missing key fail instead of decoding to a zero value.
type databaseList struct {
	Error  *bool     `json:"error"`
	Code   *int      `json:"code"`
	Result *[]string `json:"result"`
}

// collectionEntry is one raw collection record; both fields are required.
type collectionEntry struct {
	Name     *string `json:"name"`
	IsSystem *bool   `json:"isSystem"`
}

// collection is a validated collectionEntry.
type collection struct {
	name     string
	isSystem bool
}

// collectionList is GET /_db/<db>/_api/collection.
type collectionList struct {
	Error  *bool              `json:"error"`
	Code   *int               `json:"code"`
	Result *[]collectionEntry `json:"result"`
}

const systemDatabase = "_system"

var (
	reqPasswordLens = L.MakeLens(
		func(r request) string { return r.password },
		func(r request, v string) request { r.password = v; return r },
	)
	reqCtxLens = L.MakeLens(
		func(r request) context.Context { return r.ctx },
		func(r request, v context.Context) request { r.ctx = v; return r },
	)
	reqCfgLens = L.MakeLens(
		func(r request) Config { return r.cfg },
		func(r request, v Config) request { r.cfg = v; return r },
	)
	reqPathLens = L.MakeLens(
		func(r request) string { return r.path },
		func(r request, v string) request { r.path = v; return r },
	)
	replyStatusLens = L.MakeLens(
		func(r reply) int { return r.status },
		func(r reply, v int) reply { r.status = v; return r },
	)
	replyBodyLens = L.MakeLens(
		func(r reply) []byte { return r.body },
		func(r reply, v []byte) reply { r.body = v; return r },
	)

	errMalformed = errors.New("the reply is not the expected ArangoDB JSON document")
	errNoSystem  = errors.New("the database list does not hold _system, so the reply is not from ArangoDB")

	isFalse = P.Not(F.Identity[bool])

	withinBodyCap = F.Flow3(replyBodyLens.Get, A.Size[byte], N.LessThan(MaxHTTPBodyBytes+1))
	isStatusOK    = F.Flow2(replyStatusLens.Get, F.Pipe1(http.StatusOK, P.IsStrictEqual[int]()))
	isSystemName  = F.Pipe1(systemDatabase, P.IsStrictEqual[string]())

	// isUserCollection keeps collections that are neither flagged isSystem
	// nor named with the "_" system prefix.
	isUserCollection = F.Pipe1(
		P.Not(F.Flow2(collectionName, S.HasPrefix("_"))),
		P.And(F.Flow2(collectionIsSystem, isFalse)),
	)

	collectionNameLens = L.MakeLens(
		func(c collection) string { return c.name },
		func(c collection, v string) collection { c.name = v; return c },
	)
	collectionIsSystemLens = L.MakeLens(
		func(c collection) bool { return c.isSystem },
		func(c collection, v bool) collection { c.isSystem = v; return c },
	)

	isOKCode = F.Pipe1(http.StatusOK, P.IsStrictEqual[int]())
)

func collectionName(c collection) string { return collectionNameLens.Get(c) }

func collectionIsSystem(c collection) bool { return collectionIsSystemLens.Get(c) }

func entryName(e collectionEntry) O.Option[string] { return O.FromNillable2(e.Name) }

func entryIsSystem(e collectionEntry) O.Option[bool] { return O.FromNillable2(e.IsSystem) }

// validCollection requires both name and isSystem on a collection record.
func validCollection(e collectionEntry) O.Option[collection] {
	return F.Pipe2(
		O.Of(collection{}),
		O.ApS(collectionNameLens.Set, entryName(e)),
		O.ApS(collectionIsSystemLens.Set, entryIsSystem(e)),
	)
}

// reportsOK is true only for an explicit "code": 200.
func reportsOK(code *int) bool {
	return F.Pipe2(code, O.FromNillable2[int], O.Fold(F.Constant(false), isOKCode))
}

func databaseListCode(l databaseList) *int { return l.Code }

func collectionListCode(l collectionList) *int { return l.Code }

func databaseListError(l databaseList) *bool { return l.Error }

func databaseListResult(l databaseList) *[]string { return l.Result }

func collectionListError(l collectionList) *bool { return l.Error }

func collectionListResult(l collectionList) *[]collectionEntry { return l.Result }

// reportsNoError is true only for an explicit "error": false.
func reportsNoError(flag *bool) bool {
	return F.Pipe2(flag, O.FromNillable2[bool], O.Fold(F.Constant(false), isFalse))
}

func httpTimeout(cfg Config) time.Duration {
	return F.Pipe3(
		cfg,
		ConfigHTTPTimeoutLens.Get,
		O.FromPredicate(P.IsNonZero[time.Duration]()),
		O.GetOrElse(F.Constant(DefaultHTTPTimeout)),
	)
}

func validateConfig(cfg Config) E.Either[error, Config] {
	return F.Pipe3(
		cfg,
		ConfigDatabaseLens.Get,
		ValidateDBName,
		E.Map[error](F.Constant1[string](cfg)),
	)
}

func newRequest(ctx context.Context, path string, cfg Config) request {
	return F.Pipe3(
		request{},
		reqCtxLens.Set(ctx),
		reqCfgLens.Set(cfg),
		reqPathLens.Set(path),
	)
}

func databaseListRequest(ctx context.Context, cfg Config) request {
	return newRequest(ctx, "/_db/_system/_api/database", cfg)
}

func collectionListRequest(ctx context.Context, cfg Config) request {
	return newRequest(
		ctx,
		fmt.Sprintf("/_db/%s/_api/collection?excludeSystem=true", ConfigDatabaseLens.Get(cfg)),
		cfg,
	)
}

func readRequestPassword(req request) IOE.IOEither[error, string] {
	return ReadRootPassword(reqCtxLens.Get(req), reqCfgLens.Get(req))
}

// asTunnelError keeps a classified error and classifies any other opener
// failure as KindTunnel.
func asTunnelError(cfg Config, err error) error {
	return F.Pipe2(
		err,
		asProbeError,
		O.Fold(
			F.Constant[error](NewProbeError(KindTunnel, cfg, err)),
			F.Constant1[*ProbeError](err),
		),
	)
}

func openTunnel(req request) IOE.IOEither[error, TunnelEndpoint] {
	cfg := reqCfgLens.Get(req)
	return F.Pipe1(
		ConfigOpenerLens.Get(cfg)(
			reqCtxLens.Get(req), ConfigClientsLens.Get(cfg),
			ConfigNamespaceLens.Get(cfg), ConfigServiceLens.Get(cfg), ArangoPort,
		),
		IOE.MapLeft[TunnelEndpoint](F.Bind1st(asTunnelError, cfg)),
	)
}

func closeTunnel(ep TunnelEndpoint) IOE.IOEither[error, struct{}] {
	return endpointCloseLens.Get(ep)()
}

// doGet runs one GET under the request context plus the HTTP timeout and
// reads at most MaxHTTPBodyBytes+1 bytes of the body.
func doGet(req request, ep TunnelEndpoint) IOE.IOEither[error, reply] {
	cfg := reqCfgLens.Get(req)
	return F.Pipe1(
		// stylecheck:allow-trycatch-iferr net/http needs the request, the response, and a deferred Body.Close
		IOE.TryCatchError(func() (reply, error) {
			reqCtx, cancel := context.WithTimeout(reqCtxLens.Get(req), httpTimeout(cfg))
			defer cancel()
			httpReq, err := http.NewRequestWithContext(
				reqCtx, http.MethodGet, endpointBaseURLLens.Get(ep)+reqPathLens.Get(req), nil,
			)
			if err != nil {
				return reply{}, err
			}
			httpReq.SetBasicAuth(ConfigUserLens.Get(cfg), reqPasswordLens.Get(req))
			httpReq.Header.Set("Accept", "application/json")
			resp, err := http.DefaultClient.Do(httpReq)
			if err != nil {
				return reply{}, err
			}
			defer resp.Body.Close()
			body, err := io.ReadAll(io.LimitReader(resp.Body, MaxHTTPBodyBytes+1))
			return F.Pipe2(reply{}, replyStatusLens.Set(resp.StatusCode), replyBodyLens.Set(body)), err
		}),
		IOE.MapLeft[reply](F.Bind1st(httpTransportError, cfg)),
	)
}

func httpTransportError(cfg Config, err error) error {
	return NewProbeError(KindHTTP, cfg, err)
}

// fetch reads the password, opens the tunnel, and runs the GET. The tunnel
// closes on both success and failure.
func fetch(req request) IOE.IOEither[error, reply] {
	return F.Pipe2(
		IOE.Of[error](req),
		IOE.Bind(reqPasswordLens.Set, readRequestPassword),
		IOE.Chain(fetchThroughTunnel),
	)
}

func fetchThroughTunnel(req request) IOE.IOEither[error, reply] {
	return F.Pipe1(
		F.Bind1st(doGet, req),
		IOE.WithResource[reply](openTunnel(req), closeTunnel),
	)
}

func oversizedError(cfg Config, _ reply) error {
	return NewProbeError(KindOversizedOutput, cfg, fmt.Errorf("more than %d bytes", MaxHTTPBodyBytes))
}

func statusError(cfg Config, r reply) error {
	pe := F.Pipe1(*NewProbeError(KindHTTP, cfg, nil), probeStatusLens.Set(replyStatusLens.Get(r)))
	return &pe
}

func malformedError(cfg Config, cause error) error {
	return NewProbeError(KindMalformedResponse, cfg, cause)
}

// checkedBody rejects an oversized body and any status other than 200.
func checkedBody(cfg Config, r reply) E.Either[error, []byte] {
	return F.Pipe3(
		r,
		E.FromPredicate(withinBodyCap, F.Bind1st(oversizedError, cfg)),
		E.Chain(E.FromPredicate(isStatusOK, F.Bind1st(statusError, cfg))),
		E.Map[error](replyBodyLens.Get),
	)
}

func decodeJSON[T any](cfg Config, body []byte) E.Either[error, T] {
	return F.Pipe1(
		J.Unmarshal[T](body),
		E.MapLeft[T](F.Bind1st(malformedError, cfg)),
	)
}

func malformedThunk(cfg Config, cause error) func() error {
	return F.Pipe2(cause, F.Bind1st(malformedError, cfg), F.Constant[error])
}

// requireDatabaseList accepts a list only when it reports "error": false
// and "code": 200 and carries a result.
func requireDatabaseList(cfg Config, l databaseList) E.Either[error, []string] {
	return F.Pipe4(
		l,
		O.FromPredicate(F.Flow2(databaseListError, reportsNoError)),
		O.Chain(O.FromPredicate(F.Flow2(databaseListCode, reportsOK))),
		O.Chain(F.Flow2(databaseListResult, O.FromNillable2[[]string])),
		E.FromOption[[]string](malformedThunk(cfg, errMalformed)),
	)
}

// databaseNames also requires _system in the list, so a decoy server on the
// port cannot report a database as absent.
func databaseNames(cfg Config, l databaseList) E.Either[error, []string] {
	return F.Pipe2(
		l,
		F.Bind1st(requireDatabaseList, cfg),
		E.Chain(E.FromPredicate(
			A.Any(isSystemName),
			F.Pipe2(errNoSystem, F.Bind1st(malformedError, cfg), F.Constant1[[]string, error]),
		)),
	)
}

func presenceOf(cfg Config, names []string) Presence {
	return F.Pipe1(
		names,
		F.Pipe2(
			F.Pipe1(ConfigDatabaseLens.Get(cfg), P.IsStrictEqual[string]()),
			A.Any,
			P.Fold(F.Constant1[[]string](DatabaseAbsent), F.Constant1[[]string](DatabasePresent)),
		),
	)
}

func parsePresence(cfg Config, r reply) E.Either[error, Presence] {
	return F.Pipe4(
		r,
		F.Bind1st(checkedBody, cfg),
		E.Chain(F.Bind1st(decodeJSON[databaseList], cfg)),
		E.Chain(F.Bind1st(databaseNames, cfg)),
		E.Map[error](F.Bind1st(presenceOf, cfg)),
	)
}

// requireCollectionList accepts a list only when it reports "error": false
// and "code": 200, and every record carries a name and an isSystem flag.
func requireCollectionList(cfg Config, l collectionList) E.Either[error, []collection] {
	return F.Pipe5(
		l,
		O.FromPredicate(F.Flow2(collectionListError, reportsNoError)),
		O.Chain(O.FromPredicate(F.Flow2(collectionListCode, reportsOK))),
		O.Chain(F.Flow2(collectionListResult, O.FromNillable2[[]collectionEntry])),
		O.Chain(O.TraverseArray(validCollection)),
		E.FromOption[[]collection](malformedThunk(cfg, errMalformed)),
	)
}

func emptyDatabaseError(cfg Config, _ int) error {
	return NewProbeError(KindEmptyDatabase, cfg, nil)
}

func parseCollectionCount(cfg Config, r reply) E.Either[error, int] {
	return F.Pipe5(
		r,
		F.Bind1st(checkedBody, cfg),
		E.Chain(F.Bind1st(decodeJSON[collectionList], cfg)),
		E.Chain(F.Bind1st(requireCollectionList, cfg)),
		E.Map[error](F.Flow2(A.Filter(isUserCollection), A.Size[collection])),
		E.Chain(E.FromPredicate(N.MoreThan(0), F.Bind1st(emptyDatabaseError, cfg))),
	)
}

// CheckDatabaseExists lists the coordinator's databases from _system and
// reports whether cfg.Database is among them. A reply that is not a
// well-formed ArangoDB list fails instead of reading as "absent".
func CheckDatabaseExists(ctx context.Context, cfg Config) IOE.IOEither[error, Presence] {
	return F.Pipe4(
		IOE.Of[error](cfg),
		IOE.ChainEitherK(validateConfig),
		IOE.Map[error](F.Bind1st(databaseListRequest, ctx)),
		IOE.Chain(fetch),
		IOE.ChainEitherK(F.Bind1st(parsePresence, cfg)),
	)
}

// CheckDatabaseHasCollections counts the non-system collections of
// cfg.Database. Zero fails with KindEmptyDatabase (exit 4); a missing
// database fails with KindHTTP (exit 1).
func CheckDatabaseHasCollections(ctx context.Context, cfg Config) IOE.IOEither[error, int] {
	return F.Pipe4(
		IOE.Of[error](cfg),
		IOE.ChainEitherK(validateConfig),
		IOE.Map[error](F.Bind1st(collectionListRequest, ctx)),
		IOE.Chain(fetch),
		IOE.ChainEitherK(F.Bind1st(parseCollectionCount, cfg)),
	)
}
