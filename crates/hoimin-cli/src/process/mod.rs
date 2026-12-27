//! Owns each child process lifecycle, resource supervision and output collection.
//!
//! Once polled, [`ProcessHandler::run`] starts an owned Tokio task. Dropping the
//! waiting future detaches that task; it neither requests cancellation nor proves
//! that the child, supervisor or output work has finished. Keep the runtime alive
//! for that work to progress. Retain a [`ProcessCancellation`] clone to request
//! termination, and a handler clone to observe shutdown when the waiter is gone.
//!
//! Cancellation requests, lifecycle results, drain evidence and backend release
//! serve different purposes. [`ProcessHandler::drain_for_shutdown`] observes
//! tracked activity, releases managed environments, then attempts backend close. It does not
//! stop dispatch or send cancellation requests. The caller must coordinate new
//! dispatch and in-flight setup: an idle observation cannot prevent later work.
//! A successful process result alone does not prove tree quiescence on every
//! backend. [`ProcessDrainReport`] records the available evidence separately from
//! close errors and from whether output collection produced usable data.
//!
//! The drain budget is shared by activity observation and waiting for backend
//! close. The shell passes the remaining time from its existing absolute shutdown
//! deadline. A timed-out close wait can leave blocking cleanup running with its
//! backend ownership; it does not revoke already-observed drain evidence.
//!
//! See [`crate::shell`] for dispatch/completion acceptance and workspace cleanup
//! admission, and the [development guide] for deadline invariants. Local tests
//! cover detached callers and drain/close evidence; `tests/process_handler.rs`
//! covers cancellation, descendant cleanup and backend-specific limits. These
//! contracts do not extend a backend's descendant-tracking guarantees.
//!
//! [development guide]: https://github.com/HayaoSuzuki/hoimin/blob/main/docs/development/guides/contributing.md#shutdown-deadline-invariants

mod blocking;
mod environment;
mod output;
mod root;

pub use environment::{DisposalIssue, EnvironmentIssue};

use std::borrow::Borrow;
use std::collections::BTreeMap;
use std::ffi::OsString;
use std::future::Future;
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use camino::Utf8PathBuf;
use hoimin_core::{
    CommandArg, EffectFailed, EffectFailure, EffectId, OutputSpoolRef,
    PROCESS_OUTPUT_CLOSE_TIMEOUT_CODE, ProcessFinished, ProcessOutputState, ProcessTermination,
    RunProcess, contract_ensure,
};
#[cfg(test)]
use tokio::process::Child;
use tokio::process::Command;
use tokio::sync::Notify;
use tracing::Instrument;
use uuid::Uuid;

use crate::resource::{
    GroupSignalAuthority, ProcessSupervisor, ResourceBackend, ResourceError, root_is_unwaitable,
};
use crate::workspace::{CommandEnvironment, DiskWriteBudget, WorkspaceError};
use blocking::BlockingOwner;
pub(crate) use root::OwnedRoot;

const POST_TERMINATION_GRACE: Duration = Duration::from_secs(1);
const PROCESS_TREE_QUIESCENCE_GRACE: Duration = Duration::from_millis(250);
pub(crate) const PROCESS_RUN_DEADLINE_BEFORE_SPAWN: &str = "process.deadline.before_spawn";

fn check_run_deadline(
    id: EffectId,
    deadline: Option<tokio::time::Instant>,
) -> Result<(), EffectFailed> {
    if deadline.is_some_and(|cutoff| tokio::time::Instant::now() >= cutoff) {
        Err(EffectFailed::other(
            id,
            PROCESS_RUN_DEADLINE_BEFORE_SPAWN,
            "run deadline expired before process spawn",
        ))
    } else {
        Ok(())
    }
}

#[derive(Debug, Eq, PartialEq)]
enum ProcessSelection<T> {
    Cancelled,
    Timeout,
    Exited(T),
}

/// A shared, one-way termination request for a process lifecycle.
///
/// Clones share the request state. Dropping a token does not cancel the process.
#[derive(Clone, Debug)]
pub struct ProcessCancellation {
    state: Arc<CancellationState>,
}

#[derive(Clone, Debug)]
pub(crate) struct ProcessStartGate {
    state: Arc<StartGateState>,
}

#[derive(Debug)]
struct StartGateState {
    cancelled: AtomicBool,
    notify: Notify,
    spawn_gate: Mutex<()>,
    #[cfg(test)]
    supervisor_drop: std::sync::OnceLock<Arc<blocking::DropPause>>,
}

impl ProcessStartGate {
    pub(crate) fn new() -> Self {
        Self {
            state: Arc::new(StartGateState {
                cancelled: AtomicBool::new(false),
                notify: Notify::new(),
                spawn_gate: Mutex::new(()),
                #[cfg(test)]
                supervisor_drop: std::sync::OnceLock::new(),
            }),
        }
    }

    pub(crate) fn cancel(&self) {
        let _spawn = self.begin_spawn();
        if !self.state.cancelled.swap(true, Ordering::AcqRel) {
            self.state.notify.notify_waiters();
        }
    }

    #[cfg(test)]
    pub(crate) fn spawn_gate_held_for_tests(&self) -> bool {
        matches!(
            self.state.spawn_gate.try_lock(),
            Err(std::sync::TryLockError::WouldBlock)
        )
    }

    #[cfg(test)]
    pub(crate) fn cancel_under_held_spawn_gate_for_tests(&self) {
        assert!(self.state.spawn_gate.try_lock().is_err());
        self.state.cancelled.store(true, Ordering::Release);
        self.state.notify.notify_waiters();
    }

    pub(crate) async fn cancelled(&self) {
        loop {
            let notified = self.state.notify.notified();
            if self.is_cancelled() {
                return;
            }
            notified.await;
        }
    }

    pub(crate) fn is_cancelled(&self) -> bool {
        self.state.cancelled.load(Ordering::Acquire)
    }

    pub(crate) fn begin_spawn(&self) -> std::sync::MutexGuard<'_, ()> {
        self.state
            .spawn_gate
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }
}

#[derive(Debug)]
struct CancellationState {
    cancelled: AtomicBool,
    notify: Notify,
    spawn_gate: Mutex<()>,
}

impl ProcessCancellation {
    #[must_use]
    pub fn new() -> Self {
        Self {
            state: Arc::new(CancellationState {
                cancelled: AtomicBool::new(false),
                notify: Notify::new(),
                spawn_gate: Mutex::new(()),
            }),
        }
    }

    /// Requests cancellation for every request using this token; repeated calls are harmless.
    ///
    /// Coordinates with the spawn boundary, but does not wait for termination,
    /// root reap, supervisor cleanup or output collection. Await the run result
    /// and, when shutting down, inspect [`ProcessHandler::drain_for_shutdown`].
    pub fn cancel(&self) {
        let _spawn = self
            .state
            .spawn_gate
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !self.state.cancelled.swap(true, Ordering::AcqRel) {
            self.state.notify.notify_waiters();
        }
    }

    pub(crate) async fn cancelled(&self) {
        loop {
            let notified = self.state.notify.notified();
            if self.state.cancelled.load(Ordering::Acquire) {
                return;
            }
            notified.await;
        }
    }

    pub(crate) fn is_cancelled(&self) -> bool {
        self.state.cancelled.load(Ordering::Acquire)
    }

    pub(crate) fn begin_spawn(&self) -> std::sync::MutexGuard<'_, ()> {
        self.state
            .spawn_gate
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }
}

impl Default for ProcessCancellation {
    fn default() -> Self {
        Self::new()
    }
}

/// A process command with its cancellation and optional environment policy.
///
/// Conversion from [`RunProcess`] creates a fresh cancellation token. Supply a
/// retained token with [`Self::with_cancellation`] to request cancellation later.
#[derive(Clone, Debug)]
pub struct ProcessRequest {
    process: RunProcess<ExecutionContext>,
    cancellation: ProcessCancellation,
    start_gate: Option<ProcessStartGate>,
    run_deadline: Option<tokio::time::Instant>,
    environment: Option<BTreeMap<OsString, OsString>>,
    output_budget: Option<Arc<DiskWriteBudget>>,
}

impl ProcessRequest {
    /// Uses the supplied shared token, including any cancellation already requested.
    #[must_use]
    pub fn with_cancellation(mut self, cancellation: ProcessCancellation) -> Self {
        self.cancellation = cancellation;
        self
    }

    pub(crate) fn with_start_gate(mut self, start_gate: ProcessStartGate) -> Self {
        self.start_gate = Some(start_gate);
        self
    }

    /// Caps spawn admission and the running child's wait by the original run deadline.
    /// Admission samples the clock while holding the spawn locks. The clock can
    /// advance before the OS receives the spawn call.
    pub(crate) fn with_run_deadline(mut self, deadline: tokio::time::Instant) -> Self {
        self.run_deadline = Some(deadline);
        self
    }

    /// Bind both parts of the command together. Spawn, diagnostics and hook
    /// metadata all use the same working directory after this call.
    #[must_use]
    pub fn with_environment(mut self, environment: CommandEnvironment) -> Self {
        self.process.cwd = environment.cwd;
        self.environment = Some(environment.env);
        self
    }

    pub(crate) fn with_output_budget(mut self, budget: DiskWriteBudget) -> Self {
        self.output_budget = Some(Arc::new(budget));
        self
    }
}

/// Concrete context types are lowered to one runner representation.
#[derive(Clone, Debug)]
enum ExecutionContext {
    Probe(hoimin_core::ProbeContext),
    /// Hooks run inside an existing lease. They cannot reserve a worker or
    /// inherit the result policy of the test which first acquired the lease.
    EnvironmentHook,
    Baseline(hoimin_core::BaselineContext),
    Mutant(hoimin_core::MutantContext),
}

impl ExecutionContext {
    fn worker(&self) -> Option<u32> {
        match self {
            Self::Probe(_) | Self::EnvironmentHook => None,
            Self::Baseline(value) => Some(value.worker),
            Self::Mutant(value) => Some(value.worker),
        }
    }

    fn mutant_id(&self) -> Option<&str> {
        match self {
            Self::Probe(_) | Self::Baseline(_) | Self::EnvironmentHook => None,
            Self::Mutant(value) => Some(&value.mutant_id),
        }
    }
}

macro_rules! process_request_context {
    ($context:ty, $variant:ident) => {
        impl From<RunProcess<$context>> for ProcessRequest {
            fn from(process: RunProcess<$context>) -> Self {
                Self {
                    process: RunProcess {
                        id: process.id,
                        context: ExecutionContext::$variant(process.context),
                        argv: process.argv,
                        cwd: process.cwd,
                        limits: process.limits,
                    },
                    cancellation: ProcessCancellation::new(),
                    start_gate: None,
                    run_deadline: None,
                    environment: None,
                    output_budget: None,
                }
            }
        }
    };
}

process_request_context!(hoimin_core::ProbeContext, Probe);
process_request_context!(hoimin_core::BaselineContext, Baseline);
process_request_context!(hoimin_core::MutantContext, Mutant);

#[derive(Debug, thiserror::Error)]
pub enum ProcessError {
    #[error("invalid output spool token: {0}")]
    InvalidSpoolToken(String),
}

/// Runs owned process lifecycles; clones share backend and shutdown evidence.
///
/// The caller owns dispatch and cancellation. Shutdown permanently closes
/// managed worker admission across clones. Unmanaged requests remain reusable.
#[derive(Clone, Debug)]
pub struct ProcessHandler {
    environments: Option<Arc<environment::Pool>>,
    backend: ResourceBackend,
    backend_close: Arc<tokio::sync::Mutex<()>>,
    output_dir: Utf8PathBuf,
    output_budget: Option<Arc<DiskWriteBudget>>,
    active_lifecycles: Arc<AtomicUsize>,
    #[cfg(test)]
    registrations: Arc<std::sync::OnceLock<Mutex<Vec<EffectId>>>>,
    active_processes: Arc<AtomicUsize>,
    active_output_drains: Arc<AtomicUsize>,
    process_reap_failed: Arc<AtomicBool>,
    output_drain_failed: Arc<AtomicBool>,
    #[cfg(test)]
    collector_pause: Option<Arc<ProcessPause>>,
    #[cfg(test)]
    admission_probe: Option<admission_reads::Probe>,
    #[cfg(test)]
    entry_pause: Option<Arc<ProcessPause>>,
    #[cfg(test)]
    setup_pause: Option<Arc<ProcessPause>>,
    #[cfg(test)]
    before_output_join: Option<Arc<ProcessPause>>,
    #[cfg(test)]
    after_lifecycle_read: Option<Arc<ShutdownPause>>,
    #[cfg(test)]
    close_pause: Option<Arc<BackendClosePause>>,
}

#[cfg(test)]
#[derive(Debug, Default)]
pub(crate) struct ProcessPause {
    pub(crate) entered: Notify,
    pub(crate) release: Notify,
}

#[cfg(test)]
#[derive(Debug, Default)]
struct ShutdownPause {
    entered: Notify,
    release: Notify,
    sample: AtomicUsize,
    evidence: Mutex<Option<(bool, bool)>>,
}

#[cfg(test)]
#[derive(Debug)]
struct BackendClosePause {
    attempts: AtomicUsize,
    entered: Notify,
    release: Mutex<std::sync::mpsc::Receiver<()>>,
}

#[cfg(test)]
impl BackendClosePause {
    fn observe_attempt(&self) {
        if self.attempts.fetch_add(1, Ordering::AcqRel) == 0 {
            self.entered.notify_one();
            self.release
                .lock()
                .unwrap()
                .recv_timeout(Duration::from_secs(5))
                .unwrap();
        }
    }
}

