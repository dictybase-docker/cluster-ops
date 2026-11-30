package resticjob

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	E "github.com/IBM/fp-go/v2/either"
	F "github.com/IBM/fp-go/v2/function"
	"github.com/dictybase-docker/cluster-ops/internal/kube"
	"github.com/stretchr/testify/require"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/util/validation"
	corev1ac "k8s.io/client-go/applyconfigurations/core/v1"
	"k8s.io/client-go/kubernetes/fake"
)

const (
	testNS      = "prod"
	testSecret  = "dictycr"
	testRunID   = "restic-ls-1700000000-0a1b2c3d"
	contentPath = "/arangodump/content"
)

func requireJobKind(t *testing.T, err error, want ErrorKind) JobError {
	t.Helper()
	je, ok := errors.AsType[*JobError](err)
	require.True(t, ok, "want *JobError, got %T: %v", err, err)
	require.Equal(t, want, je.Kind, "error: %v", err)
	return *je
}

func resticSecret(data map[string][]byte) *corev1.Secret {
	sec := &corev1.Secret{}
	sec.Name = testSecret
	sec.Namespace = testNS
	sec.Data = data
	return sec
}

func baseSpec() Spec {
	return F.Pipe6(
		Spec{},
		SpecNamespaceLens.Set(testNS),
		SpecSecretNameLens.Set(testSecret),
		SpecImageLens.Set(DefaultImage),
		SpecRunIDLens.Set(testRunID),
		SpecArgsLens.Set(LsArgs("bucket-a", "latest", contentPath)),
		SpecTimeoutLens.Set(120*time.Second),
	)
}

func TestGenerateRunIDIsUniqueDNSLabel(t *testing.T) {
	first, err := E.UnwrapError(GenerateRunID("restic-ls"))
	require.NoError(t, err)
	second, err := E.UnwrapError(GenerateRunID("restic-ls"))
	require.NoError(t, err)
	require.NotEqual(t, first, second)
	for _, id := range []string{first, second} {
		require.Empty(t, validation.IsDNS1123Label(id), id)
		require.True(t, strings.HasPrefix(id, "restic-ls-"), id)
	}
	_, err = E.UnwrapError(GenerateRunID(strings.Repeat("x", 60)))
	requireJobKind(t, err, KindInvalidInput)
}

func TestPreflightSecretPassesWithAllKeys(t *testing.T) {
	cs := fake.NewClientset(resticSecret(map[string][]byte{
		KeyResticPass: []byte("p"), KeyGCSProject: []byte("proj"), KeyGCSCredentials: []byte("{}"),
	}))
	_, err := E.UnwrapError(PreflightSecret(context.Background(), kube.Clients{Kube: cs}, testNS, testSecret)())
	require.NoError(t, err)
}

func TestPreflightSecretReportsEveryMissingKey(t *testing.T) {
	cs := fake.NewClientset(resticSecret(map[string][]byte{KeyResticPass: []byte("p"), KeyGCSProject: {}}))
	_, err := E.UnwrapError(PreflightSecret(context.Background(), kube.Clients{Kube: cs}, testNS, testSecret)())
	requireJobKind(t, err, KindSecret)
	require.Contains(t, err.Error(), KeyGCSProject)
	require.Contains(t, err.Error(), KeyGCSCredentials)
	require.NotContains(t, err.Error(), KeyResticPass)
}

func TestPreflightSecretFailsOnMissingSecret(t *testing.T) {
	cs := fake.NewClientset()
	_, err := E.UnwrapError(PreflightSecret(context.Background(), kube.Clients{Kube: cs}, testNS, testSecret)())
	je := requireJobKind(t, err, KindSecret)
	require.Equal(t, kube.ReasonNotFound, kube.Classify(je.Cause))
}

func buildJob(t *testing.T, spec Spec) batchv1.Job {
	t.Helper()
	job, err := E.UnwrapError(BuildJob(spec))
	require.NoError(t, err)
	return job
}

