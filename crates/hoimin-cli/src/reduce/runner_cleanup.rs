use std::{sync::Arc, time::Duration};

use tokio::{sync::watch, task::JoinHandle, time::Instant};

use super::{ExecutionRootState, Runner, SHUTDOWN_GRACE, Stop};
use crate::workspace::{CleanupDisposition, CleanupRecord, ManagedRunRoot};

pub(super) fn unconfirmed_cleanup() -> Stop {
    Stop::infrastructure("workspace cleanup is unconfirmed")
}

impl Runner {
    pub(super) async fn reclaim_execution_root(
        &mut self,
        mut interrupted: Option<Stop>,
    ) -> Result<(), Stop> {
        let (cutoff, worker_cutoff) = watch::channel(self.begin_finalization(true));
        let workers = self.workspace.take_managed_workers_for_cleanup();
        let spool = self.spool.take();
        self.execution_root = ExecutionRootState::CleanupPending;
        let mut task = spawn_cleanup_slice(
            Arc::clone(&self.root),
            worker_cutoff.clone(),
            move |root| {
                drop((workers, spool));
                // A settled owner can authorize janitor recovery even when it
                // is too late for this session to begin deleting entries.
                root.mark_cleanup_ready().map_err(Stop::infrastructure)
            },
            #[cfg(test)]
            self.root_cleanup_fault.take(),
        );
        let mut progress = (0, 0);
        loop {
            let result = self
                .wait_for_root_cleanup(task, &cutoff, &mut interrupted)
                .await?;
            self.execution_root = ExecutionRootState::Quiescent;
            let record = result.map_err(|failure| cleanup_failure(interrupted.clone(), failure))?;
            if record.disposition == CleanupDisposition::Clean {
                self.execution_root = ExecutionRootState::Removed;
                return interrupted.map_or(Ok(()), Err);
            }
            let observed = (
                record.evidence.examined_entries,
                record.evidence.removed_entries,
            );
            let progressed = record.disposition == CleanupDisposition::Deferred(None)
                && (observed.0 > progress.0 || observed.1 > progress.1);
            progress = observed;
            let remaining = cutoff.borrow().saturating_duration_since(Instant::now());
            if (!record.retryable_contention() && !progressed) || remaining.is_zero() {
                return Err(cleanup_failure(
                    interrupted,
                    Stop::infrastructure(format!("cleanup: {record:?}")),
                ));
            }
            tokio::time::sleep(Duration::from_millis(10).min(remaining)).await;
            if let Some(stop) = self.poll_interrupt().await {
                interrupted = interrupted.or(Some(stop));
                cutoff.send_replace(self.begin_finalization(true));
            }
            if Instant::now() >= *cutoff.borrow() {
                return Err(cleanup_failure(
                    interrupted,
                    Stop::infrastructure(format!("cleanup: {record:?}")),
                ));
            }
            self.execution_root = ExecutionRootState::CleanupPending;
            task = spawn_cleanup_slice(
                Arc::clone(&self.root),
                worker_cutoff.clone(),
                |_| Ok(()),
                #[cfg(test)]
                None,
            );
        }
    }

    async fn wait_for_root_cleanup(
        &mut self,
        mut task: JoinHandle<Result<CleanupRecord, Stop>>,
        cutoff: &watch::Sender<Instant>,
        interrupted: &mut Option<Stop>,
    ) -> Result<Result<CleanupRecord, Stop>, Stop> {
        loop {
            let deadline = *cutoff.borrow();
            tokio::select! {
                biased;
                () = tokio::time::sleep_until(deadline) => break,
                signal = self.interrupts.first(), if !self.interrupt_seen => {
                    *interrupted = interrupted.take().or(Some(self.observe_interrupt(signal)));
                    cutoff.send_replace(self.begin_finalization(true));
                }
                result = &mut task => {
                    if Instant::now() >= deadline { break; }
                    return result.map_err(|error| {
                        cleanup_failure(interrupted.take(), Stop::infrastructure(format!("workspace cleanup is unconfirmed ({error})")))
                    });
                }
            }
        }
        Err(cleanup_failure(
            interrupted.take(),
            Stop {
                reason: "workspace cleanup did not settle by the shutdown deadline".into(),
                ..Stop::budget()
            },
        ))
    }
}

fn spawn_cleanup_slice(
    root: Arc<ManagedRunRoot>,
    cutoff: watch::Receiver<Instant>,
    prepare: impl FnOnce(&ManagedRunRoot) -> Result<(), Stop> + Send + 'static,
    #[cfg(test)] fault: Option<super::TrialIoFault>,
) -> JoinHandle<Result<CleanupRecord, Stop>> {
    tokio::task::spawn_blocking(move || {
        #[cfg(test)]
        let _fault = fault.map(|(point, action)| crate::io_faults::arm_action(point, 0, action));
        prepare(&root)?;
        let budget = cutoff
            .borrow()
            .saturating_duration_since(Instant::now())
            .min(SHUTDOWN_GRACE);
        Ok(root.cleanup_controlled(budget, &|| {
            cutoff.has_changed().is_err() || Instant::now() >= *cutoff.borrow()
        }))
    })
}

fn cleanup_failure(interrupted: Option<Stop>, failure: Stop) -> Stop {
    match interrupted {
        Some(mut stop) => {
            stop.reason.push_str("; ");
            stop.reason.push_str(&failure.reason);
            stop
        }
        None => failure,
    }
}
