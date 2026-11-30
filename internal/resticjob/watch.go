package resticjob

import (
	"context"
	"errors"
	"fmt"
	"io"
	"sync"

	A "github.com/IBM/fp-go/v2/array"
	E "github.com/IBM/fp-go/v2/either"
	F "github.com/IBM/fp-go/v2/function"
	IO "github.com/IBM/fp-go/v2/io"
	IOE "github.com/IBM/fp-go/v2/ioeither"
	N "github.com/IBM/fp-go/v2/number"
	L "github.com/IBM/fp-go/v2/optics/lens"
	O "github.com/IBM/fp-go/v2/option"
	P "github.com/IBM/fp-go/v2/predicate"
	R "github.com/IBM/fp-go/v2/record"
	"github.com/dictybase-docker/cluster-ops/internal/kube"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/util/wait"
	"k8s.io/apimachinery/pkg/watch"
	"k8s.io/client-go/tools/cache"
	watchtools "k8s.io/client-go/tools/watch"
)

// LogReader returns the output of one container.
type LogReader func(ctx context.Context, namespace, podName, containerName string) ([]byte, error)

// RunResult is a successful restic run. CleanupWarning reports a failed
// best-effort Job deletion; server-side TTL removes the Job later.
type RunResult struct {
	Stdout         []byte
	ExitCode       int
	CleanupWarning string
}

// run carries one execution through the pipeline.
type run struct {
	ctx      context.Context
	clients  kube.Clients
	readLogs LogReader
	spec     Spec
	job      *batchv1.Job
}

// observation is the terminal fact the watchers settled on: a pod whose
// restic container finished, or a classified error. fromJob marks a Job
// level failure that a terminated pod may still override.
type observation struct {
	pod     O.Option[*corev1.Pod]
	err     error
	fromJob bool
}

const jobNameLabel = "job-name"

// waitingKinds are the container waiting reasons that never recover with
// restartPolicy Never. ErrImagePull is not here: the kubelet retries it.
var waitingKinds = map[string]ErrorKind{
	"CreateContainerConfigError": KindPodConfig,
	"CreateContainerError":       KindPodConfig,
	"RunContainerError":          KindPodConfig,
	"InvalidImageName":           KindImagePull,
	"ImagePullBackOff":           KindImagePull,
	"ErrImageNeverPull":          KindImagePull,
}

var (
	runCtxLens = L.MakeLens(
		func(r run) context.Context { return r.ctx },
		func(r run, v context.Context) run { r.ctx = v; return r },
	)
	runClientsLens = L.MakeLens(
		func(r run) kube.Clients { return r.clients },
		func(r run, v kube.Clients) run { r.clients = v; return r },
	)
	runReadLogsLens = L.MakeLens(
		func(r run) LogReader { return r.readLogs },
		func(r run, v LogReader) run { r.readLogs = v; return r },
	)
	runSpecLens = L.MakeLens(
		func(r run) Spec { return r.spec },
		func(r run, v Spec) run { r.spec = v; return r },
	)
	runJobLens = L.MakeLens(
		func(r run) *batchv1.Job { return r.job },
		func(r run, v *batchv1.Job) run { r.job = v; return r },
	)

	obsPodLens = L.MakeLens(
		func(o observation) O.Option[*corev1.Pod] { return o.pod },
		func(o observation, v O.Option[*corev1.Pod]) observation { o.pod = v; return o },
	)
	obsErrLens = L.MakeLens(
		func(o observation) error { return o.err },
		func(o observation, v error) observation { o.err = v; return o },
	)
	obsFromJobLens = L.MakeLens(
		func(o observation) bool { return o.fromJob },
		func(o observation, v bool) observation { o.fromJob = v; return o },
	)

	resultStdoutLens = L.MakeLens(
		func(r RunResult) []byte { return r.Stdout },
		func(r RunResult, v []byte) RunResult { r.Stdout = v; return r },
	)
	resultCleanupLens = L.MakeLens(
		func(r RunResult) string { return r.CleanupWarning },
		func(r RunResult, v string) RunResult { r.CleanupWarning = v; return r },
	)

	jobErrJobNameLens = L.MakeLens(
		func(e JobError) string { return e.JobName },
		func(e JobError, v string) JobError { e.JobName = v; return e },
	)
	jobErrPodNameLens = L.MakeLens(
		func(e JobError) string { return e.PodName },
		func(e JobError, v string) JobError { e.PodName = v; return e },
	)
	jobErrReasonLens = L.MakeLens(
		func(e JobError) string { return e.Reason },
		func(e JobError, v string) JobError { e.Reason = v; return e },
	)
	jobErrLogsLens = L.MakeLens(
		func(e JobError) string { return e.Logs },
		func(e JobError, v string) JobError { e.Logs = v; return e },
	)
	jobErrCleanupLens = L.MakeLens(
		func(e JobError) string { return e.CleanupWarning },
		func(e JobError, v string) JobError { e.CleanupWarning = v; return e },
	)
	jobErrExitCodeLens = L.MakeLens(
		func(e JobError) int { return e.ExitCode },
		func(e JobError, v int) JobError { e.ExitCode = v; return e },
	)

	isResticStatus = F.Flow2(containerStatusName, F.Pipe1(ContainerName, P.IsStrictEqual[string]()))
	withinLogCap   = F.Flow2(A.Size[byte], N.LessThan(MaxLogBytes+1))
	isFailedTrue   = F.Pipe1(
		F.Flow2(conditionType, F.Pipe1(batchv1.JobFailed, P.IsStrictEqual[batchv1.JobConditionType]())),
		P.And(F.Flow2(conditionStatus, F.Pipe1(corev1.ConditionTrue, P.IsStrictEqual[corev1.ConditionStatus]()))),
	)
	isAuthError = F.Pipe1(apierrors.IsForbidden, P.Or(apierrors.IsUnauthorized))
	asJobError  = O.FromValidation(errors.AsType[*JobError])
)

