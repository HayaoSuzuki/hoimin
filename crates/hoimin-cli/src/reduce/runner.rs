//! Owns copy/reset, cancellation, disk observation and child-tree shutdown.
use super::{
    artifact_rollback::PublishedArtifact,
    artifacts::{Artifacts, StagedArtifact, disk_policy, fits_on_disk},
    input::{Files, Input},
};
use crate::interrupt::InterruptMonitor;
use crate::process::{
    PROCESS_RUN_DEADLINE_BEFORE_SPAWN, ProcessCancellation, ProcessHandler, ProcessRequest,
};
use crate::workspace::{
    DiskMeter, DiskMonitor, DiskWriteBudget, ManagedChild, ManagedRunRoot, SystemAvailableSpace,
    WorkspaceError, WorkspaceHandler,
};
use camino::Utf8PathBuf;
use hoimin_core::{
    BaselineContext, EffectFailed, EffectId, FILESYSTEM_RESERVE_REACHED, MutantContext,
    MutationCandidate, ProcessFinished, ProcessLimits, ProcessTermination, RunConfig, RunProcess,
    WORKSPACE_SIZE_EXCEEDED,
};
use serde::Serialize;
use std::{
    collections::BTreeMap,
    ffi::OsString,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio::time::Instant;

#[path = "runner_output.rs"]
mod output_copy;
#[path = "runner_preparation.rs"]
mod preparation;
#[path = "runner_trial.rs"]
mod trial;
pub(super) use output_copy::{StageFailure, StageTask, discard};
pub(super) use preparation::{SetupFailure, SetupReportRoots};

const SHUTDOWN_GRACE: Duration = Duration::from_secs(2);

#[cfg(test)]
type AfterPreflight = Box<dyn FnOnce(&ManagedRunRoot) + Send>;

#[cfg(test)]
type BeforeMonitor = Box<dyn FnOnce(&ManagedRunRoot) -> std::io::Result<()> + Send>;

#[cfg(test)]
enum PreparationHook {
    AfterPreflight(AfterPreflight),
    BeforeMonitor(BeforeMonitor),
}

// Normal cleanup can spend the unconsumed run budget. A stopped search gets
// only the shutdown grace, never extending the original deadline plus grace.
fn finalization_deadline(run_deadline: Instant, stopped: bool, now: Instant) -> Instant {
    let deadline = run_deadline
        .checked_add(SHUTDOWN_GRACE)
        .unwrap_or(run_deadline);
    if stopped {
        deadline.min(now + SHUTDOWN_GRACE)
    } else {
        deadline
    }
}

#[derive(Debug, Clone, Serialize)]
pub(super) struct Observation {
    pub index: u64,
    pub timeout_ns: u128,
    pub effective_timeout_ns: u128,
    pub variant: u64,
    pub mutant: Option<String>,
    pub elapsed_ns: u128,
    pub termination: ProcessTermination,
    pub output: String,
    pub retained: u64,
    pub observed: u64,
}
#[derive(Debug, Clone, Serialize)]
pub(super) struct Stop {
    pub reason: String,
    pub exit_code: i32,
}
impl Stop {
    #[allow(
        clippy::needless_pass_by_value,
        reason = "accepts owned errors directly as a map_err conversion"
    )]
    pub fn infrastructure(reason: impl ToString) -> Self {
        Self {
            reason: reason.to_string(),
            exit_code: 3,
        }
    }
    pub fn budget() -> Self {
        Self {
            reason: "total_timeout".into(),
            exit_code: 4,
        }
    }
    pub fn interrupt(signal: Result<(), String>) -> Self {
        Self {
            reason: signal.err().unwrap_or_else(|| "cancelled".into()),
            exit_code: 130,
        }
    }

    fn disk_failure(failure: &hoimin_core::DiskFailure) -> Self {
        Self {
            reason: format!("disk: {failure:?}"),
            exit_code: 4,
        }
    }

    fn workspace_effect(error: &EffectFailed) -> Self {
        let failure = &error.failure;
        match failure.code() {
            PROCESS_RUN_DEADLINE_BEFORE_SPAWN => Self::budget(),
            WORKSPACE_SIZE_EXCEEDED | FILESYSTEM_RESERVE_REACHED | "workspace.copy.limit" => Self {
                reason: format!("{} ({})", failure.code(), failure.message()),
                exit_code: 4,
            },
            _ => Self::infrastructure(format!("{error:?}")),
        }
    }

    fn workspace_write(error: WorkspaceError) -> Self {
        match error {
            disk @ (WorkspaceError::CopyFilesystemReserve { .. }
            | WorkspaceError::OwnedWorkspaceLimit { .. }) => Self {
                reason: format!("{} ({disk})", disk.code()),
                exit_code: 4,
            },
            other => Self::infrastructure(other),
        }
    }
}

