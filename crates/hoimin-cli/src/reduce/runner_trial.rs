use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};

use camino::Utf8PathBuf;
use hoimin_core::{EffectId, MutationCandidate, ResetWorker, RunEvent};
use tokio::{
    sync::oneshot,
    task::{AbortHandle, JoinHandle},
    time::Instant,
};

use super::{Files, Runner, Stop};
use crate::workspace::{OwnedWriteBudget, WorkerWorkspace, WorkspaceTask, WorkspaceTaskCompletion};

type TrialCompletion = (WorkspaceTaskCompletion, Result<(), Stop>);

pub(super) struct TrialPreparation {
    cancellation: TrialCancellation,
    task: JoinHandle<Option<TrialCompletion>>,
}

#[derive(Clone)]
struct TrialCancellation {
    cancelled: Arc<AtomicBool>,
    task: AbortHandle,
}

impl TrialPreparation {
    #[cfg(test)]
    pub(super) fn is_finished(&self) -> bool {
        self.task.is_finished()
    }
}

impl TrialCancellation {
    fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
        // A queued task can be aborted. A running task retains its worker through completion.
        self.task.abort();
    }
}

impl Drop for TrialCancellation {
    fn drop(&mut self) {
        self.cancel();
    }
}

impl Runner {
    pub(in crate::reduce) async fn prepare_variant<T: Send + 'static>(
        &mut self,
        prepare: impl FnOnce(&dyn Fn() -> Result<(), Stop>) -> T + Send + 'static,
    ) -> Result<T, Stop> {
        self.check_deadline()?;
        let deadline = self.deadline;
        let (send, receive) = oneshot::channel();
        let task = tokio::task::spawn_blocking(move || {
            let check = || {
                if send.is_closed() || Instant::now() >= deadline {
                    Err(Stop::budget())
                } else {
                    Ok(())
                }
            };
            let result = check().map(|()| prepare(&check));
            let _ = send.send(result);
        });
        let mut published_stop = self.monitor.stop_receiver();
        let result = tokio::select! {
            biased;
            () = tokio::time::sleep_until(deadline) => Err(Stop::budget()),
            signal = self.interrupts.first() => Err(self.observe_interrupt(signal)),
            failure = super::wait_for_disk_stop(&mut published_stop) => Err(failure),
            result = receive => Ok(result),
        };
        // Only the waiter can hand off candidate bytes. The worker has no
        // workspace or publication authority and may finish its current operation.
        if result.is_err() {
            task.abort();
        }
        self.check_deadline()?;
        result?.map_err(|error| Stop::infrastructure(format!("prepare reduce variant: {error}")))?
    }

    pub(super) async fn prepare_trial(
        &mut self,
        owned_bytes: u64,
        files: Arc<Files>,
        mutant: Option<MutationCandidate>,
    ) -> Result<(), Stop> {
        self.check_deadline()?;
        if self.trial_preparation.is_some() {
            return Err(Stop::infrastructure(
                "previous trial preparation has not joined",
            ));
        }
        let budget = OwnedWriteBudget::new(
            self.config.limits.max_workspace_size,
            owned_bytes,
            self.disk_meter()?,
        );
        self.workspace
            .worker_mut(0)
            .ok_or_else(|| Stop::infrastructure("worker unavailable before reset"))?
            .set_write_budget(Some(budget));
        // The managed worker retains its handles until the task completes or drops its result.
        let reset = self
            .workspace
            .prepare_reset_task(ResetWorker {
                id: EffectId(3),
                worker: 0,
            })
            .map_err(|error| Stop::workspace_effect(&error))?;

        let cancelled = Arc::new(AtomicBool::new(false));
        let worker_cancelled = Arc::clone(&cancelled);
        let deadline = self.deadline;
        #[cfg(test)]
        let fault = self.trial_io_fault.take();
        let task = tokio::task::spawn_blocking(move || {
            #[cfg(test)]
            let _fault =
                fault.map(|(point, action)| crate::io_faults::arm_action(point, 0, action));
            complete_trial(
                reset,
                files.as_slice(),
                mutant.as_ref(),
                deadline,
                &worker_cancelled,
            )
        });
        // The wait can stop without giving up the runner's right to join the task.
        let cancellation = TrialCancellation {
            cancelled,
            task: task.abort_handle(),
        };
        self.trial_preparation = Some(TrialPreparation {
            cancellation: cancellation.clone(),
            task,
        });
        let preparation = self
            .trial_preparation
            .as_mut()
            .expect("started preparation");
        let mut published_stop = self.monitor.stop_receiver();
        let result = tokio::select! {
            biased;
            () = tokio::time::sleep_until(deadline) => Err(Stop::budget()),
            signal = self.interrupts.first() => Err(self.observe_interrupt(signal)),
            failure = super::wait_for_disk_stop(&mut published_stop) => Err(failure),
            result = &mut preparation.task => Ok(result),
        };
        match result {
            Err(stop) => {
                self.trial_preparation
                    .as_ref()
                    .expect("active preparation")
                    .cancellation
                    .cancel();
                self.shutdown_deadline.get_or_insert_with(|| {
                    super::finalization_deadline(deadline, true, Instant::now())
                });
                Err(stop)
            }
            Ok(result) => {
                self.trial_preparation = None;
                let result = result.map_err(Stop::infrastructure).and_then(|completion| {
                    let (reset, edits) = completion.ok_or_else(Stop::budget)?;
                    match self
                        .workspace
                        .accept_task_completion(reset)
                        .map_err(|error| Stop::workspace_effect(&error))?
                    {
                        RunEvent::EffectFailed(error) => Err(Stop::workspace_effect(&error)),
                        _ => edits,
                    }
                });
                self.check_deadline()?;
                result
            }
        }
    }

    pub(super) async fn join_trial_preparation(&mut self, deadline: Instant) -> Result<(), Stop> {
        let Some(preparation) = self.trial_preparation.as_mut() else {
            return Ok(());
        };
        preparation.cancellation.cancel();
        let result = tokio::time::timeout_at(deadline, &mut preparation.task)
            .await
            .map_err(|_| Stop::infrastructure("trial preparation did not stop"))?;
        // If the task ended without returning a worker, its handles are already
        // closed. Root cleanup still owns any files left by partial edits.
        self.trial_preparation = None;
        if let Ok(Some((reset, _))) = result {
            self.workspace
                .accept_task_completion(reset)
                .map_err(|error| Stop::workspace_effect(&error))?;
        }
        Ok(())
    }
}