func containerStatusName(s corev1.ContainerStatus) string { return s.Name }

func conditionStatus(c batchv1.JobCondition) corev1.ConditionStatus { return c.Status }

func conditionType(c batchv1.JobCondition) batchv1.JobConditionType { return c.Type }

func conditionReason(c batchv1.JobCondition) string { return c.Reason }

// ---------- observations ----------

func errObservation(err error) observation {
	return F.Pipe2(observation{}, obsPodLens.Set(O.None[*corev1.Pod]()), obsErrLens.Set(err))
}

func podObservation(pod *corev1.Pod) observation {
	return F.Pipe1(observation{}, obsPodLens.Set(O.Some(pod)))
}

func podError(kind ErrorKind, pod *corev1.Pod, reason string) error {
	je := F.Pipe3(
		JobError{},
		jobErrKindLens.Set(kind),
		jobErrPodNameLens.Set(pod.Name),
		jobErrReasonLens.Set(reason),
	)
	return &je
}

func resticStatus(pod *corev1.Pod) O.Option[corev1.ContainerStatus] {
	return F.Pipe1(pod.Status.ContainerStatuses, A.FindFirst(isResticStatus))
}

func terminatedState(s corev1.ContainerStatus) O.Option[corev1.ContainerStateTerminated] {
	return O.FromNillable2(s.State.Terminated)
}

func waitingReason(s corev1.ContainerStatus) O.Option[string] {
	return F.Pipe2(s.State.Waiting, O.FromNillable2[corev1.ContainerStateWaiting], O.Map(waitingStateReason))
}

func waitingStateReason(w corev1.ContainerStateWaiting) string { return w.Reason }

func terminatedExitCode(t corev1.ContainerStateTerminated) int { return int(t.ExitCode) }

// exitCodeOf is the restic container's exit code, 0 when it has none.
func exitCodeOf(pod *corev1.Pod) int {
	return F.Pipe4(
		pod,
		resticStatus,
		O.Chain(terminatedState),
		O.Map(terminatedExitCode),
		O.GetOrElse(F.Constant(0)),
	)
}

func hasTerminatedRestic(pod *corev1.Pod) bool {
	return F.Pipe2(pod, resticStatus, O.Fold(F.Constant(false), F.Flow2(terminatedState, O.IsSome)))
}

var (
	isFailedPhase   = F.Flow2(podPhase, F.Pipe1(corev1.PodFailed, P.IsStrictEqual[corev1.PodPhase]()))
	isTerminalPhase = F.Pipe1(
		isFailedPhase,
		P.Or(F.Flow2(podPhase, F.Pipe1(corev1.PodSucceeded, P.IsStrictEqual[corev1.PodPhase]()))),
	)
	// isSuccessfulPod: restic exited 0 and the pod did not fail.
	isSuccessfulPod = F.Pipe1(
		P.Not(isFailedPhase),
		P.And(F.Flow2(exitCodeOf, F.Pipe1(0, P.IsStrictEqual[int]()))),
	)
)

