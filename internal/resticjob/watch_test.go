package resticjob

import (
	"context"
	"errors"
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
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/watch"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"
)

const jobUID = types.UID("job-uid-1")

// watchHarness wraps a fake clientset: it stamps a UID on the created Job,
// runs onCreate synchronously inside the create reactor (so objects added
// there are part of the watchers' initial List), and records deletions.
type watchHarness struct {
	cs        *fake.Clientset
	created   chan *batchv1.Job
	onCreate  func(job *batchv1.Job)
	deleteErr error

	mu      sync.Mutex
	deletes []metav1.DeleteOptions
}

func newWatchHarness(t *testing.T) *watchHarness {
	t.Helper()
	h := &watchHarness{cs: fake.NewClientset(), created: make(chan *batchv1.Job, 1)}
	h.cs.PrependReactor("create", "jobs", func(action k8stesting.Action) (bool, runtime.Object, error) {
		job, ok := action.(k8stesting.CreateAction).GetObject().(*batchv1.Job)
		require.True(t, ok)
		job.UID = jobUID
		if h.onCreate != nil {
			h.onCreate(job)
		}
		h.created <- job.DeepCopy()
		return false, nil, nil
	})
	h.cs.PrependReactor("delete", "jobs", func(action k8stesting.Action) (bool, runtime.Object, error) {
		del, ok := action.(k8stesting.DeleteActionImpl)
		require.True(t, ok)
		h.mu.Lock()
		h.deletes = append(h.deletes, del.DeleteOptions)
		h.mu.Unlock()
		return h.deleteErr != nil, nil, h.deleteErr
	})
	return h
}

func (h *watchHarness) clients() kube.Clients { return kube.Clients{Kube: h.cs} }

func (h *watchHarness) awaitJob(t *testing.T) *batchv1.Job {
	t.Helper()
	select {
	case job := <-h.created:
		return job
	case <-time.After(5 * time.Second):
		t.Fatal("job was never created")
		return nil
	}
}

func (h *watchHarness) requireDeleted(t *testing.T) {
	t.Helper()
	h.mu.Lock()
	defer h.mu.Unlock()
	require.Len(t, h.deletes, 1, "the Job must be deleted exactly once")
	opts := h.deletes[0]
	require.NotNil(t, opts.PropagationPolicy)
	require.Equal(t, metav1.DeletePropagationBackground, *opts.PropagationPolicy)
	require.NotNil(t, opts.Preconditions)
	require.Equal(t, jobUID, *opts.Preconditions.UID)
}

func (h *watchHarness) execute(t *testing.T, ctx context.Context, logs LogReader) (RunResult, error) {
	t.Helper()
	return E.Unwrap(ExecuteJob(ctx, h.clients(), logs, F.Pipe1(baseSpec(), SpecTimeoutLens.Set(30*time.Second)))())
}

func (h *watchHarness) addPod(t *testing.T, pod *corev1.Pod) {
	t.Helper()
	_, err := h.cs.CoreV1().Pods(testNS).Create(context.Background(), pod, metav1.CreateOptions{})
	require.NoError(t, err)
}

func (h *watchHarness) updatePod(t *testing.T, pod *corev1.Pod) {
	t.Helper()
	_, err := h.cs.CoreV1().Pods(testNS).Update(context.Background(), pod, metav1.UpdateOptions{})
	require.NoError(t, err)
}

// jobPod is a pod the Job controller would create for job.
func jobPod(job *batchv1.Job, name string) *corev1.Pod {
	pod := &corev1.Pod{}
	pod.Name = name
	pod.Namespace = job.Namespace
	pod.Labels = map[string]string{"job-name": job.Name}
	pod.OwnerReferences = []metav1.OwnerReference{
		*metav1.NewControllerRef(job, batchv1.SchemeGroupVersion.WithKind("Job")),
	}
	pod.Status.Phase = corev1.PodPending
	return pod
}

func withPhase(pod *corev1.Pod, phase corev1.PodPhase) *corev1.Pod {
	out := pod.DeepCopy()
	out.Status.Phase = phase
	return out
}

func withState(pod *corev1.Pod, phase corev1.PodPhase, state corev1.ContainerState) *corev1.Pod {
	out := withPhase(pod, phase)
	status := corev1.ContainerStatus{}
	status.Name = ContainerName
	status.State = state
	out.Status.ContainerStatuses = []corev1.ContainerStatus{status}
	return out
}

func terminated(pod *corev1.Pod, phase corev1.PodPhase, code int32) *corev1.Pod {
	state := corev1.ContainerState{}
	state.Terminated = &corev1.ContainerStateTerminated{}
	state.Terminated.ExitCode = code
	return withState(pod, phase, state)
}