/// Shutdown evidence observed by [`ProcessHandler::drain_for_shutdown`].
///
/// If a drain poll observes either tracked component still active after the
/// deadline, both flags are false and backend close is not attempted. Once both
/// settle, flags retain their observed values even if backend close fails or times out.
/// Recorded loss of reap/drain evidence persists across handler clones and calls.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct ProcessDrainReport {
    /// Snapshot of outstanding or failed releases, including their environment IDs.
    /// A later snapshot replaces this one. Terminal failures remain visible.
    pub environment_errors: Vec<EnvironmentIssue>,
    /// Tracked process work settled with confirmed reap and supervisor cleanup.
    /// This does not certify future dispatch or descendants outside backend guarantees.
    pub all_reaped: bool,
    /// Output work settled without losing quiescence evidence.
    /// This can be true after a completed I/O error; it does not imply complete output.
    pub output_drains_joined: bool,
    /// Backend-close, close-task join or close-wait timeout errors after activity settled.
    /// Empty does not by itself prove close was attempted or process/output drain succeeded.
    pub secondary_errors: Vec<String>,
}

/// Issued only for a sealed pool with confirmed process and output quiescence.
/// Register destruction synchronously, independent of cancelled test admission.
struct Cleanup<'a> {
    handler: &'a ProcessHandler,
    deadline: tokio::time::Instant,
}

/// Only a positive pre-spawn cutoff permits another attempt.
enum CleanupOutcome {
    Deferred(Box<ProcessRequest>),
    Finished(Result<ProcessFinished, EffectFailed>),
}

impl Cleanup<'_> {
    /// Registration and result publication belong to the supervised task.
    /// Dropping the drain waiter leaves both the task and its accounting intact.
    fn submit(
        &self,
        mut request: Box<ProcessRequest>,
        publish: impl FnOnce(CleanupOutcome) + Send + 'static,
    ) {
        request.cancellation = ProcessCancellation::new();
        request.start_gate = None;
        request.run_deadline = Some(self.deadline);
        let handler = self.handler.clone();
        let activity = ActiveCounter::enter(Arc::clone(&handler.active_lifecycles));
        tokio::spawn(async move {
            let _activity = activity;
            let outcome = match handler.run_owned((*request).clone()).await {
                Err(error) if error.failure.code() == PROCESS_RUN_DEADLINE_BEFORE_SPAWN => {
                    CleanupOutcome::Deferred(request)
                }
                result => CleanupOutcome::Finished(result),
            };
            publish(outcome);
        });
    }
}

struct ActiveCounter<C: Borrow<AtomicUsize>>(C);

impl<C: Borrow<AtomicUsize>> ActiveCounter<C> {
    fn enter(counter: C) -> Self {
        counter.borrow().fetch_add(1, Ordering::AcqRel);
        Self(counter)
    }
}

struct CompletionGuard<'a> {
    _active: ActiveCounter<&'a AtomicUsize>,
    failed: &'a AtomicBool,
    completed: bool,
}

#[cfg_attr(test, derive(Clone))]
struct OutputDrainOutcome {
    result: Result<OutputSpoolRef, EffectFailed>,
    quiescent: bool,
}

impl OutputDrainOutcome {
    fn finish(self, mut guard: CompletionGuard<'_>) -> Result<OutputSpoolRef, EffectFailed> {
        if self.quiescent {
            guard.complete();
        }
        self.result
    }
}

impl<'a> CompletionGuard<'a> {
    fn enter(active: &'a AtomicUsize, failed: &'a AtomicBool) -> Self {
        Self {
            _active: ActiveCounter::enter(active),
            failed,
            completed: false,
        }
    }

    fn complete(&mut self) {
        self.completed = true;
    }
}

impl Drop for CompletionGuard<'_> {
    fn drop(&mut self) {
        if !self.completed {
            self.failed.store(true, Ordering::Release);
        }
    }
}

impl<C: Borrow<AtomicUsize>> Drop for ActiveCounter<C> {
    fn drop(&mut self) {
        self.0.borrow().fetch_sub(1, Ordering::AcqRel);
    }
}

impl ProcessHandler {
    #[must_use]
    pub fn new(backend: ResourceBackend, output_dir: Utf8PathBuf) -> Self {
        Self {
            backend,
            environments: None,
            backend_close: Arc::new(tokio::sync::Mutex::new(())),
            output_dir,
            output_budget: None,
            active_lifecycles: Arc::new(AtomicUsize::new(0)),
            #[cfg(test)]
            registrations: Arc::default(),
            active_processes: Arc::new(AtomicUsize::new(0)),
            active_output_drains: Arc::new(AtomicUsize::new(0)),
            process_reap_failed: Arc::new(AtomicBool::new(false)),
            output_drain_failed: Arc::new(AtomicBool::new(false)),
            #[cfg(test)]
            collector_pause: None,
            #[cfg(test)]
            admission_probe: None,
            #[cfg(test)]
            entry_pause: None,
            #[cfg(test)]
            setup_pause: None,
            #[cfg(test)]
            before_output_join: None,
            #[cfg(test)]
            after_lifecycle_read: None,
            #[cfg(test)]
            close_pause: None,
        }
    }

    pub(crate) fn with_run_output_budget(mut self, budget: Arc<DiskWriteBudget>) -> Self {
        self.output_budget = Some(budget);
        self
    }

    #[cfg(test)]
    pub(crate) fn observe_registrations_for_tests(&self) -> &Mutex<Vec<EffectId>> {
        self.registrations.get_or_init(Mutex::default)
    }

    #[cfg(test)]
    pub(crate) fn active_lifecycles_for_tests(&self) -> usize {
        self.active_lifecycles.load(Ordering::Acquire)
    }

    #[cfg(test)]
    pub(crate) fn pause_entry_for_tests(&mut self) -> Arc<ProcessPause> {
        let pause = Arc::new(ProcessPause::default());
        self.entry_pause = Some(Arc::clone(&pause));
        pause
    }

    #[cfg(test)]
    pub(crate) fn pause_setup_for_tests(&mut self) -> Arc<ProcessPause> {
        let pause = Arc::new(ProcessPause::default());
        self.setup_pause = Some(Arc::clone(&pause));
        pause
    }

    #[cfg(test)]
    pub(crate) fn pause_before_output_join_for_tests(&mut self, pause: Arc<ProcessPause>) {
        self.before_output_join = Some(pause);
    }

    #[cfg(test)]
    pub(crate) fn inject_process_reap_failure(&self) {
        self.process_reap_failed.store(true, Ordering::Release);
    }

    /// Returns the spool path represented by `output`.
    ///
    /// # Errors
    ///
    /// Returns [`ProcessError::InvalidSpoolToken`] if `output` does not contain a UUID token.
    pub fn spool_path(&self, output: &OutputSpoolRef) -> Result<Utf8PathBuf, ProcessError> {
        Uuid::parse_str(&output.token)
            .map_err(|_| ProcessError::InvalidSpoolToken(output.token.clone()))?;
        Ok(self.output_dir.join(format!("{}.bin", output.token)))
    }

    /// Returns the selected backend description for run initialization.
    #[must_use]
    pub fn resource_control(&self) -> hoimin_core::ResourceControl {
        self.backend.resource_control()
    }

    #[must_use]
    pub fn mode(&self) -> hoimin_core::ResourceMode {
        self.backend.mode()
    }

    /// Synchronously releases resources owned by the process backend.
    ///
    /// May block and has no shutdown budget. It does not send cancellation tokens,
    /// await owned lifecycle/output tasks or produce drain evidence, even when the
    /// backend itself terminates processes. For coordinated shutdown, use
    /// [`Self::drain_for_shutdown`] after stopping dispatch and requesting cancellation.
    ///
    /// # Errors
    ///
    /// Returns an error if the backend cannot release its resources.
    pub fn close(&self) -> Result<(), ResourceError> {
        self.backend.close()
    }

    /// Waits for tracked process/output work to settle, then attempts backend close.
    ///
    /// The caller must stop new dispatch and request cancellation as needed before
    /// calling. Owned tasks count as active from the first poll of `run`, including
    /// queued work and setup. The shell registers earlier, before submitting its
    /// worker task. A detached supervisor stays active through destruction.
    /// Draining permanently stops new managed reservations. Once process and
    /// output drain are confirmed, each allocation may start destroy at most
    /// once. A deadline before spawn leaves work for a later funded drain.
    /// Dropping this waiter does not stop registered cleanup. Later calls
    /// observe the same failures and never retry a possibly started command.
    /// Unmanaged requests and probes remain the caller's responsibility.
    ///
    /// `budget` starts when this future is polled and covers observation plus the
    /// environment destruction and close under one deadline. Pass the time
    /// remaining on the existing shutdown deadline. This is an async
    /// waiting deadline and a cutoff for starting backend close. A close already
    /// running can retain the backend after timeout while its blocking call finishes.
    /// Concurrent drains wait for that call within their own deadlines before retrying.
    /// Inspect both flags and errors in the report; a close error does not erase
    /// completed reap/output observations.
    pub async fn drain_for_shutdown(&self, budget: Duration) -> ProcessDrainReport {
        let deadline = tokio::time::Instant::now()
            .checked_add(budget)
            .unwrap_or_else(tokio::time::Instant::now);
        self.drain_until(deadline).await
    }

    pub(crate) async fn drain_until(&self, deadline: tokio::time::Instant) -> ProcessDrainReport {
        match &self.environments {
            Some(pool) => pool.shutdown(self, deadline).await,
            None => self.finish_shutdown(deadline).await,
        }
    }