func podPhase(pod *corev1.Pod) corev1.PodPhase { return pod.Status.Phase }

func waitingObservation(pod *corev1.Pod, reason string) O.Option[observation] {
	return F.Pipe2(
		waitingKinds,
		R.Lookup[ErrorKind](reason),
		O.Map(F.Flow2(F.Bind23of3(podError)(pod, reason), errObservation)),
	)
}

func terminalWaiting(pod *corev1.Pod) O.Option[observation] {
	return F.Pipe3(
		pod,
		resticStatus,
		O.Chain(waitingReason),
		O.Chain(F.Bind1st(waitingObservation, pod)),
	)
}

func terminalPhase(pod *corev1.Pod) O.Option[observation] {
	return F.Pipe2(pod, O.FromPredicate(isTerminalPhase), O.Map(podObservation))
}

// controlledBy accepts only pods of the created Job: by controller UID when
// the API server assigned one, by the job-name label otherwise.
func controlledBy(job *batchv1.Job, pod *corev1.Pod) bool {
	return F.Pipe2(
		job.UID,
		O.FromPredicate(P.IsNonZero[types.UID]()),
		O.Fold(
			F.Nullary2(F.Constant(pod), F.Bind1st(hasJobNameLabel, job)),
			F.Constant1[types.UID](metav1.IsControlledBy(pod, job)),
		),
	)
}

func hasJobNameLabel(job *batchv1.Job, pod *corev1.Pod) bool {
	return F.Pipe2(
		pod.Labels,
		R.Lookup[string](jobNameLabel),
		O.Fold(F.Constant(false), F.Pipe1(job.Name, P.IsStrictEqual[string]())),
	)
}

func podDeleted(pod *corev1.Pod) observation {
	return errObservation(podError(KindPodDeleted, pod, "PodDeleted"))
}

// podEventObservation is the pod watch condition: a deleted pod or a
// classified pod of the created Job.
func podEventObservation(job *batchv1.Job, ev watch.Event) O.Option[observation] {
	pod, ok := ev.Object.(*corev1.Pod)
	switch {
	case !ok || !controlledBy(job, pod):
		return O.None[observation]()
	case ev.Type == watch.Deleted:
		return O.Some(podDeleted(pod))
	default:
		// A pod that finished, or one that can never start.
		return F.Pipe1(terminalPhase(pod), O.Alt(F.Nullary2(F.Constant(pod), terminalWaiting)))
	}
}

func jobFailedObservation(job *batchv1.Job, reason string) observation {
	je := F.Pipe3(
		JobError{},
		jobErrKindLens.Set(KindJobFailed),
		jobErrJobNameLens.Set(job.Name),
		jobErrReasonLens.Set(reason),
	)
	return F.Pipe2(observation{}, obsErrLens.Set(error(&je)), obsFromJobLens.Set(true))
}

// jobEventObservation is the Job watch condition: the Job was deleted or
// reports JobFailed=True (QuotaExceeded, DeadlineExceeded, ...).
func jobEventObservation(created *batchv1.Job, ev watch.Event) O.Option[observation] {
	job, ok := ev.Object.(*batchv1.Job)
	switch {
	case !ok || job.Name != created.Name || (created.UID != "" && job.UID != created.UID):
		return O.None[observation]()
	case ev.Type == watch.Deleted:
		return O.Some(jobFailedObservation(created, "JobDeleted"))
	default:
		return F.Pipe2(
			job.Status.Conditions,
			A.FindFirst(isFailedTrue),
			O.Map(F.Flow2(conditionReason, F.Bind1st(jobFailedObservation, created))),
		)
	}
}

// ---------- watchers ----------

// settler records the first observation and stops both watchers.
type settler struct {
	once   sync.Once
	obs    O.Option[observation]
	cancel context.CancelFunc
}

func (s *settler) settle(o observation) bool {
	s.once.Do(func() { s.obs = O.Some(o) })
	s.cancel()
	return true
}

func (s *settler) condition(classify func(watch.Event) O.Option[observation]) watchtools.ConditionFunc {
	return func(ev watch.Event) (bool, error) {
		return F.Pipe2(ev, classify, O.Fold(F.Constant(false), s.settle)), nil
	}
}

