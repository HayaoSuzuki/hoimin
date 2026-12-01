use std::{
    fmt::Write as _,
    io,
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

use tokio::{runtime::Handle, sync::oneshot, task::JoinHandle, time::Instant};

use super::trial_publication::TrialPublication;
use super::{Runner, StagedArtifact, Stop, disk_policy, open_disk_meter, wait_for_disk_stop};
use crate::reduce::ArtifactCheckpoint;
use crate::reduce::artifact_rollback::{
    PublishedArtifact, RollbackTiming, rollback_deadline_before_claim,
};
use crate::reduce::artifacts::{
    StagingCleanup, StagingReceipt, fits_on_disk, stage_discard_failed,
};
use crate::workspace::{DiskMeter, MeterReading, SystemAvailableSpace};
use camino::Utf8Path;
use hoimin_core::DiskPolicy;

pub(super) enum ArtifactWork {
    Staging(StageTask),
    PublishingTrial(TrialPublication),
    RemovingSpool(SpoolRemoval),
    Settling(JoinHandle<Result<(), Stop>>),
    Unresolved(Stop),
}

pub(super) struct SpoolRemoval {
    completion: JoinHandle<Result<(), Stop>>,
    cancelled: Arc<AtomicBool>,
    runtime: Handle,
}

struct CancelSpoolRemovalOnDrop<'a>(&'a AtomicBool);

impl Drop for CancelSpoolRemovalOnDrop<'_> {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Release);
    }
}

impl SpoolRemoval {
    #[cfg(test)]
    pub(super) fn is_finished(&self) -> bool {
        self.completion.is_finished()
    }

    fn settle(self) -> JoinHandle<Result<(), Stop>> {
        self.cancelled.store(true, Ordering::Release);
        self.completion.abort();
        self.runtime.spawn(async move {
            match self.completion.await {
                // A finished unlink releases the spool back to root cleanup,
                // which can reclaim it even if the unlink failed.
                Ok(_) => Ok(()),
                Err(error) if error.is_cancelled() => Ok(()),
                Err(error) => Err(Stop::infrastructure(error)),
            }
        })
    }
}

type TrialCheck = oneshot::Receiver<oneshot::Sender<()>>;

struct TrialCopyChecks {
    admission: TrialCheck,
    copied: TrialCheck,
}

pub(in crate::reduce) struct StageFailure {
    pub(in crate::reduce) stop: Stop,
    pub(super) unresolved: bool,
}

impl StageFailure {
    pub(in crate::reduce) fn after_discard(mut self, name: &str, result: io::Result<()>) -> Self {
        if let Err(error) = result {
            let _ = write!(self.stop.reason, " (discard staged {name}: {error})");
            self.unresolved = true;
        }
        self
    }
}

impl From<io::Error> for StageFailure {
    fn from(error: io::Error) -> Self {
        Self {
            unresolved: stage_discard_failed(&error),
            stop: Stop::infrastructure(error),
        }
    }
}

impl From<Stop> for StageFailure {
    fn from(stop: Stop) -> Self {
        Self {
            stop,
            unresolved: false,
        }
    }
}

impl From<tokio::task::JoinError> for StageFailure {
    fn from(error: tokio::task::JoinError) -> Self {
        // Cleanup remains unconfirmed when the worker cannot return a receipt.
        Self {
            stop: Stop::infrastructure(error),
            unresolved: true,
        }
    }
}

pub(in crate::reduce) struct StageTask {
    completion: Option<JoinHandle<Result<StagingReceipt, StageFailure>>>,
    cancelled: Arc<AtomicBool>,
    runtime: Handle,
}

struct CancelStageOnDrop(Arc<AtomicBool>);

impl Drop for CancelStageOnDrop {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Release);
    }
}

impl Drop for StageTask {
    fn drop(&mut self) {
        drop(self.discard_pending());
    }
}

impl StageTask {
    pub(in crate::reduce) fn spawn(
        deadline: Instant,
        cleanup: StagingCleanup,
        prepare: impl FnOnce(&dyn Fn() -> io::Result<()>) -> Result<StagedArtifact, StageFailure>
        + Send
        + 'static,
    ) -> Self {
        let cancelled = Arc::new(AtomicBool::new(false));
        let worker_cancelled = Arc::clone(&cancelled);
        let completion = tokio::task::spawn_blocking(move || {
            prepare(&|| {
                if worker_cancelled.load(Ordering::Acquire) || Instant::now() >= deadline {
                    Err(io::Error::other("artifact preparation stopped"))
                } else {
                    Ok(())
                }
            })
            .map(|staged| cleanup.receipt(staged))
        });
        Self {
            completion: Some(completion),
            cancelled,
            runtime: Handle::current(),
        }
    }

