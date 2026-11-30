//go:build integration

package resticjob

import (
	"context"
	"fmt"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	E "github.com/IBM/fp-go/v2/either"
	F "github.com/IBM/fp-go/v2/function"
	"github.com/dictybase-docker/cluster-ops/internal/kube"
	"github.com/stretchr/testify/require"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/wait"
	corev1ac "k8s.io/client-go/applyconfigurations/core/v1"
)

const (
	itSecret  = "restic-it"
	itRepoPVC = "restic-it-repo"
	itBusybox = "busybox:1.36"
)

func itClients(t *testing.T) kube.Clients {
	t.Helper()
	clients, err := E.UnwrapError(kube.NewClients(os.Getenv("KUBECONFIG"), os.Getenv("KUBE_CONTEXT")))
	require.NoError(t, err)
	return clients
}

func itNamespace(t *testing.T, clients kube.Clients) string {
	t.Helper()
	ns := &corev1.Namespace{}
	ns.Name = fmt.Sprintf("resticjob-it-%d", time.Now().UnixNano())
	_, err := clients.Kube.CoreV1().Namespaces().Create(context.Background(), ns, metav1.CreateOptions{})
	require.NoError(t, err)
	t.Cleanup(func() {
		_ = clients.Kube.CoreV1().Namespaces().Delete(context.Background(), ns.Name, metav1.DeleteOptions{})
	})
	sec := &corev1.Secret{}
	sec.Name = itSecret
	sec.Data = map[string][]byte{
		KeyResticPass: []byte("it-pass"), KeyGCSProject: []byte("it"), KeyGCSCredentials: []byte("{}"),
	}
	_, err = clients.Kube.CoreV1().Secrets(ns.Name).Create(context.Background(), sec, metav1.CreateOptions{})
	require.NoError(t, err)
	return ns.Name
}

func itSpec(ns, image string, timeout time.Duration, command []string, args ...string) Spec {
	runID, err := E.UnwrapError(GenerateRunID("restic-it"))
	if err != nil {
		panic(err)
	}
	return F.Pipe7(
		Spec{},
		SpecNamespaceLens.Set(ns),
		SpecSecretNameLens.Set(itSecret),
		SpecImageLens.Set(image),
		SpecRunIDLens.Set(runID),
		SpecCommandLens.Set(command),
		SpecArgsLens.Set(args),
		SpecTimeoutLens.Set(timeout),
	)
}

func pollUntil(t *testing.T, timeout time.Duration, cond func(context.Context) (bool, error)) {
	t.Helper()
	require.NoError(t, wait.PollUntilContextTimeout(context.Background(), time.Second, timeout, true, cond))
}

func jobGone(clients kube.Clients, ns, name string) func(context.Context) (bool, error) {
	return func(ctx context.Context) (bool, error) {
		job, err := clients.Kube.BatchV1().Jobs(ns).Get(ctx, name, metav1.GetOptions{})
		return apierrors.IsNotFound(err) || (err == nil && job.DeletionTimestamp != nil), nil
	}
}

// seedRepository initializes a restic repository on the PVC and backs up
// /arangodump/mydb (with one ENCRYPTION file) into it.
func seedRepository(t *testing.T, clients kube.Clients, ns string) {
	t.Helper()
	ctx := context.Background()
	pvc := &corev1.PersistentVolumeClaim{}
	pvc.Name = itRepoPVC
	pvc.Spec.AccessModes = []corev1.PersistentVolumeAccessMode{corev1.ReadWriteOnce}
	pvc.Spec.Resources.Requests = corev1.ResourceList{corev1.ResourceStorage: resource.MustParse("1Gi")}
	_, err := clients.Kube.CoreV1().PersistentVolumeClaims(ns).Create(ctx, pvc, metav1.CreateOptions{})
	require.NoError(t, err)

	dumpMount := corev1.VolumeMount{Name: "dump", MountPath: "/arangodump"}
	repoMount := corev1.VolumeMount{Name: "repo", MountPath: "/repo"}
	initCtr := corev1.Container{
		Name: "seed", Image: itBusybox, ImagePullPolicy: corev1.PullIfNotPresent,
		Command: []string{"sh", "-c"}, Args: []string{"mkdir -p /arangodump/mydb && touch /arangodump/mydb/ENCRYPTION"},
		VolumeMounts: []corev1.VolumeMount{dumpMount},
	}
	resticCtr := corev1.Container{
		Name: "restic", Image: DefaultImage, ImagePullPolicy: corev1.PullIfNotPresent,
		Command: []string{"sh", "-c"},
		Args:    []string{"restic -r /repo init && restic -r /repo backup /arangodump/mydb"},
		Env: []corev1.EnvVar{{Name: "RESTIC_PASSWORD", ValueFrom: &corev1.EnvVarSource{
			SecretKeyRef: &corev1.SecretKeySelector{
				LocalObjectReference: corev1.LocalObjectReference{Name: itSecret}, Key: KeyResticPass,
			},
		}}},
		VolumeMounts: []corev1.VolumeMount{dumpMount, repoMount},
	}
	job := &batchv1.Job{}
	job.Name = "restic-it-seed"
	job.Spec.Template.Spec.RestartPolicy = corev1.RestartPolicyNever
	job.Spec.Template.Spec.InitContainers = []corev1.Container{initCtr}
	job.Spec.Template.Spec.Containers = []corev1.Container{resticCtr}
	job.Spec.Template.Spec.Volumes = []corev1.Volume{
		{Name: "dump", VolumeSource: corev1.VolumeSource{EmptyDir: &corev1.EmptyDirVolumeSource{}}},
		{Name: "repo", VolumeSource: corev1.VolumeSource{
			PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: itRepoPVC},
		}},
	}
	_, err = clients.Kube.BatchV1().Jobs(ns).Create(ctx, job, metav1.CreateOptions{})
	require.NoError(t, err)
	pollUntil(t, 3*time.Minute, func(ctx context.Context) (bool, error) {
		got, err := clients.Kube.BatchV1().Jobs(ns).Get(ctx, job.Name, metav1.GetOptions{})
		return err == nil && got.Status.Succeeded > 0, nil
	})
}

