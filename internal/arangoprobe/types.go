// Package arangoprobe answers read-only questions about one ArangoDB
// deployment (does a database exist, does it hold data) over a short-lived
// port-forward and the coordinator HTTP API. It starts no cluster pods, and
// root credentials stay in process memory: they travel only in the
// Authorization header over the loopback port-forward socket.
package arangoprobe

import (
	"context"
	"fmt"
	"time"

	F "github.com/IBM/fp-go/v2/function"
	IOE "github.com/IBM/fp-go/v2/ioeither"
	L "github.com/IBM/fp-go/v2/optics/lens"
	"github.com/dictybase-docker/cluster-ops/internal/kube"
)

// Exit codes are the contract the `just` recipes rely on.
const (
	ExitOK     = 0
	ExitError  = 1
	ExitAbsent = 3
	ExitEmpty  = 4
)

// Timeouts, size caps, and the default wiring of an ArangoDB deployment.
const (
	DefaultHTTPTimeout   = 10 * time.Second
	DefaultTunnelTimeout = 30 * time.Second
	MaxHTTPBodyBytes     = 4 << 20

	DefaultService     = "arangodb"
	DefaultSecret      = "arangodb-pass"
	DefaultPasswordKey = "password"
	DefaultUser        = "root"
	ArangoPort         = 8529
)

// Presence is the definitive answer of CheckDatabaseExists.
type Presence int

const (
	// DatabaseAbsent means the coordinator listed its databases and the
	// requested one is not among them.
	DatabaseAbsent Presence = iota
	// DatabasePresent means the coordinator lists the requested database.
	DatabasePresent
)

// ErrorKind classifies a probe failure. Only KindEmptyDatabase maps to its
// own exit code; every other kind means "the probe could not answer".
type ErrorKind int

const (
	KindInvalidInput ErrorKind = iota
	KindSecret
	KindTunnel
	KindHTTP
	KindMalformedResponse
	KindOversizedOutput
	KindEmptyDatabase
)

var kindText = map[ErrorKind]string{
	KindInvalidInput:      "invalid input",
	KindSecret:            "cannot read the root password",
	KindTunnel:            "cannot open the port-forward",
	KindHTTP:              "unexpected HTTP response",
	KindMalformedResponse: "malformed ArangoDB response",
	KindOversizedOutput:   "ArangoDB response exceeds the size limit",
	KindEmptyDatabase:     "database has no non-system collection",
}

// ProbeError is the classified probe failure.
type ProbeError struct {
	Kind       ErrorKind
	HTTPStatus int
	Database   string
	Service    string
	Cause      error
}

func (e *ProbeError) Error() string {
	msg := kindText[e.Kind]
	if e.Database != "" {
		msg = fmt.Sprintf("%s (database %q)", msg, e.Database)
	}
	if e.Service != "" {
		msg = fmt.Sprintf("%s on %s", msg, e.Service)
	}
	if e.HTTPStatus != 0 {
		msg = fmt.Sprintf("%s: HTTP %d", msg, e.HTTPStatus)
	}
	if e.Cause != nil {
		msg = fmt.Sprintf("%s: %v", msg, e.Cause)
	}
	return msg
}

func (e *ProbeError) Unwrap() error { return e.Cause }

// TunnelEndpoint is a ready HTTP endpoint in front of the ArangoDB Service.
// Close releases the port-forward; call it exactly once.
type TunnelEndpoint struct {
	BaseURL string
	Close   func() IOE.IOEither[error, struct{}]
}

// TunnelOpener opens a TunnelEndpoint to remotePort of a Service.
type TunnelOpener func(
	ctx context.Context, clients kube.Clients, namespace, service string, remotePort int,
) IOE.IOEither[error, TunnelEndpoint]

// Config binds one probe to an explicit cluster, namespace, and Service.
type Config struct {
	Clients       kube.Clients
	Opener        TunnelOpener
	Namespace     string
	Service       string
	Database      string
	SecretName    string
	User          string
	PasswordKey   string
	HTTPTimeout   time.Duration
	TunnelTimeout time.Duration
}