func waiting(pod *corev1.Pod, reason string) *corev1.Pod {
	state := corev1.ContainerState{}
	state.Waiting = &corev1.ContainerStateWaiting{}
	state.Waiting.Reason = reason
	return withState(pod, corev1.PodPending, state)
}

func staticLogs(out string, err error) LogReader {
	return func(context.Context, string, string, string) ([]byte, error) {
		return []byte(out), err
	}
}

func TestExecuteJobReadsCompletedPodFromInitialList(t *testing.T) {
	h := newWatchHarness(t)
	h.onCreate = func(job *batchv1.Job) {
		require.NoError(t, h.cs.Tracker().Add(terminated(jobPod(job, "p1"), corev1.PodSucceeded, 0)))
	}
	res, err := h.execute(t, context.Background(), staticLogs("[]", nil))
	require.NoError(t, err)
	require.Equal(t, "[]", string(res.Stdout))
	require.Equal(t, 0, res.ExitCode)
	h.requireDeleted(t)
}

func TestExecuteJobFollowsPhaseTransitions(t *testing.T) {
	h := newWatchHarness(t)
	go func() {
		job := h.awaitJob(t)
		pod := jobPod(job, "p1")
		h.addPod(t, pod)
		time.Sleep(50 * time.Millisecond)
		h.updatePod(t, withPhase(pod, corev1.PodRunning))
		time.Sleep(50 * time.Millisecond)
		h.updatePod(t, terminated(pod, corev1.PodSucceeded, 0))
	}()
	res, err := h.execute(t, context.Background(), staticLogs("out", nil))
	require.NoError(t, err)
	require.Equal(t, "out", string(res.Stdout))
	h.requireDeleted(t)
}

func TestExecuteJobIgnoresForeignPod(t *testing.T) {
	h := newWatchHarness(t)
	h.onCreate = func(job *batchv1.Job) {
		foreign := terminated(jobPod(job, "foreign"), corev1.PodSucceeded, 0)
		foreign.OwnerReferences[0].UID = "other-uid"
		require.NoError(t, h.cs.Tracker().Add(foreign))
	}
	go func() {
		job := h.awaitJob(t)
		time.Sleep(100 * time.Millisecond)
		h.addPod(t, terminated(jobPod(job, "mine"), corev1.PodFailed, 2))
	}()
	logs := func(_ context.Context, _, pod, _ string) ([]byte, error) { return []byte("logs of " + pod), nil }
	_, err := h.execute(t, context.Background(), logs)
	je := requireJobKind(t, err, KindNonZeroExit)
	require.Equal(t, 2, je.ExitCode)
	require.Equal(t, "mine", je.PodName)
	require.Equal(t, "logs of mine", je.Logs)
}

func TestExecuteJobFailsFastOnConfigError(t *testing.T) {
	h := newWatchHarness(t)
	h.onCreate = func(job *batchv1.Job) {
		require.NoError(t, h.cs.Tracker().Add(waiting(jobPod(job, "p1"), "CreateContainerConfigError")))
	}
	start := time.Now()
	_, err := h.execute(t, context.Background(), staticLogs("", nil))
	je := requireJobKind(t, err, KindPodConfig)
	require.Equal(t, "CreateContainerConfigError", je.Reason)
	require.Less(t, time.Since(start), time.Second)
	h.requireDeleted(t)
}

func TestExecuteJobClassifiesImagePull(t *testing.T) {
	for _, reason := range []string{"ImagePullBackOff", "InvalidImageName"} {
		h := newWatchHarness(t)
		h.onCreate = func(job *batchv1.Job) {
			require.NoError(t, h.cs.Tracker().Add(waiting(jobPod(job, "p1"), reason)))
		}
		_, err := h.execute(t, context.Background(), staticLogs("", nil))
		je := requireJobKind(t, err, KindImagePull)
		require.Equal(t, reason, je.Reason)
	}

	h := newWatchHarness(t)
	go func() {
		job := h.awaitJob(t)
		pod := waiting(jobPod(job, "p1"), "ErrImagePull")
		h.addPod(t, pod)
		time.Sleep(100 * time.Millisecond)
		h.updatePod(t, terminated(pod, corev1.PodSucceeded, 0))
	}()
	_, err := h.execute(t, context.Background(), staticLogs("ok", nil))
	require.NoError(t, err, "ErrImagePull is transient")
}