func TestBuildJobSetsLifecycleBounds(t *testing.T) {
	job := buildJob(t, baseSpec())
	require.Equal(t, testRunID, job.Name)
	require.Equal(t, testNS, job.Namespace)
	require.Equal(t, int32(0), *job.Spec.BackoffLimit)
	require.Equal(t, DefaultTTLSeconds, *job.Spec.TTLSecondsAfterFinished)
	require.Equal(t, int64(120), *job.Spec.ActiveDeadlineSeconds)
	require.Equal(t, corev1.RestartPolicyNever, job.Spec.Template.Spec.RestartPolicy)

	custom := buildJob(t, F.Pipe1(baseSpec(), SpecTTLSecondsLens.Set(5)))
	require.Equal(t, int32(5), *custom.Spec.TTLSecondsAfterFinished)
}

func TestBuildJobWiresContainerAndSecret(t *testing.T) {
	job := buildJob(t, baseSpec())
	pod := job.Spec.Template.Spec
	require.Len(t, pod.Containers, 1)
	ctr := pod.Containers[0]
	require.Equal(t, ContainerName, ctr.Name)
	require.Equal(t, DefaultImage, ctr.Image)
	require.Empty(t, ctr.Command)
	require.Equal(t, LsArgs("bucket-a", "latest", contentPath), ctr.Args)

	env := map[string]corev1.EnvVar{}
	for _, e := range ctr.Env {
		env[e.Name] = e
	}
	require.Equal(t, testSecret, env["RESTIC_PASSWORD"].ValueFrom.SecretKeyRef.Name)
	require.Equal(t, KeyResticPass, env["RESTIC_PASSWORD"].ValueFrom.SecretKeyRef.Key)
	require.Equal(t, KeyGCSProject, env["GOOGLE_PROJECT_ID"].ValueFrom.SecretKeyRef.Key)
	require.Equal(t, CredsMountFile, env["GOOGLE_APPLICATION_CREDENTIALS"].Value)

	require.Len(t, pod.Volumes, 1)
	require.Equal(t, CredsVolumeName, pod.Volumes[0].Name)
	require.Equal(t, testSecret, pod.Volumes[0].Secret.SecretName)
	require.Equal(t, KeyGCSCredentials, pod.Volumes[0].Secret.Items[0].Key)
	require.Equal(t, CredsVolumeName, pod.Volumes[0].Secret.Items[0].Path)
	require.Len(t, ctr.VolumeMounts, 1)
	require.Equal(t, CredsMountDir, ctr.VolumeMounts[0].MountPath)
	require.True(t, ctr.VolumeMounts[0].ReadOnly)

	for _, labels := range []map[string]string{job.Labels, job.Spec.Template.Labels} {
		require.Equal(t, LabelManagedByValue, labels[LabelManagedBy])
		require.Equal(t, LabelComponentValue, labels[LabelComponent])
		require.Equal(t, testRunID, labels[LabelRunID])
	}
}

func TestBuildJobAddsFixtureVolumesAndCommand(t *testing.T) {
	spec := F.Pipe3(
		baseSpec(),
		SpecCommandLens.Set([]string{"sh", "-c"}),
		SpecExtraVolumesLens.Set([]*corev1ac.VolumeApplyConfiguration{
			corev1ac.Volume().WithName("repo").WithEmptyDir(corev1ac.EmptyDirVolumeSource()),
		}),
		SpecExtraVolumeMountsLens.Set([]*corev1ac.VolumeMountApplyConfiguration{
			corev1ac.VolumeMount().WithName("repo").WithMountPath("/repo"),
		}),
	)
	job := buildJob(t, spec)
	pod := job.Spec.Template.Spec
	require.Equal(t, []string{"sh", "-c"}, pod.Containers[0].Command)
	require.Len(t, pod.Volumes, 2)
	require.Equal(t, "repo", pod.Volumes[1].Name)
	require.Len(t, pod.Containers[0].VolumeMounts, 2)
	require.Equal(t, "/repo", pod.Containers[0].VolumeMounts[1].MountPath)
}

func TestResticArgs(t *testing.T) {
	require.Equal(t,
		[]string{"-r", "gs:b:/", "--no-lock", "snapshots", "--json"},
		SnapshotsArgs("b"))
	require.Equal(t,
		[]string{"-r", "gs:b:/", "--no-lock", "ls", "--json", "latest", "/arangodump/x"},
		LsArgs("b", "latest", "/arangodump/x"))
}

