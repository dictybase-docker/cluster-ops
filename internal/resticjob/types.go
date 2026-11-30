// Package resticjob runs one read-only restic command as a batch/v1 Job and
// returns its stdout. The Job carries server-side bounds (backoffLimit 0,
// activeDeadlineSeconds, ttlSecondsAfterFinished), so an interrupted client
// never leaves an orphan pod running.
package resticjob

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
	"time"

	A "github.com/IBM/fp-go/v2/array"
	E "github.com/IBM/fp-go/v2/either"
	F "github.com/IBM/fp-go/v2/function"
	L "github.com/IBM/fp-go/v2/optics/lens"
	"k8s.io/apimachinery/pkg/util/validation"
	corev1ac "k8s.io/client-go/applyconfigurations/core/v1"
)

// Image, timeouts, TTL, and the stdout cap of one restic Job.
const (
	DefaultImage          = "restic/restic:0.17.0"
	ContainerName         = "restic"
	DefaultJobTimeout     = 300 * time.Second
	DefaultLogTimeout     = 15 * time.Second
	DefaultCleanupTimeout = 10 * time.Second
	DefaultTTLSeconds     = int32(60)
	MaxLogBytes           = 16 << 20
)

// Secret keys the restic container reads.
const (
	KeyResticPass     = "resticPass" //nolint:gosec // G101: a Secret key name, not a credential
	KeyGCSProject     = "gcsProject"
	KeyGCSCredentials = "gcsCredentials"
)

// The GCS key file is mounted from the Secret: restic's GCS backend needs
// GOOGLE_APPLICATION_CREDENTIALS to be a file path.
//
//nolint:gosec // G101: volume and mount names, not credentials
const (
	CredsVolumeName = "gcs-credentials"
	CredsMountDir   = "/var/secret"
	CredsMountFile  = "/var/secret/gcs-credentials"
)

// Labels on the Job and its pod template.
const (
	LabelManagedBy      = "app.kubernetes.io/managed-by"
	LabelManagedByValue = "cluster-ops"
	LabelComponent      = "app.kubernetes.io/component"
	LabelComponentValue = "restic-probe"
	LabelRunID          = "cluster-ops.dictybase.org/run-id"
)

// ErrorKind classifies a restic Job failure.
type ErrorKind int

const (
	KindInvalidInput ErrorKind = iota
	KindSecret
	KindAuth
	KindPodConfig
	KindImagePull
	KindPodDeleted
	KindJobFailed
	KindNonZeroExit
	KindLogRead
	KindOversizedOutput
	KindMalformedOutput
	KindPathNotFound
	KindTimeout
)

var kindText = map[ErrorKind]string{
	KindInvalidInput:    "invalid input",
	KindSecret:          "restic Secret is not usable",
	KindAuth:            "not authorized to watch the restic Job",
	KindPodConfig:       "restic pod cannot start",
	KindImagePull:       "cannot pull the restic image",
	KindPodDeleted:      "restic pod was deleted before it finished",
	KindJobFailed:       "restic Job failed",
	KindNonZeroExit:     "restic exited with an error",
	KindLogRead:         "cannot read the restic output",
	KindOversizedOutput: "restic output exceeds the size limit",
	KindMalformedOutput: "restic output is not the expected JSON",
	KindPathNotFound:    "the snapshot does not hold the path",
	KindTimeout:         "restic Job did not finish in time",
}

// JobError is the classified Job failure. Logs keeps the restic output of a
// failed run; CleanupWarning reports a failed best-effort Job deletion.
type JobError struct {
	Kind           ErrorKind
	JobName        string
	PodName        string
	Reason         string
	Logs           string
	CleanupWarning string
	ExitCode       int
	Cause          error
}

func (e *JobError) Error() string {
	parts := []string{kindText[e.Kind]}
	if e.JobName != "" {
		parts = append(parts, "job "+e.JobName)
	}
	if e.PodName != "" {
		parts = append(parts, "pod "+e.PodName)
	}
	if e.Reason != "" {
		parts = append(parts, "reason "+e.Reason)
	}
	if e.ExitCode != 0 {
		parts = append(parts, fmt.Sprintf("exit code %d", e.ExitCode))
	}
	msg := strings.Join(parts, ", ")
	if e.Cause != nil {
		msg = fmt.Sprintf("%s: %v", msg, e.Cause)
	}
	if e.Logs != "" {
		msg = fmt.Sprintf("%s\n%s", msg, strings.TrimRight(e.Logs, "\n"))
	}
	return msg
}

func (e *JobError) Unwrap() error { return e.Cause }