impl From<String> for Stop {
    fn from(reason: String) -> Self {
        Self {
            reason,
            exit_code: 2,
        }
    }
}
enum ExecutionRootState {
    DrainUnproven,
    Quiescent,
    Removed,
}

pub(super) enum IntegrityFailure {
    Check(Stop),
    Unconfirmed(Stop),
}

#[cfg(test)]
type TrialIoFault = (
    &'static str,
    Box<dyn FnOnce() -> std::io::Result<()> + Send>,
);

pub(super) struct Runner {
    workspace: WorkspaceHandler,
    trial_preparation: Option<trial::TrialPreparation>,
    artifact_work: Option<output_copy::ArtifactWork>,
    spool: Option<Arc<ManagedChild>>,
    process: ProcessHandler,
    root: Arc<ManagedRunRoot>,
    monitor: DiskMonitor,
    inherited: BTreeMap<OsString, OsString>,
    config: RunConfig,
    output: Utf8PathBuf,
    pub artifacts: Artifacts,
    shutdown_deadline: Option<Instant>,
    execution_root: ExecutionRootState,
    monitor_stopped: bool,
    pub observations: Vec<Observation>,
    pub run_id: String,
    pub snapshot_hash: String,
    pub start: Instant,
    pub deadline: Instant,
    interrupts: InterruptMonitor,
    interrupt_seen: bool,
    #[cfg(test)]
    trial_io_fault: Option<TrialIoFault>,
    #[cfg(test)]
    output_copy_fault: Option<TrialIoFault>,
    #[cfg(test)]
    final_artifact_fault: Option<TrialIoFault>,
    #[cfg(test)]
    diff_rollback_fault: Option<TrialIoFault>,
    #[cfg(test)]
    integrity_pause: Option<Box<dyn FnOnce() + Send>>,
}
impl Runner {
    pub async fn new(
        input: &Input,
        artifacts: Artifacts,
        start: Instant,
        deadline: Instant,
        interrupts: InterruptMonitor,
    ) -> Result<Self, (SetupFailure, InterruptMonitor)> {
        Self::new_under(
            input,
            artifacts,
            start,
            deadline,
            std::env::temp_dir(),
            interrupts,
            #[cfg(test)]
            None,
        )
        .await
    }

    async fn new_under(
        input: &Input,
        artifacts: Artifacts,
        start: Instant,
        deadline: Instant,
        temporary_parent: std::path::PathBuf,
        mut interrupts: InterruptMonitor,
        #[cfg(test)] hook: Option<PreparationHook>,
    ) -> Result<Self, (SetupFailure, InterruptMonitor)> {
        let config = input.config.clone();
        let Ok(output) = Utf8PathBuf::from_path_buf(input.output.clone()) else {
            return Err((
                SetupFailure::without_root(Stop::infrastructure("output is not UTF-8"), deadline),
                interrupts,
            ));
        };
        let inherited = std::env::vars_os().collect();
        let prepared = match preparation::prepare(
            config,
            temporary_parent,
            artifacts.clone(),
            output.clone(),
            deadline,
            &mut interrupts,
            #[cfg(test)]
            hook,
        )
        .await
        {
            Ok(prepared) => prepared,
            Err(failure) => return Err((failure, interrupts)),
        };
        let runner = Self {
            workspace: prepared.workspace,
            trial_preparation: None,
            artifact_work: None,
            root: prepared.rollback.transfer(),
            process: prepared.process,
            spool: Some(Arc::new(prepared.spool)),
            monitor: prepared.monitor,
            inherited,
            config: input.config.clone(),
            output,
            artifacts,
            shutdown_deadline: None,
            execution_root: ExecutionRootState::DrainUnproven,
            monitor_stopped: false,
            observations: Vec::new(),
            run_id: uuid::Uuid::new_v4().to_string(),
            snapshot_hash: prepared.snapshot_hash,
            start,
            deadline,
            interrupts,
            interrupt_seen: false,
            #[cfg(test)]
            trial_io_fault: None,
            #[cfg(test)]
            output_copy_fault: None,
            #[cfg(test)]
            final_artifact_fault: None,
            #[cfg(test)]
            diff_rollback_fault: None,
            #[cfg(test)]
            integrity_pause: None,
        };
        Ok(runner)
    }