fn complete_trial(
    reset: WorkspaceTask,
    files: &[(Utf8PathBuf, Vec<u8>)],
    mutant: Option<&MutationCandidate>,
    deadline: Instant,
    cancelled: &AtomicBool,
) -> Option<TrialCompletion> {
    let check = || {
        if cancelled.load(Ordering::Acquire) || Instant::now() >= deadline {
            Err(Stop::budget())
        } else {
            Ok(())
        }
    };
    check().ok()?;
    let mut reset = reset.execute();
    let edits = if let Some(worker) = reset.active_worker_mut() {
        let result = write_trial_files(worker, files, mutant, &check);
        worker.set_write_budget(None);
        result
    } else {
        Ok(())
    };
    Some((reset, edits))
}

fn write_trial_files(
    worker: &mut WorkerWorkspace,
    files: &[(Utf8PathBuf, Vec<u8>)],
    mutant: Option<&MutationCandidate>,
    check: &impl Fn() -> Result<(), Stop>,
) -> Result<(), Stop> {
    for (path, bytes) in files {
        check()?;
        worker.write(path, bytes).map_err(Stop::workspace_write)?;
    }
    if let Some(candidate) = mutant {
        check()?;
        worker
            .apply_mutation(candidate)
            .map_err(Stop::workspace_write)?;
    }
    Ok(())
}