// Spec describes one restic run. Command stays empty in production (the
// image entrypoint is restic); fixtures set it with ExtraVolumes and
// ExtraVolumeMounts.
type Spec struct {
	Namespace         string
	SecretName        string
	Image             string
	RunID             string
	Command           []string
	Args              []string
	ExtraVolumes      []*corev1ac.VolumeApplyConfiguration
	ExtraVolumeMounts []*corev1ac.VolumeMountApplyConfiguration
	Timeout           time.Duration
	TTLSeconds        int32
}

var (
	SpecNamespaceLens = L.MakeLens(
		func(s Spec) string { return s.Namespace },
		func(s Spec, v string) Spec { s.Namespace = v; return s },
	)
	SpecSecretNameLens = L.MakeLens(
		func(s Spec) string { return s.SecretName },
		func(s Spec, v string) Spec { s.SecretName = v; return s },
	)
	SpecImageLens = L.MakeLens(
		func(s Spec) string { return s.Image },
		func(s Spec, v string) Spec { s.Image = v; return s },
	)
	SpecRunIDLens = L.MakeLens(
		func(s Spec) string { return s.RunID },
		func(s Spec, v string) Spec { s.RunID = v; return s },
	)
	SpecCommandLens = L.MakeLens(
		func(s Spec) []string { return s.Command },
		func(s Spec, v []string) Spec { s.Command = v; return s },
	)
	SpecArgsLens = L.MakeLens(
		func(s Spec) []string { return s.Args },
		func(s Spec, v []string) Spec { s.Args = v; return s },
	)
	SpecExtraVolumesLens = L.MakeLens(
		func(s Spec) []*corev1ac.VolumeApplyConfiguration { return s.ExtraVolumes },
		func(s Spec, v []*corev1ac.VolumeApplyConfiguration) Spec { s.ExtraVolumes = v; return s },
	)
	SpecExtraVolumeMountsLens = L.MakeLens(
		func(s Spec) []*corev1ac.VolumeMountApplyConfiguration { return s.ExtraVolumeMounts },
		func(s Spec, v []*corev1ac.VolumeMountApplyConfiguration) Spec {
			s.ExtraVolumeMounts = v
			return s
		},
	)
	SpecTimeoutLens = L.MakeLens(
		func(s Spec) time.Duration { return s.Timeout },
		func(s Spec, v time.Duration) Spec { s.Timeout = v; return s },
	)
	SpecTTLSecondsLens = L.MakeLens(
		func(s Spec) int32 { return s.TTLSeconds },
		func(s Spec, v int32) Spec { s.TTLSeconds = v; return s },
	)

	jobErrKindLens = L.MakeLens(
		func(e JobError) ErrorKind { return e.Kind },
		func(e JobError, v ErrorKind) JobError { e.Kind = v; return e },
	)
	jobErrCauseLens = L.MakeLens(
		func(e JobError) error { return e.Cause },
		func(e JobError, v error) JobError { e.Cause = v; return e },
	)
)

// NewJobError builds a classified error with a cause.
func NewJobError(kind ErrorKind, cause error) *JobError {
	je := F.Pipe2(JobError{}, jobErrKindLens.Set(kind), jobErrCauseLens.Set(cause))
	return &je
}

func invalidInput(cause error) error { return NewJobError(KindInvalidInput, cause) }

func randomHex() E.Either[error, string] {
	buf := make([]byte, 4)
	return F.Pipe1(
		E.TryCatchError(rand.Read(buf)),
		E.Map[error](F.Constant1[int](hex.EncodeToString(buf))),
	)
}

func runIDFrom(prefix string, suffix string) string {
	return fmt.Sprintf("%s-%d-%s", prefix, time.Now().Unix(), suffix)
}

func dnsLabelError(id string) error {
	return invalidInput(fmt.Errorf("run id %q: %s", id, strings.Join(validation.IsDNS1123Label(id), "; ")))
}

var isDNSLabel = F.Flow2(validation.IsDNS1123Label, A.IsEmpty[string])

// GenerateRunID returns <prefix>-<unix seconds>-<8 random hex chars>. The
// random suffix keeps two runs in the same second apart; the result must be
// a DNS-1123 label (at most 63 characters).
func GenerateRunID(prefix string) E.Either[error, string] {
	return F.Pipe2(
		randomHex(),
		E.Map[error](F.Bind1st(runIDFrom, prefix)),
		E.Chain(E.FromPredicate(isDNSLabel, dnsLabelError)),
	)
}

var errNoSuchSecret = errors.New("secret key is missing or empty")