    #[cfg(test)]
    async fn new_for_test(
        input: &Input,
        artifacts: Artifacts,
        start: Instant,
        deadline: Instant,
        temporary_parent: std::path::PathBuf,
        interrupts: InterruptMonitor,
        hook: Option<PreparationHook>,
    ) -> Result<Self, SetupFailure> {
        Self::new_under(
            input,
            artifacts,
            start,
            deadline,
            temporary_parent,
            interrupts,
            hook,
        )
        .await
        .map_err(|(failure, _)| failure)
    }
    pub fn normal_timeout(&self) -> Duration {
        self.config.limits.baseline_timeout.get()
    }
    pub fn tick(&self) -> u128 {
        self.start.elapsed().as_nanos()
    }
    pub fn remaining(&self) -> Duration {
        self.deadline.saturating_duration_since(Instant::now())
    }
    pub fn check_deadline(&self) -> Result<(), Stop> {
        if Instant::now() >= self.deadline {
            Err(Stop::budget())
        } else {
            Ok(())
        }
    }

    #[allow(
        clippy::too_many_lines,
        reason = "cancellation, output preservation and process admission form one lifecycle"
    )]
    pub async fn execute(
        &mut self,
        variant: u64,
        files: Arc<Files>,
        mutant: Option<&MutationCandidate>,
        timeout: Duration,
    ) -> Result<Observation, Stop> {
        if self.artifact_work.is_some() {
            return Err(Stop::infrastructure(
                "previous artifact work has not joined",
            ));
        }
        let owned_bytes = self.check_execution_disk().await?;
        self.prepare_trial(owned_bytes, files, mutant.cloned())
            .await?;
        let mut environment = self
            .workspace
            .command_environment(0, &self.inherited)
            .map_err(Stop::infrastructure)?;
        // Reset, edited files, and the mutation can change owned bytes.
        let owned_bytes = self.check_execution_disk().await?;
        let output_budget = DiskWriteBudget::new(
            disk_policy(&self.config.limits),
            Some(owned_bytes),
            self.disk_meter()?,
        );
        let index = self.observations.len() as u64;
        let cancellation = ProcessCancellation::new();
        crate::shell::set_execution_metadata(
            &mut environment,
            &self.run_id,
            mutant.map(|m| m.id.as_str()),
        );
        let limits = ProcessLimits {
            timeout: timeout.min(self.remaining()),
            max_output_bytes: self.config.limits.max_output.get(),
            max_memory_bytes: self.config.limits.max_memory.get(),
            max_processes: u32::try_from(self.config.limits.max_processes.get())
                .map_err(Stop::infrastructure)?,
        };
        let request = match mutant {
            Some(candidate) => self.request(
                index,
                MutantContext {
                    worker: 0,
                    run_id: self.run_id.clone(),
                    mutant_id: candidate.id.clone(),
                },
                environment,
                limits,
                cancellation.clone(),
            ),
            None => self.request(
                index,
                BaselineContext {
                    worker: 0,
                    run_id: self.run_id.clone(),
                },
                environment,
                limits,
                cancellation.clone(),
            ),
        }
        .with_output_budget(output_budget);
        let mut disk = self.monitor.stop_receiver();
        if disk.borrow().is_some() {
            return Err(Stop {
                reason: format!("disk: {:?}", disk.borrow().as_ref()),
                exit_code: 4,
            });
        }
        let process = self.process.clone();
        let execution = process.run(request);
        tokio::pin!(execution);
        let (result, interrupted) = tokio::select! {
            biased;
            ()=tokio::time::sleep_until(self.deadline) => (Err(Stop::budget()),true),
            signal=self.interrupts.first() => (Err(self.observe_interrupt(signal)),true),
            _=disk.changed() => (Err(Stop {reason:format!("disk: {:?}",disk.borrow().as_ref()),exit_code:4}),true),
            result=&mut execution => (result.map_err(|error| Stop::workspace_effect(&error)),false),
        };
        if interrupted {
            cancellation.cancel();
            let cutoff = *self
                .shutdown_deadline
                .get_or_insert_with(|| finalization_deadline(self.deadline, true, Instant::now()));
            let _ = tokio::time::timeout_at(cutoff, &mut execution).await;
        }
        let finished: ProcessFinished = result?;
        let path = self
            .process
            .spool_path(&finished.output)
            .map_err(Stop::infrastructure)?;
        let output = format!("execution-{index}.bin");
        self.store_trial_output(&output, path.as_std_path(), finished.output.retained)
            .await?;
        let observation = Observation {
            index,
            timeout_ns: timeout.as_nanos(),
            effective_timeout_ns: limits.timeout.as_nanos(),
            variant,
            mutant: mutant.map(|m| m.id.clone()),
            elapsed_ns: finished.elapsed.as_nanos(),
            termination: finished.termination,
            output,
            retained: finished.output.retained,
            observed: finished.output.observed,
        };
        self.observations.push(observation.clone());
        crate::io_faults::checked_io!("reduce.output.remove_spool", std::fs::remove_file(path))
            .map_err(Stop::infrastructure)?;
        self.check_deadline()?;
        if !finished.output_state.is_complete() {
            return Err(Stop::infrastructure("incomplete process output"));
        }
        if !matches!(observation.termination, ProcessTermination::Exit(_)) {
            return Err(Stop {
                reason: format!(
                    "process resource/termination: {:?}",
                    observation.termination
                ),
                exit_code: 4,
            });
        }
        if mutant.is_none() && observation.elapsed_ns == 0 {
            return Err(Stop::infrastructure(
                "measurement_error: observed zero duration",
            ));
        }
        Ok(observation)
    }
    fn request<C>(
        &self,
        index: u64,
        context: C,
        environment: crate::workspace::CommandEnvironment,
        limits: ProcessLimits,
        cancellation: ProcessCancellation,
    ) -> ProcessRequest
    where
        ProcessRequest: From<RunProcess<C>>,
    {
        ProcessRequest::from(RunProcess {
            id: EffectId(index + 10),
            context,
            argv: self.config.test_argv.clone(),
            cwd: environment.cwd.clone(),
            limits,
        })
        .with_environment(environment)
        .with_cancellation(cancellation)
        .with_run_deadline(self.deadline)
    }
    pub(super) async fn verify_final_integrity(
        &mut self,
        input: Arc<Input>,
        stopped: bool,
    ) -> Result<(), IntegrityFailure> {
        let cutoff = self.begin_finalization(stopped);
        if Instant::now() >= cutoff {
            return Err(IntegrityFailure::Unconfirmed(Stop::budget()));
        }
        if let Some(stop) = self.poll_interrupt().await {
            return Err(IntegrityFailure::Unconfirmed(stop));
        }
        // The blocking reader owns no managed directories. Cleanup can proceed if a read stalls.
        let originals = self
            .workspace
            .prepare_originals_check()
            .map_err(|error| IntegrityFailure::Check(originals_check_error(error)))?;
        #[cfg(test)]
        let pause = self.integrity_pause.take();
        let completed = self
            .await_final_read_only(cutoff, move |stopped| {
                #[cfg(test)]
                if let Some(pause) = pause {
                    pause();
                }
                let check = || {
                    if stopped() {
                        Err("original integrity check stopped")
                    } else {
                        Ok(())
                    }
                };
                originals
                    .verify(|| {
                        check().map_err(|error| {
                            WorkspaceError::io(
                                "verify original files",
                                &input.config.selection.root,
                                error,
                            )
                        })
                    })
                    .map_err(originals_check_error)?;
                input
                    .verify_sources(|| check().map_err(str::to_owned))
                    .map_err(Stop::infrastructure)
            })
            .await
            .map_err(IntegrityFailure::Unconfirmed)?;
        let result = completed
            .map_err(Stop::infrastructure)
            .and_then(std::convert::identity);
        if result.is_err() {
            self.shutdown_deadline =
                Some(cutoff.min(finalization_deadline(self.deadline, true, Instant::now())));
        }
        result.map_err(IntegrityFailure::Check)
    }

    async fn await_final_read_only<T: Send + 'static>(
        &mut self,
        cutoff: Instant,
        work: impl FnOnce(&dyn Fn() -> bool) -> T + Send + 'static,
    ) -> Result<Result<T, tokio::task::JoinError>, Stop> {
        let cancelled = Arc::new(AtomicBool::new(false));
        let worker_cancelled = Arc::clone(&cancelled);
        let mut task = tokio::task::spawn_blocking(move || {
            work(&|| worker_cancelled.load(Ordering::Acquire) || Instant::now() >= cutoff)
        });
        let outcome = tokio::select! {
            biased;
            () = tokio::time::sleep_until(cutoff) => Err(Stop::budget()),
            signal = self.interrupts.first(), if !self.interrupt_seen => Err(self.observe_interrupt(signal)),
            result = &mut task => Ok(result),
        };
        let completed = match outcome {
            Ok(result) => result,
            Err(stop) => {
                cancelled.store(true, Ordering::Release);
                task.abort();
                return Err(stop);
            }
        };
        if Instant::now() >= cutoff {
            return Err(Stop::budget());
        }
        Ok(completed)
    }
    fn disk_meter(&self) -> Result<DiskMeter<SystemAvailableSpace>, Stop> {
        let root = (!matches!(self.execution_root, ExecutionRootState::Removed))
            .then_some(self.root.as_ref());
        open_disk_meter(&self.artifacts, self.output.clone(), root)
    }
    fn measure(&self) -> Result<crate::workspace::MeterReading, Stop> {
        let meter = self.disk_meter()?;
        crate::io_faults::checked_io!("reduce.output.measure", meter.measure())
            .map_err(Stop::infrastructure)
    }
    async fn check_live_disk(monitor: &DiskMonitor) -> Result<u64, Stop> {
        monitor
            .sample_owned_bytes_now()
            .await
            .map_err(|failure| Stop::disk_failure(&failure))
    }
    async fn check_execution_disk(&mut self) -> Result<u64, Stop> {
        self.check_deadline()?;
        let mut published_stop = self.monitor.stop_receiver();
        let result = tokio::select! {
            biased;
            () = tokio::time::sleep_until(self.deadline) => Err(Stop::budget()),
            signal = self.interrupts.first() => Err(self.observe_interrupt(signal)),
            failure = wait_for_disk_stop(&mut published_stop) => Err(failure),
            result = Self::check_live_disk(&self.monitor) => result,
        };
        self.check_deadline()?;
        result
    }
    fn check_artifact_capacity(&self, additional: u64, reason: &str) -> Result<(), Stop> {
        let observed = self.measure()?;
        if !fits_on_disk(&observed, disk_policy(&self.config.limits), additional) {
            return Err(Stop {
                reason: reason.into(),
                exit_code: 4,
            });
        }
        Ok(())
    }
    async fn check_trial_stop(&mut self) -> Result<(), Stop> {
        self.check_deadline()?;
        let interrupted = self.poll_interrupt().await;
        self.check_deadline()?;
        interrupted.map_or(Ok(()), Err)
    }
    async fn store_trial_output(
        &mut self,
        name: &str,
        source: &std::path::Path,
        bytes: u64,
    ) -> Result<(), Stop> {
        self.check_execution_disk().await?;
        self.check_artifact_capacity(0, "disk policy exceeded")?;
        self.check_artifact_capacity(bytes, "disk: artifact admission exceeds resource policy")?;
        self.check_trial_stop().await?;
        let staged = self.copy_trial_output(name, source, bytes).await?;
        let verified = async {
            self.check_execution_disk().await?;
            self.check_artifact_capacity(0, "disk policy exceeded")?;
            self.check_trial_stop().await
        }
        .await;
        Self::finish_artifact(name, staged, verified)
    }
    fn finish_artifact(
        name: &str,
        staged: StagedArtifact,
        verified: Result<(), Stop>,
    ) -> Result<(), Stop> {
        if let Err(mut stop) = verified {
            if let Err(error) = staged.discard() {
                stop.reason = format!("{} (discard staged {name}: {error})", stop.reason);
            }
            return Err(stop);
        }
        staged.publish(name).map_err(Stop::infrastructure)
    }
    /// Publication remains capability-relative and disk-admitted through its final write.
    pub async fn publish(&mut self, name: &str, bytes: Vec<u8>) -> Result<(), Stop> {
        self.stage_final_output(name, bytes)
            .await?
            .publish(name)
            .map_err(Stop::infrastructure)
    }

    pub(super) async fn publish_tracked(
        &mut self,
        name: &'static str,
        bytes: Vec<u8>,
    ) -> Result<PublishedArtifact, Stop> {
        self.stage_final_output(name, bytes)
            .await?
            .publish_tracked(name)
            .map_err(Stop::infrastructure)
    }

    async fn stage_final_output(
        &mut self,
        name: &str,
        bytes: Vec<u8>,
    ) -> Result<StagedArtifact, Stop> {
        if self.artifact_work.is_some() {
            return Err(Stop::infrastructure(
                "artifact admission requires joined artifact work",
            ));
        }
        if self.trial_preparation.is_some() {
            return Err(Stop::infrastructure(
                "artifact admission requires joined trial preparation",
            ));
        }
        self.prepare_final_artifact(name, bytes).await
    }
    pub fn environment_hash(&self) -> String {
        let mut hash = blake3::Hasher::new();
        for (name, value) in &self.inherited {
            for text in [name, value] {
                let bytes = text.as_encoded_bytes();
                hash.update(&(bytes.len() as u64).to_le_bytes());
                hash.update(bytes);
            }
        }
        hash.finalize().to_hex().to_string()
    }
    fn observe_interrupt(&mut self, signal: Result<(), String>) -> Stop {
        self.interrupt_seen = true;
        let cutoff = finalization_deadline(self.deadline, true, Instant::now());
        self.shutdown_deadline = Some(self.shutdown_deadline.map_or(cutoff, |d| d.min(cutoff)));
        Stop::interrupt(signal)
    }
    // Poll between bounded shutdown waits/slices. A consumed first signal must
    // never be polled again; the monitor still owns second-signal escalation.
    async fn poll_interrupt(&mut self) -> Option<Stop> {
        if self.interrupt_seen {
            return None;
        }
        tokio::select! {
            biased;
            signal = self.interrupts.first() => Some(self.observe_interrupt(signal)),
            () = std::future::ready(()) => None,
        }
    }
    /// Normal completion retains the total budget; an existing stop caps shutdown
    /// to its grace. The established deadline is shared with final cleanup.
    /// Establishes process quiescence. `close` joins the monitor before releasing
    /// the workspace and spool for cleanup by their shared root owner.
    pub async fn finish_execution(&mut self, stop: Option<&Stop>) -> Result<(), Stop> {
        self.begin_finalization(stop.is_some());
        let mut interrupted = self.poll_interrupt().await;
        let deadline = self
            .shutdown_deadline
            .expect("established shutdown deadline");
        let drained = self
            .process
            .drain_until(deadline.min(Instant::now() + SHUTDOWN_GRACE))
            .await;
        interrupted = interrupted.or(self.poll_interrupt().await);
        if !drained.all_reaped
            || !drained.output_drains_joined
            || !drained.secondary_errors.is_empty()
        {
            self.root
                .abandon_for_janitor("reduce shutdown did not establish quiescence".into());
            return Err(Stop::infrastructure(format!("shutdown: {drained:?}")));
        }
        self.execution_root = ExecutionRootState::Quiescent;
        interrupted.map_or(Ok(()), Err)
    }

    pub(super) fn begin_finalization(&mut self, stopped: bool) -> Instant {
        *self
            .shutdown_deadline
            .get_or_insert_with(|| finalization_deadline(self.deadline, stopped, Instant::now()))
    }
    pub async fn close(&mut self) -> Result<(), Stop> {
        let mut interrupted = self.poll_interrupt().await;
        let deadline = self
            .shutdown_deadline
            .unwrap_or_else(|| finalization_deadline(self.deadline, true, Instant::now()));
        let joined = self
            .monitor
            .stop_and_join(
                deadline
                    .saturating_duration_since(Instant::now())
                    .min(SHUTDOWN_GRACE),
            )
            .await;
        self.monitor_stopped = true;
        interrupted = interrupted.or(self.poll_interrupt().await);
        if !joined {
            return Err(Stop::infrastructure("disk monitor did not stop"));
        }
        // A ready marker also authorizes a later janitor to reclaim a fresh root.
        if !matches!(self.execution_root, ExecutionRootState::Quiescent) {
            return interrupted.map_or(Ok(()), Err);
        }
        self.join_trial_preparation(self.shutdown_deadline.unwrap_or(deadline))
            .await?;
        self.join_artifact_work(self.shutdown_deadline.unwrap_or(deadline))
            .await?;
        self.workspace.release_managed_workers();
        drop(self.spool.take());
        self.root
            .mark_cleanup_ready()
            .map_err(Stop::infrastructure)?;
        let mut progress = (0, 0);
        let record = loop {
            interrupted = interrupted.or(self.poll_interrupt().await);
            let deadline = self.shutdown_deadline.unwrap_or(deadline);
            let started = std::time::Instant::now();
            let remaining = deadline
                .saturating_duration_since(Instant::now())
                .min(SHUTDOWN_GRACE);
            let record = self.root.cleanup_before(started + remaining);
            // Partial slices keep their cursor in the root. Continue only after
            // actual progress or typed coordinator contention, within one budget.
            let observed = (
                record.evidence.examined_entries,
                record.evidence.removed_entries,
            );
            let progressed = matches!(
                record.disposition,
                crate::workspace::CleanupDisposition::Deferred(None)
            ) && (observed.0 > progress.0 || observed.1 > progress.1);
            progress = observed;
            tokio::task::yield_now().await;
            interrupted = interrupted.or(self.poll_interrupt().await);
            let deadline = self.shutdown_deadline.unwrap_or(deadline);
            if (!record.retryable_contention() && !progressed) || Instant::now() >= deadline {
                break record;
            }
            tokio::time::sleep(
                Duration::from_millis(10).min(deadline.saturating_duration_since(Instant::now())),
            )
            .await;
        };
        if !matches!(
            record.disposition,
            crate::workspace::CleanupDisposition::Clean
        ) {
            return Err(interrupted.map_or_else(
                || Stop::infrastructure(format!("cleanup: {record:?}")),
                |mut stop| {
                    stop.reason = format!("{}; cleanup: {record:?}", stop.reason);
                    stop
                },
            ));
        }
        self.execution_root = ExecutionRootState::Removed;
        interrupted.map_or(Ok(()), Err)
    }
}