    fn cancel_on_drop(&self) -> CancelStageOnDrop {
        CancelStageOnDrop(Arc::clone(&self.cancelled))
    }

    #[cfg(test)]
    pub(super) fn is_finished(&self) -> bool {
        self.completion
            .as_ref()
            .is_some_and(JoinHandle::is_finished)
    }

    pub(in crate::reduce) async fn receive(
        &mut self,
    ) -> Result<Result<StagingReceipt, StageFailure>, tokio::task::JoinError> {
        let result = self
            .completion
            .as_mut()
            .expect("staging receipt already consumed")
            .await;
        self.completion = None;
        result
    }

    pub(in crate::reduce) fn discard(mut self) -> JoinHandle<Result<(), Stop>> {
        self.discard_pending()
            .expect("staging receipt already consumed")
    }

    fn discard_pending(&mut self) -> Option<JoinHandle<Result<(), Stop>>> {
        let completion = self.completion.take()?;
        self.cancelled.store(true, Ordering::Release);
        completion.abort();
        // The cleanup supervisor owns the returned file even if completion raced the stop.
        Some(self.runtime.spawn(async move {
            match completion.await {
                Ok(Ok(receipt)) => receipt.discard().await.map_err(Stop::infrastructure),
                Ok(Err(failure)) if failure.unresolved => Err(failure.stop),
                Ok(Err(_)) => Ok(()),
                Err(error) if error.is_cancelled() => Ok(()),
                Err(error) => Err(Stop::infrastructure(error)),
            }
        }))
    }
}

struct DiffRollbackWait {
    timing: Arc<RollbackTiming>,
    completion: JoinHandle<io::Result<()>>,
}

impl Drop for DiffRollbackWait {
    fn drop(&mut self) {
        self.timing.close_admission();
        // Running blocking work still owns recovery if it already claimed the diff.
        self.completion.abort();
    }
}

impl Runner {
    pub(in crate::reduce) async fn rollback_final_diff(
        &mut self,
        diff: PublishedArtifact,
    ) -> io::Result<()> {
        let mut cutoff = self.begin_finalization(false);
        if Instant::now() >= cutoff {
            return Err(rollback_deadline_before_claim());
        }
        let timing = Arc::new(RollbackTiming::new(cutoff));
        let worker_timing = Arc::clone(&timing);
        let unconfirmed = diff.unconfirmed_diagnostic();
        #[cfg(test)]
        let fault = self.diff_rollback_fault.take();
        let completion = tokio::task::spawn_blocking(move || {
            #[cfg(test)]
            let _fault =
                fault.map(|(point, action)| crate::io_faults::arm_action(point, 0, action));
            crate::io_faults::checked_io!(
                "reduce.report.rollback_diff",
                diff.rollback(&worker_timing)
            )
        });
        let mut wait = DiffRollbackWait { timing, completion };
        loop {
            tokio::select! {
                biased;
                () = tokio::time::sleep_until(cutoff) => break,
                signal = self.interrupts.first(), if !self.interrupt_seen => {
                    self.observe_interrupt(signal);
                    cutoff = self.begin_finalization(false);
                    wait.timing.shorten_to(cutoff);
                }
                result = &mut wait.completion => {
                    if Instant::now() >= cutoff {
                        break;
                    }
                    return result.map_err(io::Error::other)?;
                }
            }
        }
        let admitted = wait.timing.close_admission();
        Err(if admitted {
            io::Error::new(io::ErrorKind::TimedOut, unconfirmed)
        } else {
            rollback_deadline_before_claim()
        })
    }