// guard settles on KindAuth when the API server rejects the credentials;
// the reflector would otherwise retry list/watch until the deadline.
func (s *settler) guard(err error) {
	if isAuthError(err) {
		s.settle(errObservation(NewJobError(KindAuth, err)))
	}
}

// inspect guards the Status of a streamed watch.Error event, which the
// reflector would otherwise only log and retry.
func (s *settler) inspect(ev watch.Event) (watch.Event, bool) {
	if ev.Type == watch.Error {
		s.guard(apierrors.FromObject(ev.Object))
	}
	return ev, true
}

// guardWatch applies guard to the watch call and inspect to its events.
func (s *settler) guardWatch(w watch.Interface, err error) (watch.Interface, error) {
	s.guard(err)
	if err != nil {
		return w, err
	}
	return watch.Filter(w, s.inspect), nil
}

// until runs one observer; an error other than the deadline or the
// cancellation settles the run, so it is never silently dropped.
func (s *settler) until(
	ctx context.Context, lw cache.ListerWatcher, obj runtime.Object, cond watchtools.ConditionFunc,
) {
	if _, err := watchtools.UntilWithSync(ctx, lw, obj, nil, cond); err != nil && !wait.Interrupted(err) {
		s.settle(errObservation(fmt.Errorf("watch %T: %w", obj, err)))
	}
}

func (s *settler) podListWatch(r run) cache.ListerWatcher {
	pods := runClientsLens.Get(r).Kube.CoreV1().Pods(SpecNamespaceLens.Get(runSpecLens.Get(r)))
	selector := jobNameLabel + "=" + runJobLens.Get(r).Name
	// The wrapper lets the reflector skip WatchList streaming when the
	// clientset does not support it (the fake clientset).
	return cache.ToListWatcherWithWatchListSemantics(&cache.ListWatch{
		ListWithContextFunc: func(ctx context.Context, opts metav1.ListOptions) (runtime.Object, error) {
			opts.LabelSelector = selector
			list, err := pods.List(ctx, opts)
			s.guard(err)
			return list, err
		},
		WatchFuncWithContext: func(ctx context.Context, opts metav1.ListOptions) (watch.Interface, error) {
			opts.LabelSelector = selector
			return s.guardWatch(pods.Watch(ctx, opts))
		},
	}, runClientsLens.Get(r).Kube)
}

func (s *settler) jobListWatch(r run) cache.ListerWatcher {
	jobs := runClientsLens.Get(r).Kube.BatchV1().Jobs(SpecNamespaceLens.Get(runSpecLens.Get(r)))
	selector := "metadata.name=" + runJobLens.Get(r).Name
	// The wrapper lets the reflector skip WatchList streaming when the
	// clientset does not support it (the fake clientset).
	return cache.ToListWatcherWithWatchListSemantics(&cache.ListWatch{
		ListWithContextFunc: func(ctx context.Context, opts metav1.ListOptions) (runtime.Object, error) {
			opts.FieldSelector = selector
			list, err := jobs.List(ctx, opts)
			s.guard(err)
			return list, err
		},
		WatchFuncWithContext: func(ctx context.Context, opts metav1.ListOptions) (watch.Interface, error) {
			opts.FieldSelector = selector
			return s.guardWatch(jobs.Watch(ctx, opts))
		},
	}, runClientsLens.Get(r).Kube)
}

// watchUntilSettled runs the Pod and Job observers in parallel and joins
// both before it returns. The first terminal fact wins and stops the other.
func watchUntilSettled(r run) O.Option[observation] {
	watchCtx, cancel := context.WithTimeout(runCtxLens.Get(r), jobTimeout(runSpecLens.Get(r)))
	defer cancel()
	s := &settler{cancel: cancel, obs: O.None[observation]()}
	job := runJobLens.Get(r)
	var wg sync.WaitGroup
	wg.Go(func() {
		s.until(watchCtx, s.podListWatch(r), &corev1.Pod{}, s.condition(F.Bind1st(podEventObservation, job)))
	})
	wg.Go(func() {
		s.until(watchCtx, s.jobListWatch(r), &batchv1.Job{}, s.condition(F.Bind1st(jobEventObservation, job)))
	})
	wg.Wait()
	return s.obs
}