impl Drop for Runner {
    fn drop(&mut self) {
        self.cancel_artifact_work();
        // Only the root's bounded cleanup can delete these children once the
        // runner owns them. Drop can run with process or monitor work still live.
        self.workspace.retain_workers_for_janitor();
    }
}

pub(super) fn open_disk_meter(
    artifacts: &Artifacts,
    output: Utf8PathBuf,
    root: Option<&ManagedRunRoot>,
) -> Result<DiskMeter<SystemAvailableSpace>, Stop> {
    let mut capabilities = vec![artifacts.capability(output).map_err(Stop::infrastructure)?];
    if let Some(root) = root {
        capabilities.push(root.disk_capability().map_err(Stop::infrastructure)?);
    }
    Ok(DiskMeter::new(capabilities, SystemAvailableSpace))
}

fn originals_check_error(error: WorkspaceError) -> Stop {
    let failure = crate::workspace::effect_failed(EffectId(4), error);
    Stop::infrastructure(format!("{failure:?}"))
}

async fn wait_for_disk_stop(
    published: &mut tokio::sync::watch::Receiver<Option<hoimin_core::DiskFailure>>,
) -> Stop {
    match published.wait_for(Option::is_some).await {
        Ok(failure) => Stop::disk_failure(failure.as_ref().expect("watch selected a disk stop")),
        Err(_) => Stop::disk_failure(&hoimin_core::DiskFailure {
            reason: hoimin_core::DiskFailureReason::MeasurementFailed(
                "disk monitor stop channel closed".into(),
            ),
            secondary: Vec::new(),
        }),
    }
}

#[cfg(test)]
#[path = "runner_tests.rs"]
mod tests;