    pub(in crate::reduce) async fn render_final_artifact(
        &mut self,
        render: impl FnOnce(&ArtifactCheckpoint<'_>) -> Result<Vec<u8>, Stop> + Send + 'static,
    ) -> Result<Vec<u8>, Stop> {
        let cutoff = self.begin_finalization(false);
        if Instant::now() >= cutoff {
            return Err(Stop::budget());
        }
        if let Some(stop) = self.poll_interrupt().await {
            return Err(stop);
        }
        // A renderer owns no output capability, so a stopped render cannot block report admission.
        self.await_final_read_only(cutoff, move |stopped| {
            let check = || {
                if stopped() {
                    Err(io::Error::other("artifact rendering stopped"))
                } else {
                    Ok(())
                }
            };
            check().map_err(Stop::infrastructure)?;
            render(&check)
        })
        .await?
        .map_err(Stop::infrastructure)?
    }

    pub(super) async fn stage_trial_output(
        &mut self,
        name: &str,
        source: &Path,
        bytes: u64,
    ) -> Result<StagedArtifact, Stop> {
        self.check_execution_disk().await?;
        self.check_trial_stop().await?;
        let spool = self
            .spool
            .clone()
            .ok_or_else(|| Stop::infrastructure("output spool is unavailable"))?;
        let artifacts = self.artifacts.clone();
        let output = self.output.clone();
        let root = self.root_for_measurement()?.cloned();
        let policy = disk_policy(&self.config.limits);
        let destination = name.to_owned();
        let source = source.to_owned();
        let published_stop = self.monitor.stop_receiver();
        let (admitted, admission) = oneshot::channel();
        let (copied, copy) = oneshot::channel();
        #[cfg(test)]
        let fault = self.output_copy_fault.take();
        self.await_stage(
            self.deadline,
            true,
            move |check| {
                // Keep the source lease until the worker has settled the copy and scan.
                let _spool = spool;
                let check = &|| {
                    check()?;
                    if published_stop.borrow().is_some() {
                        return Err(io::Error::other("disk stopped trial output"));
                    }
                    Ok(())
                };
                check()?;
                let meter = open_disk_meter(&artifacts, output, root.as_deref())?;
                let reading = crate::io_faults::checked_io!(
                    "reduce.trial_output.before_capacity",
                    check().and_then(|()| meter.measure())
                )
                .map_err(Stop::infrastructure)?;
                require_capacity(&reading, policy, 0, "disk policy exceeded")?;
                require_capacity(
                    &reading,
                    policy,
                    bytes,
                    "disk: artifact admission exceeds resource policy",
                )?;
                wait_for_trial_output_check(admitted)?;
                let staged = artifacts.stage_copy(&destination, &source, bytes, check)?;
                let verify = || -> Result<(), StageFailure> {
                    check()?;
                    wait_for_trial_output_check(copied)?;
                    let reading = crate::io_faults::checked_io!(
                        "reduce.trial_output.after_capacity",
                        check().and_then(|()| meter.measure())
                    )
                    .map_err(Stop::infrastructure)?;
                    require_capacity(&reading, policy, 0, "disk policy exceeded")?;
                    Ok(())
                };
                finish_staging(&destination, staged, verify())
            },
            Some(TrialCopyChecks {
                admission,
                copied: copy,
            }),
            #[cfg(test)]
            fault,
        )
        .await
    }

    pub(super) async fn remove_trial_spool(&mut self, path: &Utf8Path) -> Result<(), Stop> {
        self.check_trial_stop().await?;
        let spool = self
            .spool
            .clone()
            .ok_or_else(|| Stop::infrastructure("output spool is unavailable"))?;
        let name = path
            .file_name()
            .ok_or_else(|| Stop::infrastructure("output spool entry has no file name"))?
            .to_owned();
        let cancelled = Arc::new(AtomicBool::new(false));
        let worker_cancelled = Arc::clone(&cancelled);
        let deadline = self.deadline;
        let mut published_stop = self.monitor.stop_receiver();
        let worker_stop = published_stop.clone();
        #[cfg(test)]
        let fault = self.spool_removal_fault.take();
        let completion = tokio::task::spawn_blocking(move || {
            #[cfg(test)]
            let _fault =
                fault.map(|(point, action)| crate::io_faults::arm_action(point, 0, action));
            #[cfg(test)]
            crate::io_faults::check("reduce.output.before_remove_spool_admission")
                .map_err(Stop::infrastructure)?;
            if worker_cancelled.load(Ordering::Acquire) || Instant::now() >= deadline {
                return Err(Stop::budget());
            }
            if let Some(failure) = worker_stop.borrow().as_ref() {
                return Err(Stop::disk_failure(failure));
            }
            // The managed directory and lease stay live until its last possible unlink.
            crate::io_faults::checked_io!("reduce.output.remove_spool", spool.remove_file(&name))
                .map_err(Stop::infrastructure)
        });
        self.artifact_work = Some(ArtifactWork::RemovingSpool(SpoolRemoval {
            completion,
            cancelled: Arc::clone(&cancelled),
            runtime: Handle::current(),
        }));
        let Some(ArtifactWork::RemovingSpool(work)) = &mut self.artifact_work else {
            unreachable!("spool removal just started")
        };
        let result = {
            // The runner keeps the task available for joining if this wait is dropped.
            let _cancel_wait = CancelSpoolRemovalOnDrop(&cancelled);
            tokio::select! {
                biased;
                () = tokio::time::sleep_until(deadline) => Err(Stop::budget()),
                signal = self.interrupts.first() => Err(self.observe_interrupt(signal)),
                failure = wait_for_disk_stop(&mut published_stop) => Err(failure),
                result = &mut work.completion => Ok(result),
            }
        };
        match result {
            Ok(result) => {
                self.artifact_work = None;
                self.check_deadline()?;
                result.map_err(Stop::infrastructure)?
            }
            Err(stop) => {
                self.begin_finalization(true);
                self.cancel_artifact_work();
                self.check_deadline()?;
                Err(stop)
            }
        }
    }

    pub(super) async fn prepare_final_artifact(
        &mut self,
        name: &str,
        bytes: Vec<u8>,
    ) -> Result<StagedArtifact, Stop> {
        let cutoff = self.begin_finalization(false);
        if Instant::now() >= cutoff {
            return Err(Stop::budget());
        }
        if let Some(stop) = self.poll_interrupt().await {
            return Err(stop);
        }
        if !self.monitor_stopped {
            tokio::select! {
                biased;
                () = tokio::time::sleep_until(cutoff) => return Err(Stop::budget()),
                signal = self.interrupts.first(), if !self.interrupt_seen => return Err(self.observe_interrupt(signal)),
                result = Self::check_live_disk(&self.monitor) => { result?; }
            }
        }
        let artifacts = self.artifacts.clone();
        let output = self.output.clone();
        let root = self.root_for_measurement()?.cloned();
        let name = name.to_owned();
        let policy = disk_policy(&self.config.limits);
        #[cfg(test)]
        let fault = self.final_artifact_fault.take();
        self.await_stage(
            cutoff,
            false,
            move |check| {
                check()?;
                let meter = open_disk_meter(&artifacts, output, root.as_deref())?;
                let capacity = |additional, reason| {
                    check_capacity(&meter, policy, additional, reason).map_err(StageFailure::from)
                };
                check()?;
                capacity(0, "disk policy exceeded")?;
                check()?;
                capacity(
                    bytes.len() as u64,
                    "disk: artifact admission exceeds resource policy",
                )?;
                let staged = artifacts.stage_write_checked(&name, &bytes, check)?;
                let measured = (|| {
                    check()?;
                    #[cfg(test)]
                    crate::io_faults::check("reduce.output.before_final_capacity_measurement")?;
                    capacity(0, "disk policy exceeded")
                })();
                finish_staging(&name, staged, measured)
            },
            None,
            #[cfg(test)]
            fault,
        )
        .await
    }

    async fn await_stage(
        &mut self,
        deadline: Instant,
        watch_disk: bool,
        prepare: impl FnOnce(&dyn Fn() -> io::Result<()>) -> Result<StagedArtifact, StageFailure>
        + Send
        + 'static,
        trial_checks: Option<TrialCopyChecks>,
        #[cfg(test)] fault: Option<super::TrialIoFault>,
    ) -> Result<StagedArtifact, Stop> {
        let cleanup = self
            .artifacts
            .staging_cleanup()
            .map_err(Stop::infrastructure)?;
        let task = StageTask::spawn(deadline, cleanup, move |check| {
            #[cfg(test)]
            let _fault =
                fault.map(|(point, action)| crate::io_faults::arm_action(point, 0, action));
            prepare(check)
        });
        self.artifact_work = Some(ArtifactWork::Staging(task));
        let Some(ArtifactWork::Staging(task)) = &mut self.artifact_work else {
            unreachable!("artifact work just started")
        };
        let mut published_stop = self.monitor.stop_receiver();
        let result = {
            // The runner retains the task for joining even if this wait is dropped.
            let _cancel = task.cancel_on_drop();
            tokio::select! {
                biased;
                () = tokio::time::sleep_until(deadline) => Err(Stop::budget()),
                signal = self.interrupts.first(), if !self.interrupt_seen => Err(self.observe_interrupt(signal)),
                failure = wait_for_disk_stop(&mut published_stop), if watch_disk => Err(failure),
                result = async {
                    if let Some(checks) = trial_checks {
                        if let Ok(permit) = checks.admission.await {
                            permit_trial_output_check(permit, deadline)?;
                        }
                        if let Ok(permit) = checks.copied.await {
                            Self::check_live_disk(&self.monitor).await?;
                            permit_trial_output_check(permit, deadline)?;
                        }
                    }
                    Ok(task.receive().await)
                } => result,
            }
        };
        match result {
            Err(stop) => {
                self.begin_finalization(true);
                self.cancel_artifact_work();
                Err(if Instant::now() >= deadline {
                    Stop::budget()
                } else {
                    stop
                })
            }
            Ok(result) => {
                self.artifact_work = None;
                let staged = match result
                    .map_err(StageFailure::from)
                    .and_then(std::convert::identity)
                {
                    Err(failure) => {
                        if failure.unresolved {
                            self.artifact_work =
                                Some(ArtifactWork::Unresolved(failure.stop.clone()));
                        }
                        Err(failure.stop)
                    }
                    Ok(staged) => Ok(staged),
                };
                if Instant::now() >= deadline {
                    self.begin_finalization(true);
                    if let Ok(receipt) = staged {
                        self.artifact_work =
                            Some(ArtifactWork::Settling(tokio::spawn(async move {
                                receipt.discard().await.map_err(Stop::infrastructure)
                            })));
                    }
                    return Err(Stop::budget());
                }
                staged.map(StagingReceipt::claim)
            }
        }
    }

    pub(super) fn cancel_artifact_work(&mut self) {
        self.artifact_work = self.artifact_work.take().map(|work| match work {
            ArtifactWork::Staging(task) => ArtifactWork::Settling(task.discard()),
            ArtifactWork::PublishingTrial(task) => {
                task.cancel();
                ArtifactWork::PublishingTrial(task)
            }
            ArtifactWork::RemovingSpool(task) => ArtifactWork::Settling(task.settle()),
            other => other,
        });
    }

    pub(super) async fn join_artifact_work(&mut self, deadline: Instant) -> Result<(), Stop> {
        self.cancel_artifact_work();
        let Some(work) = self.artifact_work.as_mut() else {
            return Ok(());
        };
        let task = match work {
            ArtifactWork::Settling(task) => task,
            ArtifactWork::Unresolved(error) => return Err(error.clone()),
            ArtifactWork::PublishingTrial(task) => {
                let result = task.join_until(deadline).await?;
                return self.accept_trial_publication(result).or_else(|failure| {
                    if failure.unresolved {
                        Err(failure.stop)
                    } else {
                        // The search already has its stop and the staging file was discarded.
                        Ok(())
                    }
                });
            }
            ArtifactWork::Staging(_) | ArtifactWork::RemovingSpool(_) => {
                unreachable!("artifact work was cancelled")
            }
        };
        let result = tokio::time::timeout_at(deadline, task)
            .await
            .map_err(|_| Stop::infrastructure("artifact work did not stop"))?
            .map_err(Stop::infrastructure)
            .and_then(std::convert::identity);
        self.artifact_work = result.as_ref().err().cloned().map(ArtifactWork::Unresolved);
        result
    }
}

fn wait_for_trial_output_check(request: oneshot::Sender<oneshot::Sender<()>>) -> io::Result<()> {
    let (permit, permitted) = oneshot::channel();
    if request.send(permit).is_ok() && permitted.blocking_recv().is_ok() {
        Ok(())
    } else {
        Err(io::Error::other("trial output check was abandoned"))
    }
}

fn permit_trial_output_check(permit: oneshot::Sender<()>, deadline: Instant) -> Result<(), Stop> {
    if Instant::now() >= deadline {
        return Err(Stop::budget());
    }
    let _ = permit.send(());
    Ok(())
}

#[cfg(test)]
#[tokio::test]
async fn quint_trial_output_dropped_copy_request_denies_permit() {
    use std::time::Duration;

    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_trial_output_permits_droppedBeforeCopyStep_0.itf.json"
    ));
    let expected = &history.last().unwrap()["s"];
    assert!(history.iter().any(|row| {
        row["s"]["worker"]["tag"] == "CopyRequest" && row["s"]["waiter"]["tag"] == "Abandoned"
    }));
    let (request, requested) = oneshot::channel();
    let worker = tokio::task::spawn_blocking(move || wait_for_trial_output_check(request));
    let permit = tokio::time::timeout(Duration::from_secs(2), requested)
        .await
        .unwrap()
        .unwrap();
    drop(permit);
    let result = tokio::time::timeout(Duration::from_secs(2), worker)
        .await
        .expect("dropping the unanswered permit must release the worker")
        .unwrap();
    assert_eq!(result.is_ok(), expected["copyPermitted"]);
    assert_eq!(
        result.unwrap_err().to_string(),
        "trial output check was abandoned"
    );
}