    /// Only a quiet, funded supervisor can admit a batch of cleanup commands.
    async fn authorize_cleanup(
        &self,
        deadline: tokio::time::Instant,
    ) -> Result<Cleanup<'_>, ProcessDrainReport> {
        let Some(report) = self.observe_shutdown(deadline).await else {
            return Err(ProcessDrainReport::default());
        };
        if !report.all_reaped
            || !report.output_drains_joined
            || tokio::time::Instant::now() >= deadline
        {
            return Err(self.close_after_drain(report, deadline).await);
        }
        Ok(Cleanup {
            handler: self,
            deadline,
        })
    }

    async fn finish_shutdown(&self, deadline: tokio::time::Instant) -> ProcessDrainReport {
        match self.observe_shutdown(deadline).await {
            Some(report) => self.close_after_drain(report, deadline).await,
            None => ProcessDrainReport::default(),
        }
    }

    async fn close_after_drain(
        &self,
        mut report: ProcessDrainReport,
        deadline: tokio::time::Instant,
    ) -> ProcessDrainReport {
        report
            .secondary_errors
            .extend(self.close_backend_before(deadline).await);
        report
    }

    fn completion_evidence(&self) -> ProcessDrainReport {
        ProcessDrainReport {
            all_reaped: !self.process_reap_failed.load(Ordering::Acquire),
            output_drains_joined: !self.output_drain_failed.load(Ordering::Acquire),
            ..ProcessDrainReport::default()
        }
    }

    fn confirmed_completion(&self, result: &ProcessFinished) -> bool {
        let evidence = self.completion_evidence();
        result.output_state.is_complete() && evidence.all_reaped && evidence.output_drains_joined
    }

    async fn observe_shutdown(&self, deadline: tokio::time::Instant) -> Option<ProcessDrainReport> {
        loop {
            let lifecycles = self.active_lifecycles.load(Ordering::Acquire);
            #[cfg(test)]
            if let Some(pause) = &self.after_lifecycle_read {
                pause.sample.store(lifecycles, Ordering::Release);
                pause.entered.notify_one();
                pause.release.notified().await;
                *pause.evidence.lock().unwrap() = None;
            }
            let process_tasks_settled = self.active_processes.load(Ordering::Acquire) == 0;
            let output_tasks_settled = self.active_output_drains.load(Ordering::Acquire) == 0;
            if lifecycles == 0 && process_tasks_settled && output_tasks_settled {
                let report = self.completion_evidence();
                #[cfg(test)]
                if let Some(pause) = &self.after_lifecycle_read {
                    *pause.evidence.lock().unwrap() =
                        Some((report.all_reaped, report.output_drains_joined));
                }
                return Some(report);
            }
            if tokio::time::Instant::now() >= deadline {
                return None;
            }
            tokio::time::sleep_until(
                deadline.min(tokio::time::Instant::now() + Duration::from_millis(10)),
            )
            .await;
        }
    }

    async fn close_backend_before(&self, deadline: tokio::time::Instant) -> Option<String> {
        const EXPIRED: &str =
            "process.resource.close: process resource close exceeded shutdown budget";
        if tokio::time::Instant::now() >= deadline {
            return Some(EXPIRED.to_owned());
        }
        let Ok(permit) =
            tokio::time::timeout_at(deadline, Arc::clone(&self.backend_close).lock_owned()).await
        else {
            return Some(EXPIRED.to_owned());
        };
        if tokio::time::Instant::now() >= deadline {
            return Some(EXPIRED.to_owned());
        }
        let backend = self.backend.clone();
        #[cfg(test)]
        let pause = self.close_pause.clone();
        // Dropping the set aborts a queued job when the caller stops waiting.
        let mut tasks = tokio::task::JoinSet::new();
        tasks.spawn_blocking(move || {
            let _permit = permit;
            (tokio::time::Instant::now() < deadline).then(|| {
                #[cfg(test)]
                if let Some(pause) = pause {
                    pause.observe_attempt();
                }
                backend.close()
            })
        });
        let completion = async {
            tasks
                .join_next()
                .await
                .expect("one backend close task was submitted")
        };
        match tokio::time::timeout_at(deadline, completion).await {
            Ok(Ok(Some(Ok(())))) => None,
            Ok(Ok(Some(Err(error)))) => Some(format!("process.resource.close: {error}")),
            Ok(Err(error)) => Some(format!(
                "process.resource.close: process resource close task failed: {error}"
            )),
            Ok(Ok(None)) | Err(_) => Some(EXPIRED.to_owned()),
        }
    }

    /// Runs a process with default cancellation and environment settings.
    ///
    /// Has the owned-task and waiter-drop behavior of [`Self::run`]. Use that
    /// method with [`ProcessRequest::with_cancellation`] when external cancellation
    /// is needed; this convenience entry point creates an unshared token.
    ///
    /// # Errors
    ///
    /// Returns an effect failure when process setup, execution, termination, or output collection fails.
    pub async fn handle<C>(&self, request: RunProcess<C>) -> Result<ProcessFinished, EffectFailed>
    where
        ProcessRequest: From<RunProcess<C>>,
    {
        self.run(request.into()).await
    }

    /// Runs a process request, including cancellation, resource supervision, and output collection.
    ///
    /// Once polled, owns the request and a handler clone in a separate Tokio task.
    /// Dropping this waiting future leaves that lifecycle running, without returning
    /// its eventual result to the caller. Keep the runtime alive and use the retained
    /// cancellation token to request termination. Awaiting the result observes the
    /// lifecycle's termination and output handling attempts; an error, incomplete
    /// output or backend limitation can still leave quiescence unproven. Use
    /// [`Self::drain_for_shutdown`] for aggregate shutdown evidence and backend close.
    ///
    /// # Errors
    ///
    /// Returns an effect failure for cancellation before spawn, invalid arguments,
    /// resource setup, lifecycle task failure, process I/O, termination or output
    /// collection errors. Cancellation after spawn can instead return a
    /// [`ProcessFinished`] with [`ProcessTermination::Cancelled`].
    pub async fn run(&self, request: ProcessRequest) -> Result<ProcessFinished, EffectFailed> {
        self.register_run(request).await
    }

    /// Register work under the shell's dispatch lock. Dropping the unpolled
    /// future releases the registration. Its first poll transfers the same
    /// guard into the owned lifecycle, which can outlive the waiting task.
    pub(crate) fn register_run(
        &self,
        request: ProcessRequest,
    ) -> impl Future<Output = Result<ProcessFinished, EffectFailed>> + Send + 'static + use<> {
        let activity = ActiveCounter::enter(Arc::clone(&self.active_lifecycles));
        #[cfg(test)]
        if let Some(ids) = self.registrations.get() {
            ids.lock().unwrap().push(request.process.id);
        }
        let handler = self.clone();
        // Register immediately, but capture the polling task's span on first poll.
        async move {
            let span = tracing::debug_span!(
                "test_process",
                effect_id = request.process.id.0,
                worker = request.process.context.worker(),
                mutant_id = request.process.context.mutant_id(),
            );
            handler
                .run_registered(request, activity)
                .instrument(span)
                .await
        }
    }

    async fn run_registered(
        self,
        request: ProcessRequest,
        activity: ActiveCounter<Arc<AtomicUsize>>,
    ) -> Result<ProcessFinished, EffectFailed> {
        let id = request.process.id;
        tracing::debug!("starting test process");
        match tokio::spawn(
            async move {
                let _activity = activity;
                if let Some(pool) = &self.environments
                    && let Some(worker) = request.process.context.worker()
                {
                    return pool.run(&self, worker, request).await;
                }
                self.run_owned(request).await
            }
            .in_current_span(),
        )
        .await
        {
            Ok(result) => result,
            Err(error) => Err(EffectFailed::other(
                id,
                "process.lifecycle.join",
                format!("owned process lifecycle task failed: {error}"),
            )),
        }
    }

    // This coordinates the complete child lifecycle; extracting stages would obscure cleanup ordering.
    #[allow(clippy::too_many_lines)]
    async fn run_owned(&self, request: ProcessRequest) -> Result<ProcessFinished, EffectFailed> {
        let ProcessRequest {
            process,
            cancellation,
            start_gate,
            run_deadline,
            environment,
            output_budget,
        } = request;
        let id = process.id;
        #[cfg(test)]
        if let Some(pause) = &self.entry_pause {
            pause.entered.notify_one();
            pause.release.notified().await;
        }
        #[cfg(test)]
        self.observe_admission(admission_reads::Point::EntryToken);
        if cancellation.is_cancelled() {
            return Err(EffectFailed::other(
                id,
                "process.cancelled.before_spawn",
                "process was cancelled before spawn",
            ));
        }
        #[cfg(test)]
        self.observe_admission(admission_reads::Point::EntryClock);
        check_run_deadline(id, run_deadline)?;
        let argv = native_argv(&process.argv)
            .map_err(|message| EffectFailed::other(id, "process.argv.invalid", message))?;
        if argv.is_empty() {
            return Err(EffectFailed::other(
                id,
                "process.argv.empty",
                "process argv must not be empty",
            ));
        }
        let argv = self.backend.wrap_argv(argv);
        let Some((program, arguments)) = argv.split_first() else {
            // argv was checked nonempty; Portable/Windows preserve it and Linux prepends its launcher.
            #[cfg(coverage_nightly)]
            {
                return (#[coverage(off)]
                || {
                    Err(EffectFailed::other(
                        id,
                        "process.argv.backend_invalid",
                        "resource backend produced an empty argv",
                    ))
                })();
            }
            #[cfg(not(coverage_nightly))]
            {
                return Err(EffectFailed::other(
                    id,
                    "process.argv.backend_invalid",
                    "resource backend produced an empty argv",
                ));
            }
        };
        #[cfg(test)]
        if let Some(pause) = &self.setup_pause {
            pause.entered.notify_one();
            pause.release.notified().await;
        }
        tokio::fs::create_dir_all(&self.output_dir)
            .await
            .map_err(|error| {
                io_failure(
                    id,
                    "process.output.create",
                    "create output directory",
                    Some(self.output_dir.clone()),
                    &error,
                )
            })?;

        let mut command = Command::new(program);
        command.args(arguments);
        command.current_dir(&process.cwd);
        if let Some(environment) = environment {
            command.env_clear().envs(environment);
        }
        command
            .env("PYTHONDONTWRITEBYTECODE", "1")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        let supervisor = self.backend.prepare(&mut command, process.limits).map_err(
            // macOS has only the Portable backend: command configuration and supervisor construction are infallible.
            #[cfg_attr(all(coverage_nightly, target_os = "macos"), coverage(off))]
            |error| {
                resource_failure(
                    id,
                    "process.resource.setup",
                    "prepare resource supervisor",
                    &error,
                )
            },
        )?;
        let mut supervisor = BlockingOwner::new(supervisor, Arc::clone(&self.active_lifecycles));
        #[cfg(test)]
        if let Some(gate) = &start_gate {
            supervisor.drop_pause = gate.state.supervisor_drop.get().cloned();
        }
        let started = Instant::now();
        let local_deadline = tokio::time::Instant::now() + process.limits.timeout;
        let deadline = run_deadline.map_or(local_deadline, |cutoff| cutoff.min(local_deadline));
        #[cfg(test)]
        self.observe_admission(admission_reads::Point::ExternalLock);
        let start_guard = start_gate.as_ref().map(ProcessStartGate::begin_spawn);
        if start_gate
            .as_ref()
            .is_some_and(ProcessStartGate::is_cancelled)
        {
            return Err(EffectFailed::other(
                id,
                "process.cancelled.before_spawn",
                "process was cancelled before spawn",
            ));
        }
        #[cfg(test)]
        self.observe_admission(admission_reads::Point::TokenLock);
        let spawn_guard = cancellation.begin_spawn();
        if cancellation.is_cancelled() {
            return Err(EffectFailed::other(
                id,
                "process.cancelled.before_spawn",
                "process was cancelled before spawn",
            ));
        }
        #[cfg(test)]
        self.observe_admission(admission_reads::Point::FinalClock);
        check_run_deadline(id, run_deadline)?;
        let mut active_process =
            CompletionGuard::enter(&self.active_processes, &self.process_reap_failed);
        #[cfg(test)]
        self.observe_admission(admission_reads::Point::Spawn);
        let mut child = match OwnedRoot::spawn(&mut command) {
            Ok(child) => child,
            Err(error) => {
                active_process.complete();
                return Err(io_failure(
                    id,
                    "process.spawn",
                    "spawn process",
                    Some(process.cwd.clone()),
                    &error,
                ));
            }
        };
        #[cfg(test)]
        self.observe_child(admission_reads::Stage::Spawned);
        if let Err(error) = supervisor.value_mut(id)?.attach(&child.child) {
            let signal = child.kill_root();
            drop(spawn_guard);
            drop(start_guard);
            let (root_result, root_reaped) = reap_unattached_root(id, &mut child, signal).await;
            if root_reaped {
                supervisor.value_mut(id)?.disarm_root_signal();
            }
            let supervisor_cleanup =
                cleanup_after_failed_attachment(id, &mut supervisor, root_reaped).await;
            let (primary, reaped) = failed_attachment_outcome(
                id,
                &error,
                root_result.as_ref().err(),
                root_reaped,
                supervisor_cleanup,
                supervisor.finish(id).await,
            );
            if reaped {
                active_process.complete();
            }
            return Err(primary);
        }
        #[cfg(unix)]
        child.set_fallback_group(supervisor.value_mut(id)?.attached_portable_group());
        #[cfg(test)]
        self.observe_child(admission_reads::Stage::Attaching);
        drop(spawn_guard);
        #[cfg(test)]
        self.observe_child(admission_reads::Stage::Outer);
        drop(start_guard);
        #[cfg(test)]
        self.observe_child(admission_reads::Stage::Attached);

        // Backends configure supervision without changing stdio; this freshly spawned
        // child has not exposed either pipe to another owner.
        let stdout = child
            .child
            .stdout
            .take()
            .expect("fresh command configured with piped stdout");
        let stderr = child
            .child
            .stderr
            .take()
            .expect("fresh command configured with piped stderr");
        let token = Uuid::new_v4().to_string();
        let output_ref = OutputSpoolRef {
            token: token.clone(),
            retained: 0,
            observed: 0,
        };
        let spool_path = self
            .spool_path(&output_ref)
            .expect("spool reference contains the UUID generated immediately above");
        let (sender, receiver) = output::pipe_channel();
        let active_output_drain =
            CompletionGuard::enter(&self.active_output_drains, &self.output_drain_failed);
        let stdout_task = tokio::spawn(output::drain_pipe(stdout, sender.clone()));
        let stderr_task = tokio::spawn(output::drain_pipe(stderr, sender));
        #[cfg(test)]
        let collector_pause = self.collector_pause.clone();
        // The shell may use one caller token for several requests. Surface the
        // admission error from this child before the shell cancels the run.
        let output_cancellation = ProcessCancellation::new();
        let output_guard = output_budget
            .or_else(|| self.output_budget.clone())
            .map(|budget| (budget, output_cancellation.clone()));
        let output_failure = output::SpoolFailure::new(id);
        let collector_failure = output_failure.clone();
        let collector_task = tokio::spawn(async move {
            // A per-handler fixture gates the real collector before filesystem I/O.
            #[cfg(test)]
            if let Some(pause) = collector_pause {
                pause.entered.notify_one();
                pause.release.notified().await;
            }
            output::collect_output(
                spool_path,
                token,
                process.limits.max_output_bytes,
                receiver,
                output_guard,
                Some(collector_failure),
            )
            .await
        });

        #[cfg(test)]
        self.observe_watch(&output_cancellation);
        let (mut process_result, mut process_reaped) = match select_process_result(
            child.wait(),
            async {
                tokio::select! {
                    () = cancellation.cancelled() => {},
                    () = output_cancellation.cancelled() => {},
                }
            },
            tokio::time::sleep_until(deadline),
        )
        .await
        {
            ProcessSelection::Exited(status) => match status {
                Ok(status) => {
                    #[cfg(test)]
                    self.observe_child(admission_reads::Stage::Exited);
                    classify_and_terminate(id, &mut supervisor, exit_termination(status)).await
                }
                Err(error) => {
                    recover_after_wait_error(id, &mut supervisor, &mut child, error).await
                }
            },
            ProcessSelection::Cancelled => {
                #[cfg(test)]
                self.observe_child(admission_reads::Stage::Cancelled);
                let (result, reaped) = terminate_and_reap(id, &mut supervisor, &mut child).await;
                (result.map(|()| ProcessTermination::Cancelled), reaped)
            }
            ProcessSelection::Timeout => {
                #[cfg(test)]
                self.observe_child(admission_reads::Stage::Timeout);
                let (result, reaped) = terminate_and_reap(id, &mut supervisor, &mut child).await;
                (result.map(|()| ProcessTermination::Timeout), reaped)
            }
        };

        apply_supervisor_cleanup(
            &mut process_result,
            &mut process_reaped,
            supervisor.finish(id).await,
        );
        if process_reaped {
            active_process.complete();
        }
        drop(active_process);
        #[cfg(test)]
        self.observe_child(admission_reads::Stage::Output);

        // Observe outstanding output work after reap, before starting the join timeout.
        #[cfg(test)]
        if let Some(pause) = &self.before_output_join {
            pause.entered.notify_one();
            pause.release.notified().await;
        }

        let output_outcome = await_output(
            id,
            stdout_task,
            stderr_task,
            collector_task,
            tokio::time::Instant::now() + POST_TERMINATION_GRACE,
            Some(&output_failure),
        )
        .await;
        let (termination, output, output_state) = combine_process_and_output(
            process_result,
            output_outcome.finish(active_output_drain),
            &process.context,
            output_ref,
        )?;
        #[cfg(test)]
        self.observe_child(admission_reads::Stage::Joined);
        contract_ensure!(
            "process.output.post",
            output.retained <= process.limits.max_output_bytes
                && output.retained <= output.observed,
            &output
        );
        tracing::debug!(
            ?termination,
            elapsed_ms = started.elapsed().as_millis(),
            "test process finished"
        );
        Ok(ProcessFinished {
            id,
            worker: process.context.worker(),
            termination,
            output_state,
            output,
            elapsed: started.elapsed(),
            resource_mode: self.backend.mode(),
        })
    }
}

async fn select_process_result<T, W, C, D>(
    wait: W,
    cancellation: C,
    deadline: D,
) -> ProcessSelection<T>
where
    W: Future<Output = T>,
    C: Future<Output = ()>,
    D: Future<Output = ()>,
{
    tokio::select! {
        biased;
        () = cancellation => ProcessSelection::Cancelled,
        () = deadline => ProcessSelection::Timeout,
        value = wait => ProcessSelection::Exited(value),
    }
}