func TestExecuteJobFailsOnPodDeletion(t *testing.T) {
	h := newWatchHarness(t)
	go func() {
		job := h.awaitJob(t)
		h.addPod(t, withPhase(jobPod(job, "p1"), corev1.PodRunning))
		time.Sleep(100 * time.Millisecond)
		require.NoError(t, h.cs.CoreV1().Pods(testNS).Delete(context.Background(), "p1", metav1.DeleteOptions{}))
	}()
	_, err := h.execute(t, context.Background(), staticLogs("", nil))
	requireJobKind(t, err, KindPodDeleted)
	h.requireDeleted(t)
}

func TestExecuteJobFailsFastOnForbiddenList(t *testing.T) {
	for _, resource := range []string{"pods", "jobs"} {
		h := newWatchHarness(t)
		h.cs.PrependReactor("list", resource, func(k8stesting.Action) (bool, runtime.Object, error) {
			return true, nil, apierrors.NewForbidden(schema.GroupResource{Resource: resource}, "", errors.New("rbac"))
		})
		start := time.Now()
		_, err := h.execute(t, context.Background(), staticLogs("", nil))
		requireJobKind(t, err, KindAuth)
		require.Less(t, time.Since(start), 3*time.Second, resource)
	}
}

func TestExecuteJobFailsFastOnUnauthorizedWatch(t *testing.T) {
	h := newWatchHarness(t)
	h.cs.PrependWatchReactor("pods", func(k8stesting.Action) (bool, watch.Interface, error) {
		return true, nil, apierrors.NewUnauthorized("expired token")
	})
	_, err := h.execute(t, context.Background(), staticLogs("", nil))
	requireJobKind(t, err, KindAuth)
}

func TestExecuteJobSurvivesWatchDisconnect(t *testing.T) {
	h := newWatchHarness(t)
	var once sync.Once
	h.cs.PrependWatchReactor("pods", func(k8stesting.Action) (bool, watch.Interface, error) {
		handled := false
		var fw *watch.FakeWatcher
		once.Do(func() {
			handled = true
			fw = watch.NewFake()
			time.AfterFunc(100*time.Millisecond, fw.Stop)
		})
		return handled, fw, nil
	})
	go func() {
		job := h.awaitJob(t)
		time.Sleep(300 * time.Millisecond)
		h.addPod(t, terminated(jobPod(job, "p1"), corev1.PodSucceeded, 0))
	}()
	res, err := h.execute(t, context.Background(), staticLogs("after reconnect", nil))
	require.NoError(t, err)
	require.Equal(t, "after reconnect", string(res.Stdout))
}

func failJob(t *testing.T, h *watchHarness, job *batchv1.Job, reason string) {
	t.Helper()
	failed := job.DeepCopy()
	cond := batchv1.JobCondition{}
	cond.Type = batchv1.JobFailed
	cond.Status = corev1.ConditionTrue
	cond.Reason = reason
	failed.Status.Conditions = []batchv1.JobCondition{cond}
	_, err := h.cs.BatchV1().Jobs(testNS).UpdateStatus(context.Background(), failed, metav1.UpdateOptions{})
	require.NoError(t, err)
}

func TestExecuteJobFailsOnJobFailedWithoutPods(t *testing.T) {
	h := newWatchHarness(t)
	go func() {
		job := h.awaitJob(t)
		time.Sleep(100 * time.Millisecond)
		failJob(t, h, job, "QuotaExceeded")
	}()
	_, err := h.execute(t, context.Background(), staticLogs("", nil))
	je := requireJobKind(t, err, KindJobFailed)
	require.Equal(t, "QuotaExceeded", je.Reason)
	h.requireDeleted(t)
}

func TestExecuteJobPrefersTerminatedPodOverJobFailed(t *testing.T) {
	h := newWatchHarness(t)
	h.onCreate = func(job *batchv1.Job) {
		// Phase still Running: only the container state shows the exit.
		require.NoError(t, h.cs.Tracker().Add(terminated(jobPod(job, "p1"), corev1.PodRunning, 3)))
	}
	go func() {
		job := h.awaitJob(t)
		time.Sleep(100 * time.Millisecond)
		failJob(t, h, job, "DeadlineExceeded")
	}()
	_, err := h.execute(t, context.Background(), staticLogs("Fatal: wrong password", nil))
	je := requireJobKind(t, err, KindNonZeroExit)
	require.Equal(t, 3, je.ExitCode)
	require.Equal(t, "Fatal: wrong password", je.Logs)
}