fn check_capacity(
    meter: &DiskMeter<SystemAvailableSpace>,
    policy: DiskPolicy,
    additional: u64,
    reason: &str,
) -> Result<(), Stop> {
    let reading = crate::io_faults::checked_io!("reduce.output.measure", meter.measure())
        .map_err(Stop::infrastructure)?;
    require_capacity(&reading, policy, additional, reason)
}

fn require_capacity(
    reading: &MeterReading,
    policy: DiskPolicy,
    additional: u64,
    reason: &str,
) -> Result<(), Stop> {
    if fits_on_disk(reading, policy, additional) {
        Ok(())
    } else {
        Err(Stop {
            reason: reason.into(),
            exit_code: 4,
        })
    }
}

fn finish_staging(
    name: &str,
    staged: StagedArtifact,
    verified: Result<(), StageFailure>,
) -> Result<StagedArtifact, StageFailure> {
    if let Err(failure) = verified {
        return Err(failure.after_discard(name, staged.discard()));
    }
    Ok(staged)
}

pub(in crate::reduce) fn discard(staged: StagedArtifact) -> JoinHandle<Result<(), Stop>> {
    tokio::task::spawn_blocking(move || staged.discard().map_err(Stop::infrastructure))
}

#[cfg(test)]
#[rstest::rstest]
#[case::runtime_alive(include_str!("../../../../formal/quint/traces/reduce_final_artifact_staging_droppedReturnedStep_0.itf.json"))]
#[case::runtime_shutdown(include_str!("../../../../formal/quint/traces/reduce_final_artifact_staging_droppedShutdownStep_0.itf.json"))]
#[test]
fn quint_reduce_final_artifact_staging_drop_cleans_unread_receipt_off_thread(#[case] trace: &str) {
    use crate::reduce::artifacts::Artifacts;
    use std::time::Duration;

    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let (_temporary, output, fault) = runtime.block_on(async {
        let temporary = tempfile::tempdir().unwrap();
        let output = temporary.path().join("output");
        let artifacts = Artifacts::create(&output).unwrap();
        let task = StageTask::spawn(
            Instant::now() + Duration::from_secs(10),
            artifacts.staging_cleanup().unwrap(),
            move |check| {
                artifacts
                    .stage_write_checked("report.json", b"{}", check)
                    .map_err(StageFailure::from)
            },
        );
        tokio::time::timeout(Duration::from_secs(2), async {
            while !task.is_finished() {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("staging result should be ready and unread");
        assert!(std::fs::read_dir(&output).unwrap().next().is_some());

        let fault = crate::io_faults::arm_action("reduce.artifact.discard", 0, || Ok(()));
        drop(task);

        if !expected["runtimeStopped"].as_bool().unwrap() {
            tokio::time::timeout(Duration::from_secs(2), async {
                while std::fs::read_dir(&output).unwrap().next().is_some() {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            })
            .await
            .expect("staging receipt should settle before runtime shutdown");
        }
        (temporary, output, fault)
    });
    drop(runtime);

    let settle_by = std::time::Instant::now() + Duration::from_secs(2);
    while std::fs::read_dir(&output).unwrap().next().is_some()
        && std::time::Instant::now() < settle_by
    {
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(
        std::fs::read_dir(&output).unwrap().next().is_some(),
        expected["staged"]
    );
    let discard_thread = if fault.triggered() {
        "FormerWaiter"
    } else {
        "BlockingWorker"
    };
    assert_eq!(discard_thread, expected["discardThread"]["tag"]);
    assert_eq!(output.join("report.json").exists(), expected["published"]);
}