async fn await_output(
    id: EffectId,
    mut stdout_task: tokio::task::JoinHandle<std::io::Result<()>>,
    mut stderr_task: tokio::task::JoinHandle<std::io::Result<()>>,
    mut collector_task: tokio::task::JoinHandle<std::io::Result<OutputSpoolRef>>,
    deadline: tokio::time::Instant,
    observed: Option<&output::SpoolFailure>,
) -> OutputDrainOutcome {
    let stdout = await_pipe_until(id, "stdout", &mut stdout_task, deadline).await;
    let stderr = if stdout
        .as_ref()
        .is_err_and(|error| !output_close_timed_out(error))
    {
        abort_and_join(&mut stderr_task).await;
        Ok(())
    } else {
        // Keep the same deadline when stdout timed out, so an already completed
        // stderr task can still contribute its result without waiting longer.
        await_pipe_until(id, "stderr", &mut stderr_task, deadline).await
    };
    let collector = await_collector(id, &mut collector_task, deadline).await;
    OutputDrainOutcome {
        result: preserve_observed_output_failure(
            select_output_result(stdout, stderr, collector.result),
            observed.and_then(output::SpoolFailure::observed),
        ),
        quiescent: collector.quiescent,
    }
}

fn is_output_admission_refusal(error: &EffectFailed) -> bool {
    matches!(&error.failure, EffectFailure::Other { code, .. }
        if matches!(code.as_str(), hoimin_core::WORKSPACE_SIZE_EXCEEDED | hoimin_core::FILESYSTEM_RESERVE_REACHED))
}

fn preserve_observed_output_failure(
    result: Result<OutputSpoolRef, EffectFailed>,
    observed: Option<EffectFailed>,
) -> Result<OutputSpoolRef, EffectFailed> {
    let Some(mut observed) = observed else {
        return result;
    };
    match result {
        Err(error) if error == observed => Err(error),
        Err(mut error)
            if !is_output_admission_refusal(&observed) && !output_close_timed_out(&error) =>
        {
            append_cleanup_failure(&mut error, "output spool failed", &observed);
            Err(error)
        }
        Err(error) => {
            append_cleanup_failure(&mut observed, "output drain failed", &error);
            Err(observed)
        }
        Ok(_) => Err(observed),
    }
}

fn collector_failure(id: EffectId, error: &std::io::Error) -> EffectFailed {
    if let Some(workspace) = error
        .get_ref()
        .and_then(|cause| cause.downcast_ref::<WorkspaceError>())
    {
        return EffectFailed::other(id, workspace.code(), workspace.to_string());
    }
    io_failure(
        id,
        "process.output.write",
        "write output spool",
        None,
        error,
    )
}

fn output_close_timed_out(error: &EffectFailed) -> bool {
    error.failure.code() == PROCESS_OUTPUT_CLOSE_TIMEOUT_CODE
}

fn select_output_result(
    stdout: Result<(), EffectFailed>,
    stderr: Result<(), EffectFailed>,
    collector: Result<OutputSpoolRef, EffectFailed>,
) -> Result<OutputSpoolRef, EffectFailed> {
    [stderr, stdout]
        .into_iter()
        .filter_map(Result::err)
        .fold(collector, |later, earlier| {
            if output_close_timed_out(&earlier)
                && later
                    .as_ref()
                    .is_err_and(|error| !output_close_timed_out(error))
            {
                later
            } else {
                Err(earlier)
            }
        })
}

async fn await_collector(
    id: EffectId,
    collector_task: &mut tokio::task::JoinHandle<std::io::Result<OutputSpoolRef>>,
    deadline: tokio::time::Instant,
) -> OutputDrainOutcome {
    if let Ok(result) = tokio::time::timeout_at(deadline, &mut *collector_task).await {
        let result = match result {
            Ok(result) => result.map_err(|error| collector_failure(id, &error)),
            Err(error) => Err(EffectFailed::other(
                id,
                "process.output.join",
                error.to_string(),
            )),
        };
        OutputDrainOutcome {
            result,
            quiescent: true,
        }
    } else {
        abort_and_join(collector_task).await;
        OutputDrainOutcome {
            result: Err(EffectFailed::other(
                id,
                "process.output.close.timeout",
                "timed out draining process output after termination",
            )),
            quiescent: false,
        }
    }
}

async fn await_pipe_until(
    id: EffectId,
    name: &'static str,
    task: &mut tokio::task::JoinHandle<std::io::Result<()>>,
    deadline: tokio::time::Instant,
) -> Result<(), EffectFailed> {
    if let Ok(result) = tokio::time::timeout_at(deadline, &mut *task).await {
        result
            .map_err(|error| {
                EffectFailed::other(id, format!("process.{name}.join"), error.to_string())
            })?
            .map_err(|error| {
                io_failure(
                    id,
                    format!("process.{name}.read"),
                    "drain process pipe",
                    None,
                    &error,
                )
            })
    } else {
        abort_and_join(task).await;
        Err(EffectFailed::other(
            id,
            "process.output.close.timeout",
            "timed out draining process output after termination",
        ))
    }
}

async fn abort_and_join<T>(task: &mut tokio::task::JoinHandle<T>) {
    task.abort();
    let _ = task.await;
}

// The reap policy owns deadlines and error precedence; this boundary owns only root I/O.
trait TerminatingRoot: Send {
    fn wait_root(&mut self) -> impl Future<Output = std::io::Result<()>> + Send;
    fn group_signal_authority(&self) -> GroupSignalAuthority;
    fn kill_root(&mut self) -> std::io::Result<()>;
}

#[cfg(test)]
impl TerminatingRoot for Child {
    async fn wait_root(&mut self) -> std::io::Result<()> {
        self.wait().await.map(|_| ())
    }

    fn group_signal_authority(&self) -> GroupSignalAuthority {
        GroupSignalAuthority::for_tests()
    }

    fn kill_root(&mut self) -> std::io::Result<()> {
        self.start_kill()
    }
}

async fn reap_unattached_root(
    id: EffectId,
    child: &mut impl TerminatingRoot,
    signal: std::io::Result<()>,
) -> (Result<(), EffectFailed>, bool) {
    let signal_failure = signal
        .err()
        .map(|error| io_failure(id, "process.kill", "kill unattached root", None, &error));
    let wait_failure = root_wait_failure(
        id,
        tokio::time::timeout(POST_TERMINATION_GRACE, child.wait_root()).await,
        "wait for unattached child termination",
        "timed out waiting for unattached child termination",
    );
    root_reap_outcome(signal_failure, wait_failure)
}

#[cfg(test)]
pub(crate) async fn wait_after_termination(
    id: EffectId,
    child: &mut Child,
) -> Result<(), EffectFailed> {
    wait_after_termination_for(id, child).await.0
}

type RootWaitResult = Result<std::io::Result<()>, tokio::time::error::Elapsed>;

async fn wait_after_termination_for(
    id: EffectId,
    child: &mut impl TerminatingRoot,
) -> (Result<(), EffectFailed>, bool) {
    if let Ok(wait) = tokio::time::timeout(POST_TERMINATION_GRACE, child.wait_root()).await {
        let reaped = wait.is_ok();
        let result = wait.map_err(|error| {
            io_failure(
                id,
                "process.wait",
                "wait after process termination",
                None,
                &error,
            )
        });
        return (result, reaped);
    }
    let kill_result = child.kill_root();
    let wait_result = tokio::time::timeout(POST_TERMINATION_GRACE, child.wait_root()).await;
    classify_final_root_wait(id, kill_result, wait_result)
}

fn classify_final_root_wait(
    id: EffectId,
    kill_result: std::io::Result<()>,
    wait_result: RootWaitResult,
) -> (Result<(), EffectFailed>, bool) {
    let kill_failure = kill_result.err().map(|error| {
        io_failure(
            id,
            "process.kill",
            "kill root after wait timeout",
            None,
            &error,
        )
    });
    let wait_failure = root_wait_failure(
        id,
        wait_result,
        "wait after root kill",
        "timed out reaping root after kill",
    );
    root_reap_outcome(kill_failure, wait_failure)
}

fn root_wait_failure(
    id: EffectId,
    wait_result: RootWaitResult,
    operation: &'static str,
    timeout_message: &'static str,
) -> Option<EffectFailed> {
    match wait_result {
        Ok(Ok(())) => None,
        Ok(Err(error)) => Some(io_failure(id, "process.wait", operation, None, &error)),
        Err(_) => Some(EffectFailed::other(
            id,
            "process.wait.timeout",
            timeout_message,
        )),
    }
}

fn root_reap_outcome(
    kill_failure: Option<EffectFailed>,
    wait_failure: Option<EffectFailed>,
) -> (Result<(), EffectFailed>, bool) {
    let reaped = wait_failure.is_none();
    let result = match (kill_failure, wait_failure) {
        (None, None) => Ok(()),
        (Some(error), None) | (None, Some(error)) => Err(error),
        (Some(mut primary), Some(cleanup)) => {
            append_cleanup_failure(&mut primary, "root wait also failed", &cleanup);
            Err(primary)
        }
    };
    (result, reaped)
}

fn failure_message(failure: &EffectFailed) -> &str {
    match &failure.failure {
        EffectFailure::Io { message, .. } | EffectFailure::Other { message, .. } => message,
        _ => "non-process cleanup failure",
    }
}

fn append_cleanup_failure(primary: &mut EffectFailed, label: &str, cleanup: &EffectFailed) {
    let detail = failure_message(cleanup);
    match &mut primary.failure {
        EffectFailure::Io { message, .. } | EffectFailure::Other { message, .. } => {
            message.push_str("; ");
            message.push_str(label);
            message.push_str(": ");
            message.push_str(detail);
        }
        _ => unreachable!("process cleanup produces only I/O or other failures"),
    }
}

async fn preserve_primary_after_cleanup<F>(
    mut primary: EffectFailed,
    label: &str,
    cleanup: F,
) -> EffectFailed
where
    F: Future<Output = Result<(), EffectFailed>>,
{
    if let Err(cleanup) = cleanup.await {
        append_cleanup_failure(&mut primary, label, &cleanup);
    }
    primary
}

#[cfg(test)]
async fn wait_failure_after_cleanup<F>(
    id: EffectId,
    error: &std::io::Error,
    cleanup: F,
) -> EffectFailed
where
    F: Future<Output = Result<(), EffectFailed>>,
{
    let primary = io_failure(id, "process.wait", "wait for process", None, error);
    preserve_primary_after_cleanup(
        primary,
        "supervised cleanup after wait error failed",
        cleanup,
    )
    .await
}

async fn classify_and_terminate(
    id: EffectId,
    supervisor: &mut BlockingOwner<ProcessSupervisor>,
    termination: ProcessTermination,
) -> (Result<ProcessTermination, EffectFailed>, bool) {
    match supervisor.value_mut(id) {
        Ok(supervisor) => supervisor.disarm_root_signal(),
        Err(error) => return (Err(error), false),
    }
    let classification = supervisor
        .run(id, move |supervisor| supervisor.classify(termination))
        .await
        .and_then(|result| {
            result.map_err(|error| {
                resource_failure(
                    id,
                    "process.resource.classify",
                    "classify process termination",
                    &error,
                )
            })
        });
    let (termination, reaped) = finish_reaped_tree(id, supervisor).await;
    let result = match (classification, termination) {
        (Ok(classified), Ok(())) => Ok(classified),
        (Err(error), Ok(())) | (Ok(_), Err(error)) => Err(error),
        (Err(mut primary), Err(cleanup)) => {
            append_cleanup_failure(&mut primary, "supervised termination also failed", &cleanup);
            Err(primary)
        }
    };
    (result, reaped)
}

async fn finish_reaped_tree(
    id: EffectId,
    supervisor: &mut BlockingOwner<ProcessSupervisor>,
) -> (Result<(), EffectFailed>, bool) {
    let termination_error =
        match terminate_supervised(id, supervisor, GroupSignalAuthority::None).await {
            Ok(true) => return (Ok(()), true),
            Ok(false) => None,
            Err(mut primary) => {
                match terminate_supervised(id, supervisor, GroupSignalAuthority::None).await {
                    Ok(true) => return (Err(primary), true),
                    Ok(false) => {}
                    Err(retry) => {
                        append_cleanup_failure(
                            &mut primary,
                            "supervisor termination retry failed",
                            &retry,
                        );
                    }
                }
                Some(primary)
            }
        };
    let probe = await_tree_quiescence_after_root_reap(id, supervisor).await;
    let reaped = matches!(probe, Ok(true));
    let result = if let Some(mut primary) = termination_error {
        if let Err(probe_error) = probe {
            append_cleanup_failure(&mut primary, "tree quiescence probe failed", &probe_error);
        }
        Err(primary)
    } else {
        probe.map(|_| ())
    };
    (result, reaped)
}

async fn recover_after_wait_error(
    id: EffectId,
    supervisor: &mut BlockingOwner<ProcessSupervisor>,
    child: &mut impl TerminatingRoot,
    error: std::io::Error,
) -> (Result<ProcessTermination, EffectFailed>, bool) {
    let (cleanup, reaped) = if root_is_unwaitable(&error) {
        let cleanup = async {
            supervisor.value_mut(id)?.disarm_root_signal();
            finish_reaped_tree(id, supervisor).await.0
        }
        .await;
        (cleanup, false)
    } else {
        terminate_and_reap(id, supervisor, child).await
    };
    let failure = preserve_primary_after_cleanup(
        io_failure(id, "process.wait", "wait for process", None, &error),
        "supervised cleanup after wait error failed",
        async { cleanup },
    )
    .await;
    (Err(failure), reaped)
}