func runTerminated(
	t *testing.T, phase corev1.PodPhase, code int32, logs LogReader, deleteErr error,
) (RunResult, error) {
	t.Helper()
	h := newWatchHarness(t)
	h.deleteErr = deleteErr
	h.onCreate = func(job *batchv1.Job) {
		require.NoError(t, h.cs.Tracker().Add(terminated(jobPod(job, "p1"), phase, code)))
	}
	return h.execute(t, context.Background(), logs)
}

func TestExecuteJobSeparatesOutcomes(t *testing.T) {
	_, err := runTerminated(t, corev1.PodFailed, 3, staticLogs("Fatal: wrong password", nil), nil)
	je := requireJobKind(t, err, KindNonZeroExit)
	require.Equal(t, 3, je.ExitCode)
	require.Equal(t, "Fatal: wrong password", je.Logs)

	_, err = runTerminated(t, corev1.PodFailed, 3, staticLogs("", errors.New("logs gone")), nil)
	je = requireJobKind(t, err, KindNonZeroExit)
	require.Equal(t, 3, je.ExitCode)
	require.ErrorContains(t, je.Cause, "logs gone")

	_, err = runTerminated(t, corev1.PodSucceeded, 0, staticLogs("", errors.New("logs gone")), nil)
	je = requireJobKind(t, err, KindLogRead)
	require.Equal(t, 0, je.ExitCode)

	_, err = runTerminated(t, corev1.PodSucceeded, 0, staticLogs(strings.Repeat("x", MaxLogBytes+1), nil), nil)
	requireJobKind(t, err, KindOversizedOutput)
}

func TestExecuteJobKeepsOutcomeWhenCleanupFails(t *testing.T) {
	boom := errors.New("apiserver down")
	res, err := runTerminated(t, corev1.PodSucceeded, 0, staticLogs("[]", nil), boom)
	require.NoError(t, err)
	require.Equal(t, "[]", string(res.Stdout))
	require.Contains(t, res.CleanupWarning, "apiserver down")

	_, err = runTerminated(t, corev1.PodFailed, 3, staticLogs("Fatal", nil), boom)
	je := requireJobKind(t, err, KindNonZeroExit)
	require.Equal(t, 3, je.ExitCode)
	require.Contains(t, je.CleanupWarning, "apiserver down")
}

func TestExecuteJobCleansUpOnCancel(t *testing.T) {
	h := newWatchHarness(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		job := h.awaitJob(t)
		h.addPod(t, withPhase(jobPod(job, "p1"), corev1.PodRunning))
		time.Sleep(200 * time.Millisecond)
		cancel()
	}()
	_, err := h.execute(t, ctx, staticLogs("", nil))
	require.ErrorIs(t, err, context.Canceled)
	h.requireDeleted(t)
}

func TestRunAndCollectRunsPreflightFirst(t *testing.T) {
	h := newWatchHarness(t)
	_, err := E.Unwrap(RunAndCollect(context.Background(), h.clients(), staticLogs("", nil), baseSpec())())
	requireJobKind(t, err, KindSecret)
	require.Empty(t, h.created, "no Job may be created when the Secret preflight fails")
}

func TestExecuteJobFailsFastOnForbiddenWatchEvent(t *testing.T) {
	h := newWatchHarness(t)
	var once sync.Once
	h.cs.PrependWatchReactor("pods", func(k8stesting.Action) (bool, watch.Interface, error) {
		handled := false
		var fw *watch.FakeWatcher
		once.Do(func() {
			handled = true
			fw = watch.NewFake()
			forbidden := apierrors.NewForbidden(schema.GroupResource{Resource: "pods"}, "", errors.New("rbac"))
			time.AfterFunc(50*time.Millisecond, func() { fw.Error(&forbidden.ErrStatus) })
		})
		return handled, fw, nil
	})
	start := time.Now()
	_, err := h.execute(t, context.Background(), staticLogs("", nil))
	requireJobKind(t, err, KindAuth)
	require.Less(t, time.Since(start), 3*time.Second)
}

func TestExecuteJobKeepsOversizedKindFromLogReader(t *testing.T) {
	oversized := NewJobError(KindOversizedOutput, errors.New("too much"))
	_, err := runTerminated(t, corev1.PodSucceeded, 0, staticLogs("", oversized), nil)
	requireJobKind(t, err, KindOversizedOutput)
}

func TestBoundedReadRejectsOversizedStream(t *testing.T) {
	got, err := boundedRead(strings.NewReader(strings.Repeat("x", MaxLogBytes)))
	require.NoError(t, err)
	require.Len(t, got, MaxLogBytes)
	_, err = boundedRead(strings.NewReader(strings.Repeat("x", MaxLogBytes+1)))
	requireJobKind(t, err, KindOversizedOutput)
}