func TestValidateSnapshotPath(t *testing.T) {
	for in, want := range map[string]string{
		contentPath:       contentPath,
		contentPath + "/": contentPath,
	} {
		got, err := E.UnwrapError(ValidateSnapshotPath(in))
		require.NoError(t, err, in)
		require.Equal(t, want, got)
	}
	for _, in := range []string{"", "/", "relative/path", "/bad$chars"} {
		_, err := E.UnwrapError(ValidateSnapshotPath(in))
		requireJobKind(t, err, KindInvalidInput)
	}
}

const snapshotsJSON = `[{"time":"2026-09-25T10:00:00Z","tree":"t1","paths":["/arangodump"],` +
	`"hostname":"h","id":"aaaa","short_id":"aaaa"}]`

func TestParseSnapshotsJSON(t *testing.T) {
	for _, in := range []string{"[]", snapshotsJSON, "\n" + snapshotsJSON + "\n"} {
		got, err := E.UnwrapError(ParseSnapshotsJSON([]byte(in)))
		require.NoError(t, err, in)
		require.Equal(t, strings.TrimSpace(in), string(got))
	}
	for _, in := range []string{"", "{}", "null", `"text"`, "42", snapshotsJSON[:20]} {
		_, err := E.UnwrapError(ParseSnapshotsJSON([]byte(in)))
		requireJobKind(t, err, KindMalformedOutput)
	}
}

const (
	lsHeader = `{"time":"2026-09-25T10:00:00Z","tree":"t1","paths":["/arangodump"],"hostname":"h",` +
		`"id":"aaaa","short_id":"aaaa","struct_type":"snapshot","message_type":"snapshot"}`
	lsDir = `{"name":"content","type":"dir","path":"/arangodump/content","mode":2147484141,` +
		`"struct_type":"node","message_type":"node"}`
	lsFile = `{"name":"ENCRYPTION","type":"file","path":"/arangodump/content/ENCRYPTION","size":1,` +
		`"struct_type":"node","message_type":"node"}`
	lsSibling = `{"name":"content_extra","type":"dir","path":"/arangodump/content_extra",` +
		`"struct_type":"node","message_type":"node"}`
)

func ndjson(lines ...string) []byte { return []byte(strings.Join(lines, "\n") + "\n") }

func TestFilterSnapshotPathsMatchesBoundaries(t *testing.T) {
	got, err := E.UnwrapError(FilterSnapshotPaths(ndjson(lsHeader, lsDir, lsFile, lsSibling), contentPath))
	require.NoError(t, err)
	require.Equal(t, []string{contentPath, "/arangodump/content/ENCRYPTION"}, got)
}

func TestFilterSnapshotPathsHeaderOnlyIsNotFound(t *testing.T) {
	_, err := E.UnwrapError(FilterSnapshotPaths(ndjson(lsHeader), contentPath))
	requireJobKind(t, err, KindPathNotFound)
}

func TestFilterSnapshotPathsRejectsMalformedStreams(t *testing.T) {
	for name, raw := range map[string][]byte{
		"no header":      ndjson(lsDir, lsFile),
		"truncated line": ndjson(lsHeader, lsDir, lsFile[:30]),
		"empty":          {},
		"oversized line": ndjson(lsHeader, `{"pad":"`+strings.Repeat("x", 2<<20)+`"}`),
		"null line":      ndjson(lsHeader, "null"),
		"header no id":   ndjson(`{"struct_type":"snapshot"}`, lsDir),
		"node no path":   ndjson(lsHeader, `{"name":"x","struct_type":"node"}`, lsDir),
		"unknown type":   ndjson(lsHeader, `{"struct_type":"summary","path":"/arangodump/content"}`, lsDir),
		"second header":  ndjson(lsHeader, lsDir, lsHeader),
	} {
		_, err := E.UnwrapError(FilterSnapshotPaths(raw, contentPath))
		requireJobKind(t, err, KindMalformedOutput)
		require.NotEmpty(t, name)
	}
}