var (
	ConfigClientsLens = L.MakeLens(
		func(c Config) kube.Clients { return c.Clients },
		func(c Config, v kube.Clients) Config { c.Clients = v; return c },
	)
	ConfigOpenerLens = L.MakeLens(
		func(c Config) TunnelOpener { return c.Opener },
		func(c Config, v TunnelOpener) Config { c.Opener = v; return c },
	)
	ConfigNamespaceLens = L.MakeLens(
		func(c Config) string { return c.Namespace },
		func(c Config, v string) Config { c.Namespace = v; return c },
	)
	ConfigServiceLens = L.MakeLens(
		func(c Config) string { return c.Service },
		func(c Config, v string) Config { c.Service = v; return c },
	)
	ConfigDatabaseLens = L.MakeLens(
		func(c Config) string { return c.Database },
		func(c Config, v string) Config { c.Database = v; return c },
	)
	ConfigSecretNameLens = L.MakeLens(
		func(c Config) string { return c.SecretName },
		func(c Config, v string) Config { c.SecretName = v; return c },
	)
	ConfigUserLens = L.MakeLens(
		func(c Config) string { return c.User },
		func(c Config, v string) Config { c.User = v; return c },
	)
	ConfigPasswordKeyLens = L.MakeLens(
		func(c Config) string { return c.PasswordKey },
		func(c Config, v string) Config { c.PasswordKey = v; return c },
	)
	ConfigHTTPTimeoutLens = L.MakeLens(
		func(c Config) time.Duration { return c.HTTPTimeout },
		func(c Config, v time.Duration) Config { c.HTTPTimeout = v; return c },
	)
	ConfigTunnelTimeoutLens = L.MakeLens(
		func(c Config) time.Duration { return c.TunnelTimeout },
		func(c Config, v time.Duration) Config { c.TunnelTimeout = v; return c },
	)

	probeKindLens = L.MakeLens(
		func(e ProbeError) ErrorKind { return e.Kind },
		func(e ProbeError, v ErrorKind) ProbeError { e.Kind = v; return e },
	)
	probeStatusLens = L.MakeLens(
		func(e ProbeError) int { return e.HTTPStatus },
		func(e ProbeError, v int) ProbeError { e.HTTPStatus = v; return e },
	)
	probeDatabaseLens = L.MakeLens(
		func(e ProbeError) string { return e.Database },
		func(e ProbeError, v string) ProbeError { e.Database = v; return e },
	)
	probeServiceLens = L.MakeLens(
		func(e ProbeError) string { return e.Service },
		func(e ProbeError, v string) ProbeError { e.Service = v; return e },
	)
	probeCauseLens = L.MakeLens(
		func(e ProbeError) error { return e.Cause },
		func(e ProbeError, v error) ProbeError { e.Cause = v; return e },
	)

	endpointBaseURLLens = L.MakeLens(
		func(t TunnelEndpoint) string { return t.BaseURL },
		func(t TunnelEndpoint, v string) TunnelEndpoint { t.BaseURL = v; return t },
	)
	endpointCloseLens = L.MakeLens(
		func(t TunnelEndpoint) func() IOE.IOEither[error, struct{}] { return t.Close },
		func(t TunnelEndpoint, v func() IOE.IOEither[error, struct{}]) TunnelEndpoint {
			t.Close = v
			return t
		},
	)

	forwardNamespaceLens = L.MakeLens(
		func(o kube.ForwardOpts) string { return o.Namespace },
		func(o kube.ForwardOpts, v string) kube.ForwardOpts { o.Namespace = v; return o },
	)
	forwardServiceLens = L.MakeLens(
		func(o kube.ForwardOpts) string { return o.Service },
		func(o kube.ForwardOpts, v string) kube.ForwardOpts { o.Service = v; return o },
	)
	forwardRemotePortLens = L.MakeLens(
		func(o kube.ForwardOpts) int { return o.RemotePort },
		func(o kube.ForwardOpts, v int) kube.ForwardOpts { o.RemotePort = v; return o },
	)
)

// NewProbeError builds a classified error for cfg's database and Service.
func NewProbeError(kind ErrorKind, cfg Config, cause error) *ProbeError {
	pe := F.Pipe4(
		ProbeError{},
		probeKindLens.Set(kind),
		probeDatabaseLens.Set(ConfigDatabaseLens.Get(cfg)),
		probeServiceLens.Set(ConfigServiceLens.Get(cfg)),
		probeCauseLens.Set(cause),
	)
	return &pe
}