async fn terminate_and_reap(
    id: EffectId,
    supervisor: &mut BlockingOwner<ProcessSupervisor>,
    child: &mut impl TerminatingRoot,
) -> (Result<(), EffectFailed>, bool) {
    let fallback = match terminate_supervised(id, supervisor, child.group_signal_authority()).await
    {
        Ok(_) => None,
        Err(primary) => {
            let root_kill = child.kill_root();
            let tree_retry =
                terminate_supervised(id, supervisor, child.group_signal_authority()).await;
            Some((primary, root_kill, tree_retry))
        }
    };
    let (root_wait, root_reaped) = wait_after_termination_for(id, child).await;
    let tree_probe = if root_reaped {
        async {
            supervisor.value_mut(id)?.disarm_root_signal();
            await_tree_quiescence_after_root_reap(id, supervisor).await
        }
        .await
    } else {
        Ok(false)
    };
    let reaped = matches!(tree_probe, Ok(true));
    let result = match fallback {
        Some((primary, root_kill, tree_retry)) => Err(combine_termination_cleanup_failures(
            id, primary, root_kill, tree_retry, root_wait, tree_probe,
        )),
        None => match (root_wait, tree_probe) {
            (Err(mut primary), Err(probe)) => {
                append_cleanup_failure(&mut primary, "tree quiescence probe failed", &probe);
                Err(primary)
            }
            (wait, probe) => wait.and(probe.map(|_| ())),
        },
    };
    (result, reaped)
}

fn combine_termination_cleanup_failures(
    id: EffectId,
    mut primary: EffectFailed,
    root_kill: std::io::Result<()>,
    tree_retry: Result<bool, EffectFailed>,
    root_wait: Result<(), EffectFailed>,
    tree_probe: Result<bool, EffectFailed>,
) -> EffectFailed {
    let root_kill = root_kill.err().map(|error| {
        io_failure(
            id,
            "process.kill",
            "kill root after supervisor termination failure",
            None,
            &error,
        )
    });
    for (label, cleanup) in [
        ("direct root kill failed", root_kill),
        ("supervisor termination retry failed", tree_retry.err()),
        ("root reap failed", root_wait.err()),
        ("tree quiescence probe failed", tree_probe.err()),
    ] {
        if let Some(cleanup) = cleanup {
            append_cleanup_failure(&mut primary, label, &cleanup);
        }
    }
    primary
}

async fn await_tree_quiescence_after_root_reap(
    id: EffectId,
    supervisor: &mut BlockingOwner<ProcessSupervisor>,
) -> Result<bool, EffectFailed> {
    // Reserve time for the output drains and delivery within the shell's shutdown grace.
    let deadline = tokio::time::Instant::now() + PROCESS_TREE_QUIESCENCE_GRACE;
    while tokio::time::Instant::now() < deadline {
        let quiescent = supervisor
            .run_before(
                id,
                deadline,
                ProcessSupervisor::refresh_tree_quiescence_after_root_reap,
            )
            .await?;
        let Some(quiescent) = quiescent else {
            break;
        };
        if quiescent.map_err(|error| {
            resource_failure(
                id,
                "process.resource.quiescence",
                "verify process-tree quiescence after root reap",
                &error,
            )
        })? {
            return Ok(true);
        }
        let now = tokio::time::Instant::now();
        if now >= deadline {
            break;
        }
        tokio::time::sleep_until(deadline.min(now + Duration::from_millis(10))).await;
    }
    Ok(false)
}

// Destruction failure invalidates the completion proof, while preserving the first process error.
fn apply_supervisor_cleanup(
    process: &mut Result<ProcessTermination, EffectFailed>,
    reaped: &mut bool,
    cleanup: Result<(), EffectFailed>,
) {
    if let Err(cleanup) = cleanup {
        *reaped = false;
        match process {
            Err(primary) => {
                append_cleanup_failure(primary, "supervisor destruction failed", &cleanup);
            }
            Ok(_) => *process = Err(cleanup),
        }
    }
}

fn combine_process_and_output(
    process: Result<ProcessTermination, EffectFailed>,
    output: Result<OutputSpoolRef, EffectFailed>,
    context: &ExecutionContext,
    fallback_output: OutputSpoolRef,
) -> Result<(ProcessTermination, OutputSpoolRef, ProcessOutputState), EffectFailed> {
    match process {
        Ok(termination) => match output {
            Ok(output) => Ok((termination, output, ProcessOutputState::Complete)),
            Err(error)
                if matches!(
                    context,
                    ExecutionContext::Mutant(_) | ExecutionContext::EnvironmentHook
                ) && output_close_timed_out(&error) =>
            {
                Ok((
                    termination,
                    fallback_output,
                    ProcessOutputState::CloseTimedOut,
                ))
            }
            Err(error) => Err(error),
        },
        Err(error) => {
            if let Err(mut refusal) = output
                && is_output_admission_refusal(&refusal)
            {
                append_cleanup_failure(&mut refusal, "process shutdown failed", &error);
                Err(refusal)
            } else {
                Err(error)
            }
        }
    }
}

fn attach_failure(
    id: EffectId,
    attach: &ResourceError,
    cleanup: Option<&EffectFailed>,
) -> EffectFailed {
    let mut failure = resource_failure(
        id,
        "process.resource.attach",
        "attach resource supervisor",
        attach,
    );
    if let Some(cleanup) = cleanup {
        append_cleanup_failure(&mut failure, "spawned-child cleanup failed", cleanup);
    }
    failure
}

fn failed_attachment_outcome(
    id: EffectId,
    attach: &ResourceError,
    root_error: Option<&EffectFailed>,
    root_reaped: bool,
    supervisor_cleanup: Result<bool, EffectFailed>,
    disposal: Result<(), EffectFailed>,
) -> (EffectFailed, bool) {
    let reaped = root_reaped && matches!(supervisor_cleanup, Ok(true)) && disposal.is_ok();
    let mut primary = attach_failure(id, attach, root_error);
    if let Err(cleanup) = supervisor_cleanup {
        append_cleanup_failure(&mut primary, "supervisor cleanup failed", &cleanup);
    }
    if let Err(cleanup) = disposal {
        append_cleanup_failure(&mut primary, "supervisor destruction failed", &cleanup);
    }
    (primary, reaped)
}

async fn cleanup_after_failed_attachment(
    id: EffectId,
    supervisor: &mut BlockingOwner<ProcessSupervisor>,
    root_reaped: bool,
) -> Result<bool, EffectFailed> {
    let cleared = supervisor
        .run(id, ProcessSupervisor::terminate_after_failed_attachment)
        .await?
        .map_err(|error| {
            resource_failure(
                id,
                "process.resource.terminate",
                "clean up supervisor after failed attachment",
                &error,
            )
        })?;
    if cleared || !root_reaped {
        Ok(cleared)
    } else {
        await_tree_quiescence_after_root_reap(id, supervisor).await
    }
}

async fn terminate_supervised(
    id: EffectId,
    supervisor: &mut BlockingOwner<ProcessSupervisor>,
    authority: GroupSignalAuthority,
) -> Result<bool, EffectFailed> {
    supervisor
        .run(id, move |supervisor| supervisor.terminate(&authority))
        .await?
        .map_err(|error| {
            resource_failure(
                id,
                "process.resource.terminate",
                "terminate supervised process tree",
                &error,
            )
        })
}

fn io_failure(
    id: EffectId,
    code: impl Into<String>,
    operation: impl Into<String>,
    path: Option<Utf8PathBuf>,
    error: &std::io::Error,
) -> EffectFailed {
    EffectFailed {
        id,
        failure: EffectFailure::Io {
            code: code.into(),
            operation: operation.into(),
            path,
            message: error.to_string(),
        },
    }
}

fn resource_failure(
    id: EffectId,
    code: &'static str,
    operation: &'static str,
    error: &ResourceError,
) -> EffectFailed {
    EffectFailed {
        id,
        failure: EffectFailure::Io {
            code: code.into(),
            operation: operation.into(),
            path: None,
            message: error.to_string(),
        },
    }
}

pub(crate) fn exit_termination(status: std::process::ExitStatus) -> ProcessTermination {
    if let Some(code) = status.code() {
        return ProcessTermination::Exit(code);
    }
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        ProcessTermination::Exit(status.signal().map_or(-1, |signal| 128 + signal))
    }
    #[cfg(not(unix))]
    {
        ProcessTermination::Exit(-1)
    }
}

#[cfg(unix)]
fn native_argv(argv: &[CommandArg]) -> Result<Vec<OsString>, String> {
    use std::os::unix::ffi::OsStringExt;

    argv.iter()
        .map(|argument| match argument {
            CommandArg::Unix(bytes) => Ok(OsString::from_vec(bytes.clone())),
            CommandArg::Windows(_) => Err("Windows command argument used on Unix".into()),
        })
        .collect()
}

#[cfg(windows)]
fn native_argv(argv: &[CommandArg]) -> Result<Vec<OsString>, String> {
    use std::os::windows::ffi::OsStringExt;

    argv.iter()
        .map(|argument| match argument {
            CommandArg::Windows(wide) => Ok(OsString::from_wide(wide)),
            CommandArg::Unix(_) => Err("Unix command argument used on Windows".into()),
        })
        .collect()
}