// terminatedPod looks for a controlled pod whose restic container already
// exited; its exit code and logs beat a generic JobFailed.
func terminatedPod(r run) O.Option[*corev1.Pod] {
	job := runJobLens.Get(r)
	opts := metav1.ListOptions{}
	opts.LabelSelector = jobNameLabel + "=" + job.Name
	// A fresh, bounded context: the watch context is already done, and a
	// hung List must not block the cleanup that follows.
	listCtx, cancel := context.WithTimeout(context.WithoutCancel(runCtxLens.Get(r)), DefaultCleanupTimeout)
	defer cancel()
	list, err := runClientsLens.Get(r).Kube.CoreV1().Pods(job.Namespace).List(listCtx, opts)
	if err != nil {
		return O.None[*corev1.Pod]()
	}
	for i := range list.Items {
		if pod := &list.Items[i]; controlledBy(job, pod) && hasTerminatedRestic(pod) {
			return O.Some(pod)
		}
	}
	return O.None[*corev1.Pod]()
}

func preferTerminatedPod(r run, obs observation) observation {
	return F.Pipe2(terminatedPod(r), O.Map(podObservation), O.GetOrElse(F.Constant(obs)))
}

// arbitrate replaces a Job-level failure with the terminated pod, if any.
func arbitrate(r run, obs observation) observation {
	return F.Pipe1(
		obs,
		F.Pipe1(obsFromJobLens.Get, P.Fold(F.Identity[observation], F.Bind1st(preferTerminatedPod, r))),
	)
}

func deadlineError(r run) error {
	return NewJobError(KindTimeout, fmt.Errorf("no terminal state within %s", jobTimeout(runSpecLens.Get(r))))
}

func canceledError(r run, err error) error {
	return fmt.Errorf("restic Job %s: %w", runJobLens.Get(r).Name, err)
}

// unsettledError explains why no observation arrived: the caller canceled,
// or the Job deadline passed.
func unsettledError(r run) error {
	return F.Pipe2(
		runCtxLens.Get(r).Err(),
		O.FromPredicate(P.IsNonZero[error]()),
		O.Fold(F.Nullary2(F.Constant(r), deadlineError), F.Bind1st(canceledError, r)),
	)
}

// observe waits for the terminal observation of the created Job.
func observe(r run) IOE.IOEither[error, observation] {
	return IOE.FromIO[error](func() observation {
		return F.Pipe2(
			watchUntilSettled(r),
			O.Map(F.Bind1st(arbitrate, r)),
			O.GetOrElse(F.Nullary2(F.Constant(r), F.Flow2(unsettledError, errObservation))),
		)
	})
}

// ---------- collection ----------

func bytesToString(b []byte) string { return string(b) }

func readPodLogs(r run, pod *corev1.Pod) IOE.IOEither[error, []byte] {
	return IOE.TryCatchError(func() ([]byte, error) {
		logCtx, cancel := context.WithTimeout(runCtxLens.Get(r), DefaultLogTimeout)
		defer cancel()
		return runReadLogsLens.Get(r)(logCtx, pod.Namespace, pod.Name, ContainerName)
	})
}

// nonZeroExit keeps the exit code and the logs; a failed log read stays in
// Cause so the exit code is never lost.
func nonZeroExit(pod *corev1.Pod, logs E.Either[error, []byte]) error {
	je := F.Pipe6(
		JobError{},
		jobErrKindLens.Set(KindNonZeroExit),
		jobErrPodNameLens.Set(pod.Name),
		jobErrReasonLens.Set(pod.Status.Reason),
		jobErrExitCodeLens.Set(exitCodeOf(pod)),
		jobErrLogsLens.Set(F.Pipe1(logs, E.Fold(F.Constant1[error](""), bytesToString))),
		jobErrCauseLens.Set(E.ToError(logs)),
	)
	return &je
}

func newLogReadError(pod *corev1.Pod, err error) error {
	je := F.Pipe3(
		JobError{},
		jobErrKindLens.Set(KindLogRead),
		jobErrPodNameLens.Set(pod.Name),
		jobErrCauseLens.Set(err),
	)
	return &je
}

func jobErrorWithPod(pod *corev1.Pod, je *JobError) error {
	out := F.Pipe1(*je, jobErrPodNameLens.Set(pod.Name))
	return &out
}

