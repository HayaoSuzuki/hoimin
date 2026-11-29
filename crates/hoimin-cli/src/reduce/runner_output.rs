use std::{
    fmt::Write as _,
    io,
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

use tokio::{runtime::Handle, task::JoinHandle, time::Instant};

use super::{
    ExecutionRootState, Runner, StagedArtifact, Stop, disk_policy, fits_on_disk, open_disk_meter,
    wait_for_disk_stop,
};
use crate::reduce::ArtifactCheckpoint;
use crate::reduce::artifact_rollback::{
    PublishedArtifact, RollbackTiming, rollback_deadline_before_claim,
};
use crate::reduce::artifacts::stage_discard_failed;
use crate::workspace::{DiskMeter, SystemAvailableSpace};
use hoimin_core::DiskPolicy;

pub(super) enum ArtifactWork {
    Staging(StageTask),
    Discarding(JoinHandle<Result<(), Stop>>),
    DiscardFailed(Stop),
}

pub(in crate::reduce) struct StageFailure {
    pub(in crate::reduce) stop: Stop,
    unresolved: bool,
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

pub(in crate::reduce) struct StageTask {
    pub(in crate::reduce) completion: JoinHandle<Result<StagedArtifact, StageFailure>>,
    cancelled: Arc<AtomicBool>,
    runtime: Handle,
}

impl StageTask {
    pub(in crate::reduce) fn spawn(
        deadline: Instant,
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
        });
        Self {
            completion,
            cancelled,
            runtime: Handle::current(),
        }
    }

    pub(in crate::reduce) fn discard(self) -> JoinHandle<Result<(), Stop>> {
        self.cancelled.store(true, Ordering::Release);
        self.completion.abort();
        // The cleanup supervisor owns the returned file even if completion raced the stop.
        self.runtime.spawn(async move {
            match self.completion.await {
                Ok(Ok(staged)) => discard(staged).await.map_err(Stop::infrastructure)?,
                Ok(Err(failure)) if failure.unresolved => Err(failure.stop),
                Ok(Err(_)) => Ok(()),
                Err(error) if error.is_cancelled() => Ok(()),
                Err(error) => Err(Stop::infrastructure(error)),
            }
        })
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
        let mut task = tokio::task::spawn_blocking(move || {
            #[cfg(test)]
            let _fault =
                fault.map(|(point, action)| crate::io_faults::arm_action(point, 0, action));
            crate::io_faults::checked_io!(
                "reduce.report.rollback_diff",
                diff.rollback(&worker_timing)
            )
        });
        loop {
            tokio::select! {
                biased;
                () = tokio::time::sleep_until(cutoff) => break,
                signal = self.interrupts.first(), if !self.interrupt_seen => {
                    self.observe_interrupt(signal);
                    cutoff = self.begin_finalization(false);
                    timing.shorten_to(cutoff);
                }
                result = &mut task => {
                    if Instant::now() >= cutoff {
                        break;
                    }
                    return result.map_err(io::Error::other)?;
                }
            }
        }
        let admitted = timing.close_admission();
        // Queued work can be aborted. An admitted worker still owns recovery of its claim.
        task.abort();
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

    pub(super) async fn copy_trial_output(
        &mut self,
        name: &str,
        source: &Path,
        bytes: u64,
    ) -> Result<StagedArtifact, Stop> {
        let spool = self
            .spool
            .clone()
            .ok_or_else(|| Stop::infrastructure("output spool is unavailable"))?;
        let artifacts = self.artifacts.clone();
        let name = name.to_owned();
        let source = source.to_owned();
        #[cfg(test)]
        let fault = self.output_copy_fault.take();
        self.await_stage(
            self.deadline,
            true,
            move |check| {
                // The source lease stays live through the last possible read.
                let _spool = spool;
                artifacts
                    .stage_copy(&name, &source, bytes, check)
                    .map_err(StageFailure::from)
            },
            #[cfg(test)]
            fault,
        )
        .await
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
        let root = (!matches!(self.execution_root, ExecutionRootState::Removed))
            .then(|| Arc::clone(&self.root));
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
                let capacity = |additional, reason| -> Result<(), StageFailure> {
                    check()?;
                    check_capacity(&meter, policy, additional, reason)?;
                    Ok(())
                };
                capacity(0, "disk policy exceeded")?;
                capacity(
                    bytes.len() as u64,
                    "disk: artifact admission exceeds resource policy",
                )?;
                let staged = artifacts.stage_write_checked(&name, &bytes, check)?;
                if let Err(mut failure) = capacity(0, "disk policy exceeded") {
                    if let Err(error) = staged.discard() {
                        let _ = write!(failure.stop.reason, " (discard staged {name}: {error})");
                        failure.unresolved = true;
                    }
                    return Err(failure);
                }
                Ok(staged)
            },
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
        #[cfg(test)] fault: Option<super::TrialIoFault>,
    ) -> Result<StagedArtifact, Stop> {
        let task = StageTask::spawn(deadline, move |check| {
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
        let result = tokio::select! {
            biased;
            () = tokio::time::sleep_until(deadline) => Err(Stop::budget()),
            signal = self.interrupts.first(), if !self.interrupt_seen => Err(self.observe_interrupt(signal)),
            failure = wait_for_disk_stop(&mut published_stop), if watch_disk => Err(failure),
            result = &mut task.completion => Ok(result),
        };
        match result {
            Err(stop) => {
                self.begin_finalization(true);
                self.cancel_artifact_work();
                Err(stop)
            }
            Ok(result) => {
                self.artifact_work = None;
                let staged = match result {
                    Ok(Err(failure)) => {
                        if failure.unresolved {
                            self.artifact_work =
                                Some(ArtifactWork::DiscardFailed(failure.stop.clone()));
                        }
                        Err(failure.stop)
                    }
                    Ok(Ok(staged)) => Ok(staged),
                    Err(error) => Err(Stop::infrastructure(error)),
                };
                if Instant::now() >= deadline {
                    self.begin_finalization(true);
                    if let Ok(staged) = staged {
                        self.artifact_work = Some(ArtifactWork::Discarding(discard(staged)));
                    }
                    return Err(Stop::budget());
                }
                staged
            }
        }
    }

    pub(super) fn cancel_artifact_work(&mut self) {
        let Some(ArtifactWork::Staging(task)) = self
            .artifact_work
            .take_if(|work| matches!(work, ArtifactWork::Staging(_)))
        else {
            return;
        };
        self.artifact_work = Some(ArtifactWork::Discarding(task.discard()));
    }

    pub(super) async fn join_artifact_work(&mut self, deadline: Instant) -> Result<(), Stop> {
        self.cancel_artifact_work();
        let Some(work) = self.artifact_work.as_mut() else {
            return Ok(());
        };
        let task = match work {
            ArtifactWork::Discarding(task) => task,
            ArtifactWork::DiscardFailed(error) => return Err(error.clone()),
            ArtifactWork::Staging(_) => unreachable!("artifact work was cancelled"),
        };
        let result = tokio::time::timeout_at(deadline, task)
            .await
            .map_err(|_| Stop::infrastructure("artifact work did not stop"))?
            .map_err(Stop::infrastructure)
            .and_then(std::convert::identity);
        self.artifact_work = result
            .as_ref()
            .err()
            .cloned()
            .map(ArtifactWork::DiscardFailed);
        result
    }
}

fn check_capacity(
    meter: &DiskMeter<SystemAvailableSpace>,
    policy: DiskPolicy,
    additional: u64,
    reason: &str,
) -> Result<(), Stop> {
    let reading = crate::io_faults::checked_io!("reduce.output.measure", meter.measure())
        .map_err(Stop::infrastructure)?;
    if fits_on_disk(&reading, policy, additional) {
        Ok(())
    } else {
        Err(Stop {
            reason: reason.into(),
            exit_code: 4,
        })
    }
}

pub(in crate::reduce) fn discard(staged: StagedArtifact) -> JoinHandle<Result<(), Stop>> {
    tokio::task::spawn_blocking(move || staged.discard().map_err(Stop::infrastructure))
}