#[cfg(not(any(unix, windows)))]
fn native_argv(_argv: &[CommandArg]) -> Result<Vec<OsString>, String> {
    Err("unsupported process platform".into())
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;
    use std::ffi::OsStr;
    use std::future::{pending, ready};
    use std::process::Stdio;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::time::Duration;

    use hoimin_core::{
        CommandArg, EffectFailed, EffectFailure, EffectId, MutationStatus, OutputSpoolRef,
        ProcessLimits, ProcessOutputState, ProcessTermination, RunProcess, classify_mutant_result,
    };
    use serde::Deserialize;
    use tokio::process::Command;

    use super::{
        CompletionGuard, ExecutionContext, POST_TERMINATION_GRACE,
        PROCESS_OUTPUT_CLOSE_TIMEOUT_CODE, ProcessCancellation, ProcessHandler, ProcessRequest,
        ProcessSelection, ProcessStartGate, abort_and_join, append_cleanup_failure, attach_failure,
        await_output, combine_process_and_output, select_output_result, select_process_result,
        wait_after_termination, wait_failure_after_cleanup,
    };
    use crate::resource::{PortableBackend, ResourceBackend, ResourceError};

    #[tokio::test]
    async fn shutdown_drain_reports_reap_output_and_close_status_separately() {
        let output = tempfile::tempdir().unwrap();
        let output = camino::Utf8PathBuf::from_path_buf(output.path().to_owned()).unwrap();
        let handler = ProcessHandler::new(
            ResourceBackend::Portable(PortableBackend::for_tests()),
            output,
        );

        let report = handler.drain_for_shutdown(Duration::from_secs(1)).await;

        assert!(report.all_reaped);
        assert!(report.output_drains_joined);
        assert_eq!(report.secondary_errors, Vec::<String>::new());
    }

    #[cfg(unix)]
    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/process_close_cutoff_fundedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/process_close_cutoff_expiredOnEntryStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/process_close_cutoff_expiredInQueueStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/process_close_cutoff_cancelledStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/process_close_cutoff_priorFailureStep_0.itf.json"))]
    fn shutdown_budget_refuses_late_backend_close(#[case] trace: &str) {
        let history = crate::quint_itf::states(trace);
        let expected = &history.last().unwrap()["s"];
        let closed = expected["closed"].as_bool().unwrap();
        let queued = expected["queued"].as_bool().unwrap();
        let waiting = expected["input"]["waiting"].as_bool().unwrap();
        let reaped = expected["input"]["reaped"].as_bool().unwrap();
        let output_joined = expected["input"]["outputJoined"].as_bool().unwrap();
        let output = tempfile::tempdir().unwrap();
        let backend = PortableBackend::for_tests_with_close_failure();
        let handler = ProcessHandler::new(
            ResourceBackend::Portable(backend.clone()),
            camino::Utf8PathBuf::from_path_buf(output.path().to_owned()).unwrap(),
        );
        handler
            .process_reap_failed
            .store(!reaped, Ordering::Release);
        handler
            .output_drain_failed
            .store(!output_joined, Ordering::Release);
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .max_blocking_threads(1)
            .build()
            .unwrap();
        let report = runtime.block_on(async {
            if closed {
                Some(handler.drain_for_shutdown(Duration::from_secs(1)).await)
            } else if queued {
                let (entered_tx, entered_rx) = tokio::sync::oneshot::channel();
                let (release_tx, release_rx) = std::sync::mpsc::channel();
                let blocker = tokio::task::spawn_blocking(move || {
                    entered_tx.send(()).unwrap();
                    release_rx.recv().unwrap();
                });
                entered_rx.await.unwrap();
                let report = if waiting {
                    Some(handler.drain_for_shutdown(Duration::from_millis(20)).await)
                } else {
                    let mut drain = Box::pin(handler.drain_for_shutdown(Duration::from_secs(1)));
                    std::future::poll_fn(|cx| {
                        assert!(std::future::Future::poll(drain.as_mut(), cx).is_pending());
                        std::task::Poll::Ready(())
                    })
                    .await;
                    drop(drain);
                    None
                };
                release_tx.send(()).unwrap();
                blocker.await.unwrap();
                report
            } else {
                Some(handler.drain_for_shutdown(Duration::ZERO).await)
            }
        });
        drop(runtime);

        assert_eq!(!backend.take_close_failure_for_tests(), closed);
        assert_eq!(report.is_some(), waiting);
        if let Some(report) = report {
            assert_eq!(report.all_reaped, expected["reaped"].as_bool().unwrap());
            assert_eq!(
                report.output_drains_joined,
                expected["outputJoined"].as_bool().unwrap()
            );
            let diagnostic = if closed {
                "injected portable close failure"
            } else {
                "process resource close exceeded shutdown budget"
            };
            assert_eq!(report.secondary_errors.len(), 1);
            assert!(report.secondary_errors[0].contains(diagnostic));
        }
    }

    #[test]
    fn shutdown_close_timeout_does_not_erase_completed_reap_proof() {
        let output = tempfile::tempdir().unwrap();

        let output = camino::Utf8PathBuf::from_path_buf(output.path().to_owned()).unwrap();
        let handler = ProcessHandler::new(
            ResourceBackend::Portable(PortableBackend::for_tests()),
            output,
        );
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .max_blocking_threads(1)
            .build()
            .unwrap();
        runtime.block_on(async move {
            let (entered_tx, entered_rx) = tokio::sync::oneshot::channel();
            let (release_tx, release_rx) = std::sync::mpsc::sync_channel(0);
            let blocker = tokio::task::spawn_blocking(move || {
                entered_tx.send(()).unwrap();
                release_rx.recv().unwrap();
            });
            entered_rx.await.unwrap();

            let report = handler.drain_for_shutdown(Duration::from_millis(20)).await;
            release_tx.send(()).unwrap();
            blocker.await.unwrap();

            assert!(report.all_reaped);
            assert!(report.output_drains_joined);
            assert_eq!(
                report.secondary_errors,
                ["process.resource.close: process resource close exceeded shutdown budget"]
            );
        });
    }

    #[tokio::test]
    async fn shutdown_drain_never_turns_failed_completion_proofs_into_quiescence() {
        let output = tempfile::tempdir().unwrap();
        let output = camino::Utf8PathBuf::from_path_buf(output.path().to_owned()).unwrap();
        let handler = ProcessHandler::new(
            ResourceBackend::Portable(PortableBackend::for_tests()),
            output,
        );
        handler.process_reap_failed.store(true, Ordering::Release);
        handler.output_drain_failed.store(true, Ordering::Release);

        let report = handler.drain_for_shutdown(Duration::from_secs(1)).await;

        assert!(!report.all_reaped);
        assert!(!report.output_drains_joined);
    }

    #[test]
    fn completion_guard_records_failure_unless_completion_is_explicitly_proven() {
        let active = AtomicUsize::new(0);
        let failed = AtomicBool::new(false);
        drop(CompletionGuard::enter(&active, &failed));

        assert_eq!(active.load(Ordering::Acquire), 0);
        assert!(failed.load(Ordering::Acquire));

        let active = AtomicUsize::new(0);
        let failed = AtomicBool::new(false);
        let mut completed = CompletionGuard::enter(&active, &failed);
        completed.complete();
        drop(completed);
        assert_eq!(active.load(Ordering::Acquire), 0);
        assert!(!failed.load(Ordering::Acquire));
    }

    struct DropFlag(Arc<AtomicBool>);

    impl Drop for DropFlag {
        fn drop(&mut self) {
            self.0.store(true, Ordering::Release);
        }
    }

    #[tokio::test]
    async fn aborting_an_output_task_waits_until_its_future_is_dropped() {
        let dropped = Arc::new(AtomicBool::new(false));
        let (started_tx, started_rx) = tokio::sync::oneshot::channel();
        let task_dropped = Arc::clone(&dropped);
        let drop_flag = DropFlag(task_dropped);
        let mut started_tx = Some(started_tx);
        let (polled_twice_tx, polled_twice_rx) = tokio::sync::oneshot::channel();
        let mut polled_twice_tx = Some(polled_twice_tx);
        let mut task = tokio::spawn(std::future::poll_fn(move |context| {
            let _guard = &drop_flag;
            if let Some(started_tx) = started_tx.take() {
                started_tx.send(()).unwrap();
                context.waker().wake_by_ref();
            } else {
                polled_twice_tx
                    .take()
                    .expect("fixture schedules one repoll")
                    .send(())
                    .unwrap();
            }
            std::task::Poll::<()>::Pending
        }));
        started_rx.await.unwrap();
        polled_twice_rx.await.unwrap();

        abort_and_join(&mut task).await;

        assert!(dropped.load(Ordering::Acquire));
    }

    #[tokio::test]
    async fn aborting_a_timed_out_collector_does_not_prove_output_quiescence() {
        let stdout = tokio::spawn(async { Ok(()) });
        let stderr = tokio::spawn(async { Ok(()) });
        let collector = tokio::spawn(async { pending::<std::io::Result<OutputSpoolRef>>().await });
        let active = AtomicUsize::new(0);
        let failed = AtomicBool::new(false);
        let completion = CompletionGuard::enter(&active, &failed);

        let outcome = await_output(
            EffectId(48),
            stdout,
            stderr,
            collector,
            tokio::time::Instant::now() + Duration::from_millis(20),
            None,
        )
        .await;
        assert!(!outcome.quiescent);
        drop(completion);

        assert_eq!(
            outcome.result.unwrap_err().failure.code(),
            "process.output.close.timeout"
        );
        assert!(failed.load(Ordering::Acquire));
    }

    #[tokio::test(start_paused = true)]
    async fn stdout_close_timeout_preserves_an_already_failed_stderr() {
        let stdout = tokio::spawn(pending::<std::io::Result<()>>());
        let stderr = tokio::spawn(async { Err(std::io::Error::other("fixture stderr failure")) });
        let collector = tokio::spawn(pending::<std::io::Result<OutputSpoolRef>>());

        let outcome = await_output(
            EffectId(48),
            stdout,
            stderr,
            collector,
            tokio::time::Instant::now() + POST_TERMINATION_GRACE,
            None,
        )
        .await;

        assert!(!outcome.quiescent);
        let error = combine_process_and_output(
            Ok(ProcessTermination::Exit(0)),
            outcome.result,
            &execution_context("mutant"),
            output_ref(),
        )
        .expect_err("a definite read error must stay fatal after the close timeout");
        assert_eq!(error.failure.code(), "process.stderr.read");
    }

    #[derive(Debug, Deserialize)]
    #[serde(deny_unknown_fields)]
    struct DrainCase {
        schema: u64,
        cleanup: [CleanupCase; 8],
        stdout: String,
        stderr: String,
        collector: String,
        collector_joined: bool,
        mutant_continues: bool,
        mutant_incomplete: bool,
        expected_source: Option<String>,
        expected_error: Option<String>,
    }

    #[derive(Debug, Deserialize)]
    #[serde(deny_unknown_fields)]
    struct CleanupCase {
        reaped: bool,
        scan: bool,
        monitor: bool,
        requests: u8,
    }

    fn drain_fixture_result<T>(source: &str, kind: &str, value: T) -> Result<T, EffectFailed> {
        let code = match kind {
            "complete" => return Ok(value),
            "close_timed_out" => PROCESS_OUTPUT_CLOSE_TIMEOUT_CODE,
            "failed" => "fixture.output.failure",
            other => panic!("unknown drain outcome {other}"),
        };
        Err(EffectFailed::other(EffectId(48), code, source))
    }

    fn drain_cases() -> Vec<DrainCase> {
        let cases: Vec<DrainCase> =
            include_str!("../../../../formal/HoiminOracle/corpus/process-output-drain.jsonl")
                .lines()
                .map(|line| serde_json::from_str(line).unwrap())
                .collect();
        assert_eq!(cases.len(), 27);
        let inputs: BTreeSet<_> = cases
            .iter()
            .map(|case| (&case.stdout, &case.stderr, &case.collector))
            .collect();
        assert_eq!(inputs.len(), 27);
        for case in &cases {
            assert_eq!(case.schema, 3);
            let inputs: BTreeSet<_> = case
                .cleanup
                .iter()
                .map(|row| (row.reaped, row.scan, row.monitor))
                .collect();
            assert_eq!(inputs.len(), 8);
        }
        cases
    }

    #[test]
    fn output_drain_failure_selection_matches_lean() {
        for case in drain_cases() {
            let actual = select_output_result(
                drain_fixture_result("stdout", &case.stdout, ()),
                drain_fixture_result("stderr", &case.stderr, ()),
                drain_fixture_result("collector", &case.collector, output_ref()),
            );
            let expected = match (&case.expected_source, &case.expected_error) {
                (Some(source), Some(error)) => drain_fixture_result(source, error, output_ref()),
                (None, None) => Ok(output_ref()),
                _ => panic!("incomplete expected drain failure: {case:?}"),
            };
            assert_eq!(actual, expected, "{case:?}");
        }
    }

    pub(super) fn drain_task<T: Send + 'static>(
        source: &'static str,
        kind: &str,
        value: T,
    ) -> tokio::task::JoinHandle<std::io::Result<T>> {
        match kind {
            "complete" => tokio::spawn(ready(Ok(value))),
            "failed" => tokio::spawn(ready(Err(std::io::Error::other(source)))),
            "close_timed_out" => tokio::spawn(pending()),
            other => panic!("unknown drain outcome {other}"),
        }
    }

    #[tokio::test(start_paused = true)]
    async fn output_join_evidence_matches_lean() {
        let output = tempfile::tempdir().unwrap();
        let path = camino::Utf8Path::from_path(output.path()).unwrap();
        for case in drain_cases() {
            for reaped in [true, false] {
                replay_output_join(&case, reaped, path).await;
            }
        }
    }

    async fn replay_output_join(case: &DrainCase, reaped: bool, path: &camino::Utf8Path) {
        let handler = ProcessHandler::new(
            ResourceBackend::Portable(PortableBackend::for_tests()),
            path.to_owned(),
        );
        let mut process =
            CompletionGuard::enter(&handler.active_processes, &handler.process_reap_failed);
        if reaped {
            process.complete();
        }
        drop(process);
        let enter =
            || CompletionGuard::enter(&handler.active_output_drains, &handler.output_drain_failed);
        let guard = enter();
        let stdout = drain_task("stdout", &case.stdout, ());
        let stderr = drain_task("stderr", &case.stderr, ());
        let collector = drain_task("collector", &case.collector, output_ref());
        // Each task is already finished or pending for the full shared grace period.
        while (case.stdout != "close_timed_out" && !stdout.is_finished())
            || (case.stderr != "close_timed_out" && !stderr.is_finished())
            || (case.collector != "close_timed_out" && !collector.is_finished())
        {
            tokio::task::yield_now().await;
        }
        let outcome = await_output(
            EffectId(48),
            stdout,
            stderr,
            collector,
            tokio::time::Instant::now() + POST_TERMINATION_GRACE,
            None,
        )
        .await;
        assert_eq!(outcome.quiescent, case.collector_joined, "{case:?}");
        let result = outcome.finish(guard);
        let code = match (
            case.expected_source.as_deref(),
            case.expected_error.as_deref(),
        ) {
            (None, None) => None,
            (Some(_), Some("close_timed_out")) => Some(PROCESS_OUTPUT_CLOSE_TIMEOUT_CODE),
            (Some("stdout"), Some("failed")) => Some("process.stdout.read"),
            (Some("stderr"), Some("failed")) => Some("process.stderr.read"),
            (Some("collector"), Some("failed")) => Some("process.output.write"),
            _ => panic!("invalid drain error: {case:?}"),
        };
        assert_eq!(
            result.as_ref().err().map(|err| err.failure.code()),
            code,
            "{case:?}"
        );
        let combined = combine_process_and_output(
            Ok(ProcessTermination::Exit(0)),
            result,
            &execution_context("mutant"),
            output_ref(),
        );
        assert_eq!(combined.is_ok(), case.mutant_continues, "{case:?}");
        assert_eq!(
            matches!(combined, Ok((_, _, ProcessOutputState::CloseTimedOut))),
            case.mutant_incomplete,
            "{case:?}"
        );

        // A later successful collector must preserve any earlier loss of evidence.
        let mut later = enter();
        later.complete();
        drop(later);
        let report = handler.drain_for_shutdown(Duration::from_secs(1)).await;
        assert_eq!(report.all_reaped, reaped, "{case:?}");
        assert_eq!(
            report.output_drains_joined, case.collector_joined,
            "{case:?}"
        );
        for row in case.cleanup.iter().filter(|row| row.reaped == reaped) {
            let admitted = crate::shell::drain_cleanup_admitted(&report, row.scan, row.monitor);
            assert_eq!(u8::from(admitted), row.requests, "{case:?} {row:?}");
        }
    }

    fn workspace_refusal_fixture(tag: &str) -> Option<crate::workspace::WorkspaceError> {
        use crate::workspace::WorkspaceError;

        match tag {
            "NoError" => None,
            "OwnedLimit" => Some(WorkspaceError::OwnedWorkspaceLimit {
                planned: 12,
                limit: 10,
            }),
            "Reserve" => Some(WorkspaceError::CopyFilesystemReserve {
                available: 4,
                reserve: 3,
                additional: 2,
            }),
            other => panic!("unknown modeled refusal {other}"),
        }
    }

    fn admission_diagnostic_fixture(tag: &str) -> (&'static str, String) {
        match tag {
            "PipeError" => ("process.stdout.read", "fixture stdout failure".into()),
            "CloseTimeout" => (
                PROCESS_OUTPUT_CLOSE_TIMEOUT_CODE,
                "timed out draining process output after termination".into(),
            ),
            "ProcessError" => (
                "process.resource.terminate",
                "fixture process failure".into(),
            ),
            refusal => {
                let error = workspace_refusal_fixture(refusal).unwrap();
                (error.code(), error.to_string())
            }
        }
    }

    fn spool_failure_fixture(tag: &str) -> Option<EffectFailed> {
        let id = EffectId(48);
        match tag {
            "NoError" => None,
            "SpoolError" => Some(super::collector_failure(
                id,
                &std::io::Error::other("fixture spool failure"),
            )),
            "AdmissionRefused" => Some(super::collector_failure(
                id,
                &std::io::Error::other(workspace_refusal_fixture("OwnedLimit").unwrap()),
            )),
            "JoinError" => Some(EffectFailed::other(
                id,
                "process.output.join",
                "fixture join failure",
            )),
            tag => {
                let (code, message) = admission_diagnostic_fixture(tag);
                Some(EffectFailed::other(id, code, message))
            }
        }
    }

    #[rstest::rstest]
    #[case::expired_collector(include_str!("../../../../formal/quint/traces/process_spool_failure_expiredCollectorStep_0.itf.json"))]
    #[case::prior_pipe_error(include_str!("../../../../formal/quint/traces/process_spool_failure_priorPipeErrorStep_0.itf.json"))]
    #[case::prior_join_error(include_str!("../../../../formal/quint/traces/process_spool_failure_priorJoinErrorStep_0.itf.json"))]
    #[case::duplicate_error(include_str!("../../../../formal/quint/traces/process_spool_failure_duplicateCollectorErrorStep_0.itf.json"))]
    #[case::ordinary_timeout(include_str!("../../../../formal/quint/traces/process_spool_failure_ordinaryTimeoutStep_0.itf.json"))]
    #[case::refused_admission(include_str!("../../../../formal/quint/traces/process_spool_failure_refusedAdmissionStep_0.itf.json"))]
    #[case::seed_0(include_str!("../../../../formal/quint/traces/process_spool_failure_0.itf.json"))]
    #[case::seed_1(include_str!("../../../../formal/quint/traces/process_spool_failure_1.itf.json"))]
    #[case::seed_2(include_str!("../../../../formal/quint/traces/process_spool_failure_2.itf.json"))]
    #[case::seed_3(include_str!("../../../../formal/quint/traces/process_spool_failure_3.itf.json"))]
    fn observed_spool_failure_matches_quint(#[case] trace: &str) {
        let history = crate::quint_itf::states(trace);
        let expected = &history.last().unwrap()["s"];
        let drain = spool_failure_fixture(expected["input"]["drain"]["tag"].as_str().unwrap());
        let observed = spool_failure_fixture(expected["recorded"]["tag"].as_str().unwrap());
        let result = super::preserve_observed_output_failure(
            drain.map_or_else(|| Ok(output_ref()), Err),
            observed,
        );
        let diagnostics = expected["diagnostics"].as_array().unwrap();
        if let Some(primary) = diagnostics.first() {
            let error = result.as_ref().unwrap_err();
            let primary = spool_failure_fixture(primary["tag"].as_str().unwrap()).unwrap();
            assert_eq!(error.failure.code(), primary.failure.code());
            let message = super::failure_message(error);
            assert_eq!(message.matches("; ").count(), diagnostics.len() - 1);
            let mut remaining = message;
            for item in diagnostics {
                let expected = spool_failure_fixture(item["tag"].as_str().unwrap()).unwrap();
                let detail = super::failure_message(&expected);
                assert_eq!(message.matches(detail).count(), 1);
                remaining = remaining
                    .split_once(detail)
                    .expect("diagnostics are in order")
                    .1;
            }
        } else {
            assert!(result.is_ok());
        }
        let classified = combine_process_and_output(
            Ok(ProcessTermination::Exit(0)),
            result,
            &execution_context("mutant"),
            output_ref(),
        );
        let degraded = expected["degraded"] == true;
        assert_eq!(classified.is_err(), !diagnostics.is_empty() && !degraded);
        assert_eq!(
            matches!(classified, Ok((_, _, ProcessOutputState::CloseTimedOut))),
            degraded,
        );
    }

    #[rstest::rstest]
    #[case::cutoff(include_str!("../../../../formal/quint/traces/process_output_admission_lostAtCutoffStep_0.itf.json"))]
    #[case::pipe(include_str!("../../../../formal/quint/traces/process_output_admission_lostToPipeStep_0.itf.json"))]
    #[case::simultaneous(include_str!("../../../../formal/quint/traces/process_output_admission_simultaneousStep_0.itf.json"))]
    #[case::duplicate(include_str!("../../../../formal/quint/traces/process_output_admission_duplicateStep_0.itf.json"))]
    #[case::ordinary_timeout(include_str!("../../../../formal/quint/traces/process_output_admission_ordinaryTimeoutStep_0.itf.json"))]
    #[case::ordinary_errors(include_str!("../../../../formal/quint/traces/process_output_admission_ordinaryErrorsStep_0.itf.json"))]
    #[case::seed_0(include_str!("../../../../formal/quint/traces/process_output_admission_0.itf.json"))]
    #[case::seed_1(include_str!("../../../../formal/quint/traces/process_output_admission_1.itf.json"))]
    #[case::seed_2(include_str!("../../../../formal/quint/traces/process_output_admission_2.itf.json"))]
    #[case::seed_3(include_str!("../../../../formal/quint/traces/process_output_admission_3.itf.json"))]
    #[tokio::test(start_paused = true)]
    async fn process_output_admission_matches_quint(#[case] trace: &str) {
        let history = crate::quint_itf::states(trace);
        let expected = &history.last().unwrap()["s"];
        let input = &expected["input"];
        let id = EffectId(48);
        let pipe_failed = input["pipeFailed"] == true;
        let stdout = tokio::spawn(async move {
            if pipe_failed {
                Err(std::io::Error::other("fixture stdout failure"))
            } else {
                Ok(())
            }
        });
        let collector_timed_out = input["collectorTimedOut"] == true;
        let workspace_error = workspace_refusal_fixture(input["refusal"]["tag"].as_str().unwrap());
        let collector = tokio::spawn(async move {
            if collector_timed_out {
                pending().await
            } else {
                workspace_error.map_or_else(
                    || Ok(output_ref()),
                    |error| Err(std::io::Error::other(error)),
                )
            }
        });
        let published = workspace_refusal_fixture(expected["published"]["tag"].as_str().unwrap())
            .map(|error| {
                let observed = super::output::SpoolFailure::new(id);
                observed.record(&std::io::Error::other(error));
                observed
            });
        let joined = await_output(
            id,
            stdout,
            tokio::spawn(async { Ok(()) }),
            collector,
            tokio::time::Instant::now() + Duration::from_millis(20),
            published.as_ref(),
        )
        .await;
        assert_eq!(joined.quiescent, expected["quiescent"] == true);
        let process = if input["processFailed"] == true {
            Err(EffectFailed::other(
                id,
                "process.resource.terminate",
                "fixture process failure",
            ))
        } else {
            Ok(ProcessTermination::Exit(0))
        };
        let actual = combine_process_and_output(
            process,
            joined.result,
            &execution_context("mutant"),
            output_ref(),
        );
        let diagnostics = expected["diagnostics"].as_array().unwrap();
        if diagnostics.is_empty() {
            let (_, _, state) = actual.unwrap();
            assert_eq!(
                state == ProcessOutputState::CloseTimedOut,
                expected["degraded"] == true
            );
        } else {
            let error = actual.unwrap_err();
            let primary = admission_diagnostic_fixture(diagnostics[0]["tag"].as_str().unwrap());
            assert_eq!(error.failure.code(), primary.0);
            let message = error.failure.message();
            let mut offset = 0;
            for diagnostic in diagnostics {
                let (_, detail) = admission_diagnostic_fixture(diagnostic["tag"].as_str().unwrap());
                let start = message[offset..]
                    .find(&detail)
                    .expect("diagnostic appears in model order");
                assert_eq!(message.matches(&detail).count(), 1);
                offset += start + detail.len();
            }
            assert_eq!(
                message.contains("; "),
                diagnostics.len() > 1,
                "only distinct diagnostics are appended"
            );
        }
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn settled_output_tasks_remain_joined_when_the_spool_write_fails() {
        let temporary = tempfile::tempdir().unwrap();
        let output = camino::Utf8PathBuf::from_path_buf(temporary.path().join("spool")).unwrap();
        let handler = Arc::new(ProcessHandler::new(
            ResourceBackend::Portable(PortableBackend::for_tests()),
            output.clone(),
        ));
        let start_gate = ProcessStartGate::new();
        let spawn_guard = start_gate.begin_spawn();
        let executable = std::env::current_exe().unwrap();
        let request = ProcessRequest::from(RunProcess {
            id: EffectId(49),
            context: hoimin_core::ProbeContext,
            argv: vec![
                native_test_arg(executable.as_os_str()),
                native_test_arg(OsStr::new("--list")),
            ],
            cwd: camino::Utf8PathBuf::from_path_buf(std::env::current_dir().unwrap()).unwrap(),
            limits: ProcessLimits {
                timeout: Duration::from_secs(5),
                max_output_bytes: 1024,
                max_memory_bytes: 256 * 1024 * 1024,
                max_processes: 8,
            },
        })
        .with_start_gate(start_gate.clone());
        let task = tokio::spawn({
            let handler = Arc::clone(&handler);
            async move { handler.run(request).await }
        });
        // Keep the synchronous spawn gate locked while allowing the runtime to make progress.
        tokio::task::block_in_place(|| {
            let setup_deadline = std::time::Instant::now() + Duration::from_secs(2);
            while !output.is_dir() {
                assert!(
                    std::time::Instant::now() < setup_deadline,
                    "process output directory was not prepared before spawn"
                );
                std::thread::sleep(Duration::from_millis(10));
            }
            std::fs::remove_dir(&output).unwrap();
            std::fs::write(&output, b"blocks spool creation").unwrap();
            drop(spawn_guard);
        });

        let error = task.await.unwrap().unwrap_err();
        assert_eq!(error.failure.code(), "process.output.write");
        let report = handler.drain_for_shutdown(Duration::from_secs(1)).await;
        assert!(report.all_reaped);
        assert!(
            report.output_drains_joined,
            "a terminal spool error must not erase the joined-task proof"
        );
    }

    pub(super) fn output_ref() -> OutputSpoolRef {
        OutputSpoolRef {
            token: "output".to_owned(),
            retained: 0,
            observed: 0,
        }
    }

    #[cfg(unix)]
    pub(super) fn native_test_arg(value: &OsStr) -> CommandArg {
        use std::os::unix::ffi::OsStrExt;

        CommandArg::Unix(value.as_bytes().to_vec())
    }

    #[cfg(windows)]
    pub(super) fn native_test_arg(value: &OsStr) -> CommandArg {
        use std::os::windows::ffi::OsStrExt;

        CommandArg::Windows(value.encode_wide().collect())
    }

    #[derive(Debug, Deserialize)]
    #[serde(deny_unknown_fields)]
    #[allow(clippy::struct_excessive_bools)]
    struct ProcessOutputCase {
        schema: u64,
        id: String,
        mode: String,
        execution: String,
        process: String,
        output: String,
        expected_fatal: bool,
        expected_failure_source: Option<String>,
        expected_status: Option<String>,
        expected_termination: Option<String>,
        expected_output_incomplete: bool,
        expected_diagnostic: bool,
        expected_continue: bool,
        input_termination: Option<String>,
    }

    fn named_termination(name: &str) -> ProcessTermination {
        match name {
            "exit_success" => ProcessTermination::Exit(0),
            "exit_failure" => ProcessTermination::Exit(7),
            "timeout" => ProcessTermination::Timeout,
            "out_of_memory" => ProcessTermination::OutOfMemory,
            "process_limit" => ProcessTermination::ProcessLimit,
            "cancelled" => ProcessTermination::Cancelled,
            other => panic!("unknown termination {other}"),
        }
    }

    fn named_status(name: &str) -> MutationStatus {
        match name {
            "killed" => MutationStatus::Killed,
            "survived" => MutationStatus::Survived,
            "timeout" => MutationStatus::Timeout,
            "out_of_memory" => MutationStatus::OutOfMemory,
            "process_limit" => MutationStatus::ProcessLimit,
            "not_run" => MutationStatus::NotRun,
            "error" => MutationStatus::Error,
            other => panic!("unknown status {other}"),
        }
    }

    fn process_output_cases() -> Vec<ProcessOutputCase> {
        const CORPUS: &str =
            include_str!("../../../../formal/HoiminOracle/corpus/process-output-outcome.jsonl");
        let cases = CORPUS
            .lines()
            .map(|line| serde_json::from_str::<ProcessOutputCase>(line).unwrap())
            .collect::<Vec<_>>();
        assert_eq!(cases.len(), 63);
        assert_eq!(
            cases
                .iter()
                .map(|case| case.id.as_str())
                .collect::<BTreeSet<_>>()
                .len(),
            63
        );
        cases
    }

    pub(super) fn execution_context(purpose: &str) -> ExecutionContext {
        match purpose {
            "probe" => ExecutionContext::Probe(hoimin_core::ProbeContext),
            "baseline" => ExecutionContext::Baseline(hoimin_core::BaselineContext {
                worker: 0,
                run_id: "run".into(),
            }),
            "mutant" => ExecutionContext::Mutant(hoimin_core::MutantContext {
                worker: 0,
                run_id: "run".into(),
                mutant_id: "mutant".into(),
            }),
            other => panic!("unknown execution purpose {other}"),
        }
    }

    fn process_output_fixture_failure(source: &str, output: &str) -> EffectFailed {
        let (code, message) = match (source, output) {
            ("process", _) => ("process.wait.failed", "fixture process failure"),
            ("output", "close_timed_out") => {
                (PROCESS_OUTPUT_CLOSE_TIMEOUT_CODE, "fixture output timeout")
            }
            ("output", "failed") => ("process.stdout.read", "fixture output failure"),
            _ => panic!("unknown fixture failure {source} for output {output}"),
        };
        EffectFailed::other(EffectId(7), code, message)
    }

    fn combine_process_output_case(
        case: &ProcessOutputCase,
    ) -> Result<(ProcessTermination, OutputSpoolRef, ProcessOutputState), EffectFailed> {
        let process = match case.input_termination.as_deref() {
            Some(termination) => Ok(named_termination(termination)),
            None => Err(process_output_fixture_failure("process", &case.output)),
        };
        let collected = OutputSpoolRef {
            token: "collected".to_owned(),
            retained: 3,
            observed: 5,
        };
        let fallback = output_ref();
        let output = match case.output.as_str() {
            "complete" => Ok(collected),
            _ => Err(process_output_fixture_failure("output", &case.output)),
        };
        let context = execution_context(&case.execution);
        combine_process_and_output(process, output, &context, fallback)
    }

    #[test]
    fn output_admission_refusal_preserves_the_supervisor_failure_as_secondary() {
        let admission = EffectFailed::other(
            EffectId(7),
            hoimin_core::WORKSPACE_SIZE_EXCEEDED,
            "spool write refused",
        );
        let supervisor = EffectFailed::other(
            EffectId(7),
            "process.resource.terminate",
            "termination denied",
        );

        let failure = combine_process_and_output(
            Err(supervisor),
            Err(admission),
            &ExecutionContext::Probe(hoimin_core::ProbeContext),
            output_ref(),
        )
        .unwrap_err();

        assert_eq!(failure.failure.code(), hoimin_core::WORKSPACE_SIZE_EXCEEDED);
        assert!(failure.failure.message().contains("termination denied"));
    }

    #[test]
    fn process_output_combiner_matches_every_lean_decision_row() {
        let cases = process_output_cases();
        for case in &cases {
            assert_eq!(case.schema, 2, "{}", case.id);
            assert_eq!(case.mode, "strict", "{}", case.id);
            assert_eq!(case.expected_continue, !case.expected_fatal, "{}", case.id);
            assert_eq!(case.process == "failed", case.input_termination.is_none());
            assert_eq!(case.expected_fatal, case.expected_failure_source.is_some());
        }
        for case in cases.iter().filter(|case| case.expected_fatal) {
            let actual = combine_process_output_case(case);
            let source = case.expected_failure_source.as_deref().unwrap();
            assert_eq!(
                actual,
                Err(process_output_fixture_failure(source, &case.output)),
                "{}",
                case.id
            );
        }
        for case in cases.iter().filter(|case| !case.expected_fatal) {
            let (termination, output, output_state) = combine_process_output_case(case).unwrap();
            let expected_output = [
                OutputSpoolRef {
                    token: "collected".to_owned(),
                    retained: 3,
                    observed: 5,
                },
                output_ref(),
            ];

            assert_eq!(
                Some(termination),
                case.expected_termination.as_deref().map(named_termination),
                "{}",
                case.id
            );
            assert_eq!(
                output_state == ProcessOutputState::CloseTimedOut,
                case.expected_output_incomplete,
                "{}",
                case.id
            );
            assert_eq!(
                output_state == ProcessOutputState::CloseTimedOut,
                case.expected_diagnostic,
                "{}",
                case.id
            );
            assert_eq!(
                output,
                expected_output[usize::from(case.expected_output_incomplete)],
                "{}",
                case.id
            );
        }
        for case in cases
            .iter()
            .filter(|case| !case.expected_fatal && case.execution == "mutant")
        {
            let (termination, _, output_state) = combine_process_output_case(case).unwrap();

            assert_eq!(
                classify_mutant_result(termination, output_state),
                named_status(case.expected_status.as_deref().unwrap()),
                "{}",
                case.id
            );
        }
        for case in cases
            .iter()
            .filter(|case| !case.expected_fatal && case.execution != "mutant")
        {
            assert!(case.expected_status.is_none(), "{}", case.id);
        }
    }

    #[test]
    #[ignore = "subprocess fixture for bounded reap tests"]
    fn root_child_fixture_waits() {
        std::thread::sleep(Duration::from_secs(10));
    }

    #[tokio::test]
    async fn aborting_the_caller_does_not_report_quiescence_before_reap_and_output_drain() {
        let output = tempfile::tempdir().unwrap();
        let output = camino::Utf8PathBuf::from_path_buf(output.path().to_owned()).unwrap();
        let handler = Arc::new(ProcessHandler::new(
            ResourceBackend::Portable(PortableBackend::for_tests()),
            output,
        ));
        let cancellation = ProcessCancellation::new();
        let executable = std::env::current_exe().unwrap();
        let request = ProcessRequest::from(RunProcess {
            id: EffectId(48),
            context: hoimin_core::ProbeContext,
            argv: vec![
                native_test_arg(executable.as_os_str()),
                native_test_arg(OsStr::new("--ignored")),
                native_test_arg(OsStr::new("--exact")),
                native_test_arg(OsStr::new("process::tests::root_child_fixture_waits")),
            ],
            cwd: camino::Utf8PathBuf::from_path_buf(std::env::current_dir().unwrap()).unwrap(),
            limits: ProcessLimits {
                timeout: Duration::from_secs(10),
                max_output_bytes: 1024,
                max_memory_bytes: 256 * 1024 * 1024,
                max_processes: 8,
            },
        })
        .with_cancellation(cancellation.clone());
        let task = tokio::spawn({
            let handler = Arc::clone(&handler);
            async move { handler.run(request).await }
        });

        let started_deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while handler.active_processes.load(Ordering::Acquire) == 0 {
            assert!(
                tokio::time::Instant::now() < started_deadline,
                "fixture process did not enter the active-process registry"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }

        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
        let premature = handler.drain_for_shutdown(Duration::from_millis(20)).await;
        assert!(
            !premature.all_reaped || !premature.output_drains_joined,
            "aborting the caller falsely reported child and output quiescence"
        );

        cancellation.cancel();
        let drained = handler.drain_for_shutdown(Duration::from_secs(3)).await;
        assert!(
            drained.all_reaped,
            "child was not reaped after cancellation"
        );
        assert!(
            drained.output_drains_joined,
            "output drains did not join after cancellation"
        );
    }

    #[tokio::test]
    async fn wait_after_termination_reaps_the_root_child() {
        let mut child = Command::new(std::env::current_exe().unwrap())
            .arg("--list")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();

        wait_after_termination(EffectId(43), &mut child)
            .await
            .unwrap();

        assert_eq!(child.id(), None);
    }

    #[tokio::test]
    async fn wait_after_termination_kills_and_reaps_after_grace_expires() {
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args([
                "--ignored",
                "--exact",
                "process::tests::root_child_fixture_waits",
            ])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let started = tokio::time::Instant::now();

        wait_after_termination(EffectId(45), &mut child)
            .await
            .unwrap();

        let elapsed = started.elapsed();
        assert!(elapsed >= POST_TERMINATION_GRACE);
        assert!(
            elapsed < Duration::from_secs(5),
            "root kill and bounded reap took {elapsed:?}"
        );
        assert_eq!(child.id(), None);
    }

    #[test]
    fn cancellation_and_spawn_are_linearized_by_the_spawn_gate() {
        let cancellation = ProcessCancellation::new();
        let spawn = cancellation.begin_spawn();
        let worker_cancellation = cancellation.clone();
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            started_tx.send(()).unwrap();
            worker_cancellation.cancel();
        });
        started_rx.recv().unwrap();
        std::thread::sleep(Duration::from_millis(20));

        assert!(!cancellation.is_cancelled());

        drop(spawn);
        worker.join().unwrap();

        assert!(cancellation.is_cancelled());
    }

    #[test]
    fn external_request_and_spawn_are_linearized_by_the_same_gate() {
        let request = ProcessStartGate::new();
        let spawn = request.begin_spawn();
        let worker_request = request.clone();
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            started_tx.send(()).unwrap();
            worker_request.cancel();
        });
        started_rx.recv().unwrap();
        std::thread::sleep(Duration::from_millis(20));

        assert!(!request.is_cancelled());

        drop(spawn);
        worker.join().unwrap();

        assert!(request.is_cancelled());
    }

    #[test]
    fn process_error_precedes_output_cleanup_error() {
        let primary = EffectFailed::other(EffectId(41), "process.resource.terminate", "primary");
        let cleanup = EffectFailed::other(EffectId(41), "process.output.close.timeout", "cleanup");

        let error = combine_process_and_output(
            Err(primary.clone()),
            Err(cleanup),
            &execution_context("mutant"),
            output_ref(),
        )
        .expect_err("primary process failure wins");

        assert_eq!(error, primary);
    }

    #[test]
    fn cleanup_failures_preserve_primary_error_and_append_details_in_order() {
        let mut primary = EffectFailed {
            id: EffectId(44),
            failure: EffectFailure::Io {
                code: "process.resource.terminate".into(),
                operation: "terminate supervised process tree".into(),
                path: None,
                message: "primary termination failure".into(),
            },
        };
        let root_kill = EffectFailed::other(EffectId(44), "process.kill", "root kill detail");
        let tree_retry = EffectFailed::other(
            EffectId(44),
            "process.resource.terminate",
            "tree retry detail",
        );

        append_cleanup_failure(&mut primary, "direct root kill failed", &root_kill);
        append_cleanup_failure(
            &mut primary,
            "supervisor termination retry failed",
            &tree_retry,
        );

        assert_eq!(primary.id, EffectId(44));
        assert!(matches!(
            primary.failure,
            EffectFailure::Io {
                ref code,
                ref operation,
                ref message,
                ..
            } if code == "process.resource.terminate"
                && operation == "terminate supervised process tree"
                && message.starts_with("primary termination failure")
                && message.ends_with(
                    "direct root kill failed: root kill detail; \
                     supervisor termination retry failed: tree retry detail"
                )
        ));
    }

    #[tokio::test]
    async fn wait_error_cleanup_runs_and_preserves_the_primary_failure() {
        let cleanup_ran = AtomicBool::new(false);
        let wait_error = std::io::Error::other("wait failed");

        let error = wait_failure_after_cleanup(EffectId(46), &wait_error, async {
            cleanup_ran.store(true, Ordering::SeqCst);
            Ok(())
        })
        .await;

        assert!(cleanup_ran.load(Ordering::SeqCst));
        assert!(matches!(
            error.failure,
            EffectFailure::Io {
                ref code,
                ref operation,
                ref message,
                ..
            } if code == "process.wait"
                && operation == "wait for process"
                && message == "wait failed"
        ));
    }

    #[tokio::test]
    async fn wait_error_cleanup_appends_cleanup_failure_to_the_primary_error() {
        let cleanup_ran = AtomicBool::new(false);
        let wait_error = std::io::Error::other("wait failed");
        let cleanup = EffectFailed::other(
            EffectId(47),
            "process.resource.terminate",
            "tree cleanup failed",
        );

        let error = wait_failure_after_cleanup(EffectId(47), &wait_error, async {
            cleanup_ran.store(true, Ordering::SeqCst);
            Err(cleanup)
        })
        .await;

        assert!(cleanup_ran.load(Ordering::SeqCst));
        assert!(matches!(
            error.failure,
            EffectFailure::Io {
                ref code,
                ref operation,
                ref message,
                ..
            } if code == "process.wait"
                && operation == "wait for process"
                && message == "wait failed; supervised cleanup after wait error failed: \
                    tree cleanup failed"
        ));
    }

    #[test]
    fn mutant_output_close_timeout_preserves_the_known_termination() {
        let cleanup = EffectFailed::other(EffectId(42), "process.output.close.timeout", "cleanup");
        let fallback = output_ref();

        let result = combine_process_and_output(
            Ok(ProcessTermination::Timeout),
            Err(cleanup),
            &execution_context("mutant"),
            fallback.clone(),
        )
        .expect("mutant close timeout is a classified result");

        assert_eq!(
            result,
            (
                ProcessTermination::Timeout,
                fallback,
                ProcessOutputState::CloseTimedOut
            )
        );
    }

    #[test]
    fn complete_output_preserves_normal_classification_inputs() {
        let output = output_ref();

        let result = combine_process_and_output(
            Ok(ProcessTermination::Exit(0)),
            Ok(output.clone()),
            &execution_context("mutant"),
            output_ref(),
        )
        .expect("complete output is returned");

        assert_eq!(
            result,
            (
                ProcessTermination::Exit(0),
                output,
                ProcessOutputState::Complete
            )
        );
    }

    #[test]
    fn baseline_output_close_timeout_remains_fatal() {
        let cleanup = EffectFailed::other(EffectId(42), "process.output.close.timeout", "cleanup");

        let error = combine_process_and_output(
            Ok(ProcessTermination::Exit(0)),
            Err(cleanup.clone()),
            &execution_context("baseline"),
            output_ref(),
        )
        .expect_err("a real baseline worker keeps output cleanup failure fatal");

        assert_eq!(error, cleanup);
    }

    #[test]
    fn probe_output_close_timeout_remains_fatal() {
        let cleanup = EffectFailed::other(EffectId(42), "process.output.close.timeout", "cleanup");
        let context = execution_context("probe");

        let error = combine_process_and_output(
            Ok(ProcessTermination::Exit(0)),
            Err(cleanup.clone()),
            &context,
            output_ref(),
        )
        .unwrap_err();

        assert_eq!(error, cleanup);
    }

    #[test]
    fn mutant_output_io_failure_remains_fatal() {
        let failure = EffectFailed::other(EffectId(42), "process.stdout.read", "read failed");

        let error = combine_process_and_output(
            Ok(ProcessTermination::Exit(0)),
            Err(failure.clone()),
            &execution_context("mutant"),
            output_ref(),
        )
        .expect_err("ordinary output failures remain fatal");

        assert_eq!(error, failure);
    }

    #[test]
    fn attach_failure_preserves_cleanup_failure_detail() {
        let cleanup =
            EffectFailed::other(EffectId(43), "process.wait.timeout", "cleanup timed out");

        let attach = ResourceError::MissingProcessId;

        let error = attach_failure(EffectId(43), &attach, Some(&cleanup));

        assert_eq!(error.id, EffectId(43));
        assert!(matches!(
            error.failure,
            EffectFailure::Io { ref code, ref message, .. }
                if code == "process.resource.attach"
                    && message.contains("spawned process did not expose a process id")
                    && message.contains("cleanup timed out")
        ));
    }

    #[tokio::test]
    async fn cancellation_and_timeout_precede_a_simultaneous_exit() {
        let cancelled = select_process_result(ready(7_u8), ready(()), ready(())).await;
        assert_eq!(cancelled, ProcessSelection::Cancelled);

        let timed_out = select_process_result(ready(7_u8), pending::<()>(), ready(())).await;
        assert_eq!(timed_out, ProcessSelection::Timeout);
    }
    #[rstest::rstest]
    #[case::termination(|| std::panic::catch_unwind(|| named_termination("unknown")).is_err())]
    #[case::status(|| std::panic::catch_unwind(|| named_status("unknown")).is_err())]
    #[case::execution_context(|| std::panic::catch_unwind(|| execution_context("unknown")).is_err())]
    #[case::output(|| {
        let mut case = process_output_cases().into_iter().next().unwrap();
        case.output = "unknown".to_owned();
        std::panic::catch_unwind(|| combine_process_output_case(&case)).is_err()
    })]
    fn coverage_tests_oracle_decoder_rejects_unknown_wire_values(#[case] rejects: fn() -> bool) {
        let rejected = rejects();

        assert!(rejected);
    }
}

#[cfg(test)]
mod admission_reads;

#[cfg(test)]
mod drain_accounting;

#[cfg(test)]
mod context_tests;

#[cfg(test)]
mod coverage_tests;