// logReadError keeps a classified reader error (KindOversizedOutput) and
// classifies any other failure as KindLogRead.
func logReadError(pod *corev1.Pod, err error) error {
	return F.Pipe2(
		err,
		asJobError,
		O.Fold(F.Nullary2(F.Constant(err), F.Bind1st(newLogReadError, pod)), F.Bind1st(jobErrorWithPod, pod)),
	)
}

func oversizedError(pod *corev1.Pod, _ []byte) error {
	return podError(KindOversizedOutput, pod, fmt.Sprintf("more than %d bytes of output", MaxLogBytes))
}

func resultOf(stdout []byte) RunResult {
	return F.Pipe1(RunResult{}, resultStdoutLens.Set(stdout))
}

func successOutcome(pod *corev1.Pod, logs E.Either[error, []byte]) E.Either[error, RunResult] {
	return F.Pipe3(
		logs,
		E.MapLeft[[]byte](F.Bind1st(logReadError, pod)),
		E.Chain(E.FromPredicate(withinLogCap, F.Bind1st(oversizedError, pod))),
		E.Map[error](resultOf),
	)
}

func failedOutcome(pod *corev1.Pod, logs E.Either[error, []byte]) E.Either[error, RunResult] {
	return E.Left[RunResult](nonZeroExit(pod, logs))
}

// outcomeFor separates a successful run (exit 0, readable and bounded
// output) from a failed one (exit code and logs preserved).
func outcomeFor(pod *corev1.Pod, logs E.Either[error, []byte]) E.Either[error, RunResult] {
	return F.Pipe1(
		pod,
		F.Pipe1(isSuccessfulPod, P.Fold(F.Bind2nd(failedOutcome, logs), F.Bind2nd(successOutcome, logs))),
	)
}

func collectPod(r run, pod *corev1.Pod) IOE.IOEither[error, RunResult] {
	return F.Pipe1(readPodLogs(r, pod), IO.Map(F.Bind1st(outcomeFor, pod)))
}

func withJobName(r run, err error) error {
	return F.Pipe2(err, asJobError, O.Fold(F.Constant(err), F.Bind1st(jobErrorNamed, runJobLens.Get(r).Name)))
}

func jobErrorNamed(name string, je *JobError) error {
	out := F.Pipe1(*je, jobErrJobNameLens.Set(name))
	return &out
}

func collect(r run, obs observation) IOE.IOEither[error, RunResult] {
	return F.Pipe2(
		obsPodLens.Get(obs),
		O.Fold(F.Constant(IOE.Left[RunResult](obsErrLens.Get(obs))), F.Bind1st(collectPod, r)),
		IOE.MapLeft[RunResult](F.Bind1st(withJobName, r)),
	)
}

// ---------- cleanup ----------

// deleteJob is the best-effort client deletion on a fresh context, guarded
// by the created Job's UID. It returns a warning, empty on success or when
// the Job is already gone; server-side TTL is the second line of cleanup.
func deleteJob(r run) IO.IO[string] {
	return func() string {
		ctx, cancel := context.WithTimeout(context.Background(), DefaultCleanupTimeout)
		defer cancel()
		job := runJobLens.Get(r)
		policy := metav1.DeletePropagationBackground
		opts := metav1.DeleteOptions{}
		opts.PropagationPolicy = &policy
		if job.UID != "" {
			opts.Preconditions = metav1.NewUIDPreconditions(string(job.UID))
		}
		err := runClientsLens.Get(r).Kube.BatchV1().Jobs(job.Namespace).Delete(ctx, job.Name, opts)
		if err == nil || apierrors.IsNotFound(err) {
			return ""
		}
		return fmt.Sprintf(
			"could not delete Job %s/%s (the TTL controller removes it after %ds): %v",
			job.Namespace, job.Name, jobTTL(runSpecLens.Get(r)), err,
		)
	}
}

func jobErrorWithWarning(warning string, je *JobError) error {
	out := F.Pipe1(*je, jobErrCleanupLens.Set(warning))
	return &out
}

func errorWithWarning(warning string, err error) error {
	return F.Pipe2(err, asJobError, O.Fold(F.Constant(err), F.Bind1st(jobErrorWithWarning, warning)))
}

func attachWarning(warning string, res E.Either[error, RunResult]) E.Either[error, RunResult] {
	return F.Pipe1(res, E.BiMap(F.Bind1st(errorWithWarning, warning), resultCleanupLens.Set(warning)))
}