func withRepoVolume(spec Spec) Spec {
	return F.Pipe2(
		spec,
		SpecExtraVolumesLens.Set([]*corev1ac.VolumeApplyConfiguration{
			corev1ac.Volume().WithName("repo").WithPersistentVolumeClaim(
				corev1ac.PersistentVolumeClaimVolumeSource().WithClaimName(itRepoPVC)),
		}),
		SpecExtraVolumeMountsLens.Set([]*corev1ac.VolumeMountApplyConfiguration{
			corev1ac.VolumeMount().WithName("repo").WithMountPath("/repo"),
		}),
	)
}

func TestIntegrationRealResticOnPVC(t *testing.T) {
	clients := itClients(t)
	ns := itNamespace(t, clients)
	seedRepository(t, clients, ns)
	ctx := context.Background()
	logs := KubeLogReader(clients)

	snap := withRepoVolume(itSpec(ns, DefaultImage, 2*time.Minute, nil, "-r", "/repo", "--no-lock", "snapshots", "--json"))
	res, err := E.UnwrapError(ExecuteJob(ctx, clients, logs, snap)())
	require.NoError(t, err)
	arr, err := E.UnwrapError(ParseSnapshotsJSON(res.Stdout))
	require.NoError(t, err)
	require.Contains(t, string(arr), `"paths":["/arangodump/mydb"]`)

	ls := withRepoVolume(itSpec(ns, DefaultImage, 2*time.Minute, nil,
		"-r", "/repo", "--no-lock", "ls", "--json", "latest", "/arangodump/mydb"))
	res, err = E.UnwrapError(ExecuteJob(ctx, clients, logs, ls)())
	require.NoError(t, err)
	paths, err := E.UnwrapError(FilterSnapshotPaths(res.Stdout, "/arangodump/mydb"))
	require.NoError(t, err)
	require.Equal(t, []string{"/arangodump/mydb", "/arangodump/mydb/ENCRYPTION"}, paths)
}

func TestIntegrationConcurrentRunsStayIsolated(t *testing.T) {
	clients := itClients(t)
	ns := itNamespace(t, clients)
	specs := []Spec{
		itSpec(ns, itBusybox, time.Minute, []string{"sh", "-c"}, "echo one"),
		itSpec(ns, itBusybox, time.Minute, []string{"sh", "-c"}, "echo two"),
	}
	require.NotEqual(t, specs[0].RunID, specs[1].RunID)
	outs := make([]string, len(specs))
	var wg sync.WaitGroup
	for i, spec := range specs {
		wg.Go(func() {
			res, err := E.UnwrapError(ExecuteJob(context.Background(), clients, KubeLogReader(clients), spec)())
			require.NoError(t, err)
			outs[i] = strings.TrimSpace(string(res.Stdout))
		})
	}
	wg.Wait()
	require.Equal(t, []string{"one", "two"}, outs)
	for _, spec := range specs {
		pollUntil(t, 30*time.Second, jobGone(clients, ns, spec.RunID))
	}
}

func TestIntegrationMissingSecretFailsFast(t *testing.T) {
	clients := itClients(t)
	ns := itNamespace(t, clients)
	spec := F.Pipe1(
		itSpec(ns, itBusybox, 120*time.Second, []string{"sh", "-c"}, "echo never"),
		SpecSecretNameLens.Set("definitely-missing-secret"),
	)
	start := time.Now()
	_, err := E.UnwrapError(ExecuteJob(context.Background(), clients, KubeLogReader(clients), spec)())
	requireJobKind(t, err, KindPodConfig)
	require.Less(t, time.Since(start), 20*time.Second)
	pollUntil(t, 30*time.Second, jobGone(clients, ns, spec.RunID))
}

func TestIntegrationDeadlineAndTTLCleanup(t *testing.T) {
	clients := itClients(t)
	ns := itNamespace(t, clients)
	spec := F.Pipe2(
		itSpec(ns, itBusybox, 3*time.Second, []string{"sh", "-c"}, "sleep 60"),
		SpecTTLSecondsLens.Set(2),
		SpecImageLens.Set(itBusybox),
	)
	job, err := E.UnwrapError(BuildJob(spec))
	require.NoError(t, err)
	_, err = clients.Kube.BatchV1().Jobs(ns).Create(context.Background(), &job, metav1.CreateOptions{})
	require.NoError(t, err)

	pollUntil(t, time.Minute, func(ctx context.Context) (bool, error) {
		got, err := clients.Kube.BatchV1().Jobs(ns).Get(ctx, job.Name, metav1.GetOptions{})
		if err != nil {
			return false, nil
		}
		for _, c := range got.Status.Conditions {
			if c.Type == batchv1.JobFailed && c.Status == corev1.ConditionTrue && c.Reason == "DeadlineExceeded" {
				return true, nil
			}
		}
		return false, nil
	})
	pollUntil(t, time.Minute, jobGone(clients, ns, job.Name))
}
