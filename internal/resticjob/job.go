package resticjob

import (
	"context"
	"fmt"
	"strings"
	"time"

	A "github.com/IBM/fp-go/v2/array"
	E "github.com/IBM/fp-go/v2/either"
	F "github.com/IBM/fp-go/v2/function"
	IOE "github.com/IBM/fp-go/v2/ioeither"
	J "github.com/IBM/fp-go/v2/json"
	N "github.com/IBM/fp-go/v2/number"
	O "github.com/IBM/fp-go/v2/option"
	P "github.com/IBM/fp-go/v2/predicate"
	R "github.com/IBM/fp-go/v2/record"
	"github.com/dictybase-docker/cluster-ops/internal/kube"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	batchv1ac "k8s.io/client-go/applyconfigurations/batch/v1"
	corev1ac "k8s.io/client-go/applyconfigurations/core/v1"
)

var requiredSecretKeys = []string{KeyResticPass, KeyGCSProject, KeyGCSCredentials}

func repoArg(bucket string) []string {
	return []string{"-r", "gs:" + bucket + ":/", "--no-lock"}
}

// SnapshotsArgs lists the snapshots of a GCS repository as one JSON array.
// --no-lock lets a read-only identity list a foreign repository.
func SnapshotsArgs(bucket string) []string {
	return A.ArrayConcatAll(repoArg(bucket), []string{"snapshots", "--json"})
}

// LsArgs lists one path of one snapshot as restic NDJSON.
func LsArgs(bucket, snapshot, targetPath string) []string {
	return A.ArrayConcatAll(repoArg(bucket), []string{"ls", "--json", snapshot, targetPath})
}

func getSecret(ctx context.Context, clients kube.Clients, ns, name string) IOE.IOEither[error, *corev1.Secret] {
	return IOE.TryCatchError(func() (*corev1.Secret, error) {
		return clients.Kube.CoreV1().Secrets(ns).Get(ctx, name, metav1.GetOptions{})
	})
}

func secretError(ns, name string, cause error) error {
	return NewJobError(KindSecret, fmt.Errorf("secret %s/%s: %w", ns, name, cause))
}

func secretData(sec *corev1.Secret) map[string][]byte { return sec.Data }

// hasValue is true when key holds a non-empty value.
func hasValue(data map[string][]byte, key string) bool {
	return F.Pipe3(
		data,
		R.Lookup[[]byte](key),
		O.Map(A.Size[byte]),
		O.Fold(F.Constant(false), N.MoreThan(0)),
	)
}

// missingKeys lists the required keys that are absent or empty.
func missingKeys(data map[string][]byte) []string {
	return F.Pipe1(requiredSecretKeys, A.Filter(P.Not(F.Bind1st(hasValue, data))))
}

func missingKeysError(ns, name string, missing []string) error {
	return secretError(ns, name, fmt.Errorf("%w: %s", errNoSuchSecret, strings.Join(missing, ", ")))
}

// PreflightSecret fails fast, with every missing key named, before a Job
// would sit in CreateContainerConfigError.
func PreflightSecret(ctx context.Context, clients kube.Clients, ns, secretName string) IOE.IOEither[error, struct{}] {
	return F.Pipe4(
		getSecret(ctx, clients, ns, secretName),
		IOE.MapLeft[*corev1.Secret](F.Bind12of3(secretError)(ns, secretName)),
		IOE.Map[error](F.Flow2(secretData, missingKeys)),
		IOE.ChainEitherK(E.FromPredicate(A.IsEmpty[string], F.Bind12of3(missingKeysError)(ns, secretName))),
		IOE.Map[error](F.Constant1[[]string](struct{}{})),
	)
}

func jobTimeout(spec Spec) time.Duration {
	return F.Pipe3(
		spec,
		SpecTimeoutLens.Get,
		O.FromPredicate(N.MoreThan(time.Duration(0))),
		O.GetOrElse(F.Constant(DefaultJobTimeout)),
	)
}

func jobTTL(spec Spec) int32 {
	return F.Pipe3(
		spec,
		SpecTTLSecondsLens.Get,
		O.FromPredicate(N.MoreThan(int32(0))),
		O.GetOrElse(F.Constant(DefaultTTLSeconds)),
	)
}

func jobLabels(spec Spec) map[string]string {
	return map[string]string{
		LabelManagedBy: LabelManagedByValue,
		LabelComponent: LabelComponentValue,
		LabelRunID:     SpecRunIDLens.Get(spec),
	}
}

func secretEnv(name, secret, key string) *corev1ac.EnvVarApplyConfiguration {
	return corev1ac.EnvVar().WithName(name).WithValueFrom(
		corev1ac.EnvVarSource().WithSecretKeyRef(
			corev1ac.SecretKeySelector().WithName(secret).WithKey(key),
		),
	)
}

func resticContainer(spec Spec) *corev1ac.ContainerApplyConfiguration {
	secret := SpecSecretNameLens.Get(spec)
	return corev1ac.Container().
		WithName(ContainerName).
		WithImage(SpecImageLens.Get(spec)).
		WithCommand(SpecCommandLens.Get(spec)...).
		WithArgs(SpecArgsLens.Get(spec)...).
		WithEnv(
			secretEnv("RESTIC_PASSWORD", secret, KeyResticPass),
			secretEnv("GOOGLE_PROJECT_ID", secret, KeyGCSProject),
			corev1ac.EnvVar().WithName("GOOGLE_APPLICATION_CREDENTIALS").WithValue(CredsMountFile),
		).
		WithVolumeMounts(
			corev1ac.VolumeMount().WithName(CredsVolumeName).WithMountPath(CredsMountDir).WithReadOnly(true),
		).
		WithVolumeMounts(SpecExtraVolumeMountsLens.Get(spec)...)
}

func credentialsVolume(spec Spec) *corev1ac.VolumeApplyConfiguration {
	return corev1ac.Volume().WithName(CredsVolumeName).WithSecret(
		corev1ac.SecretVolumeSource().
			WithSecretName(SpecSecretNameLens.Get(spec)).
			WithItems(corev1ac.KeyToPath().WithKey(KeyGCSCredentials).WithPath(CredsVolumeName)),
	)
}

func jobApplyConfig(spec Spec) *batchv1ac.JobApplyConfiguration {
	return batchv1ac.Job(SpecRunIDLens.Get(spec), SpecNamespaceLens.Get(spec)).
		WithLabels(jobLabels(spec)).
		WithSpec(batchv1ac.JobSpec().
			WithBackoffLimit(0).
			WithActiveDeadlineSeconds(int64(jobTimeout(spec).Seconds())).
			WithTTLSecondsAfterFinished(jobTTL(spec)).
			WithTemplate(corev1ac.PodTemplateSpec().
				WithLabels(jobLabels(spec)).
				WithSpec(corev1ac.PodSpec().
					WithRestartPolicy(corev1.RestartPolicyNever).
					WithContainers(resticContainer(spec)).
					WithVolumes(credentialsVolume(spec)).
					WithVolumes(SpecExtraVolumesLens.Get(spec)...),
				),
			),
		)
}

// BuildJob renders the typed batch/v1 Job for spec: backoffLimit 0,
// activeDeadlineSeconds from the timeout, ttlSecondsAfterFinished, and the
// restic Secret wired only through secretKeyRef and a read-only volume.
func BuildJob(spec Spec) E.Either[error, batchv1.Job] {
	return F.Pipe3(
		spec,
		jobApplyConfig,
		J.Marshal[*batchv1ac.JobApplyConfiguration],
		E.Chain(J.Unmarshal[batchv1.Job]),
	)
}