func cleanupAfter(r run, res E.Either[error, RunResult]) IO.IO[E.Either[error, RunResult]] {
	return F.Pipe1(deleteJob(r), IO.Map(F.Bind2nd(attachWarning, res)))
}

// ---------- entry points ----------

func postJob(r run, job batchv1.Job) IOE.IOEither[error, *batchv1.Job] {
	return F.Pipe1(
		IOE.TryCatchError(func() (*batchv1.Job, error) {
			return runClientsLens.Get(r).Kube.BatchV1().Jobs(job.Namespace).
				Create(runCtxLens.Get(r), &job, metav1.CreateOptions{})
		}),
		IOE.MapLeft[*batchv1.Job](F.Bind1st(createError, job.Name)),
	)
}

func createError(name string, err error) error {
	return fmt.Errorf("create restic Job %s: %w", name, err)
}

func createJob(r run) IOE.IOEither[error, *batchv1.Job] {
	return F.Pipe2(
		IOE.Of[error](runSpecLens.Get(r)),
		IOE.ChainEitherK(BuildJob),
		IOE.Chain(F.Bind1st(postJob, r)),
	)
}

// superviseRun observes the Job, collects the outcome, and always runs
// the cleanup, which only adds a warning to the outcome.
func superviseRun(r run) IOE.IOEither[error, RunResult] {
	return F.Pipe2(
		observe(r),
		IOE.Chain(F.Bind1st(collect, r)),
		IO.Chain(F.Bind1st(cleanupAfter, r)),
	)
}

func newRun(ctx context.Context, clients kube.Clients, readLogs LogReader, spec Spec) run {
	return F.Pipe4(
		run{},
		runCtxLens.Set(ctx),
		runClientsLens.Set(clients),
		runReadLogsLens.Set(readLogs),
		runSpecLens.Set(spec),
	)
}

// ExecuteJob creates the Job, watches it until a terminal state, reads the
// restic output, and deletes the Job. It skips PreflightSecret, so callers
// (and tests) can observe CreateContainerConfigError.
func ExecuteJob(
	ctx context.Context, clients kube.Clients, readLogs LogReader, spec Spec,
) IOE.IOEither[error, RunResult] {
	return F.Pipe2(
		IOE.Of[error](newRun(ctx, clients, readLogs, spec)),
		IOE.Bind(runJobLens.Set, createJob),
		IOE.Chain(superviseRun),
	)
}

// RunAndCollect checks the restic Secret, then runs ExecuteJob.
func RunAndCollect(
	ctx context.Context, clients kube.Clients, readLogs LogReader, spec Spec,
) IOE.IOEither[error, RunResult] {
	return F.Pipe1(
		PreflightSecret(ctx, clients, SpecNamespaceLens.Get(spec), SpecSecretNameLens.Get(spec)),
		IOE.Chain(F.Constant1[struct{}](ExecuteJob(ctx, clients, readLogs, spec))),
	)
}

func oversizedLogError(_ []byte) error {
	return NewJobError(KindOversizedOutput, fmt.Errorf("more than %d bytes of output", MaxLogBytes))
}

// boundedRead reads one byte past MaxLogBytes, so a truncated stream fails
// with KindOversizedOutput instead of passing as complete output.
func boundedRead(r io.Reader) ([]byte, error) {
	buf, err := io.ReadAll(io.LimitReader(r, MaxLogBytes+1))
	return E.UnwrapError(F.Pipe1(
		E.TryCatchError(buf, err),
		E.Chain(E.FromPredicate(withinLogCap, oversizedLogError)),
	))
}

func readKubeLogs(clients kube.Clients, ctx context.Context, ns, pod, container string) ([]byte, error) {
	logCtx, cancel := context.WithTimeout(ctx, DefaultLogTimeout)
	defer cancel()
	opts := &corev1.PodLogOptions{}
	opts.Container = container
	stream, err := clients.Kube.CoreV1().Pods(ns).GetLogs(pod, opts).Stream(logCtx)
	if err != nil {
		return nil, err
	}
	defer stream.Close()
	return boundedRead(stream)
}

// KubeLogReader streams the container log through the API server under
// DefaultLogTimeout and fails with KindOversizedOutput past MaxLogBytes.
func KubeLogReader(clients kube.Clients) LogReader {
	return func(ctx context.Context, ns, pod, container string) ([]byte, error) {
		return readKubeLogs(clients, ctx, ns, pod, container)
	}
}
