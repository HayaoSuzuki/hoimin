use std::{
    io,
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

use tokio::{runtime::Handle, task::JoinHandle, time::Instant};

use super::{Runner, StagedArtifact, Stop, wait_for_disk_stop};
use crate::reduce::artifacts::stage_discard_failed;

pub(super) enum OutputCopy {
    Copying {
        task: JoinHandle<io::Result<StagedArtifact>>,
        cancelled: Arc<AtomicBool>,
        runtime: Handle,
    },
    Discarding(JoinHandle<Result<(), Stop>>),
    DiscardFailed(Stop),
}

impl Runner {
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
        let deadline = self.deadline;
        let cancelled = Arc::new(AtomicBool::new(false));
        let worker_cancelled = Arc::clone(&cancelled);
        #[cfg(test)]
        let fault = self.output_copy_fault.take();
        let task = tokio::task::spawn_blocking(move || {
            // Keep the managed spool and its lease alive while the source may still be read.
            let _spool = spool;
            #[cfg(test)]
            let _fault =
                fault.map(|(point, action)| crate::io_faults::arm_action(point, 0, action));
            artifacts.stage_copy(&name, &source, bytes, || {
                if worker_cancelled.load(Ordering::Acquire) || Instant::now() >= deadline {
                    Err(io::Error::other("output copy stopped"))
                } else {
                    Ok(())
                }
            })
        });
        self.output_copy = Some(OutputCopy::Copying {
            task,
            cancelled,
            runtime: Handle::current(),
        });
        let Some(OutputCopy::Copying { task, .. }) = &mut self.output_copy else {
            unreachable!("an output copy just started")
        };
        let mut published_stop = self.monitor.stop_receiver();
        let result = tokio::select! {
            biased;
            () = tokio::time::sleep_until(deadline) => Err(Stop::budget()),
            signal = self.interrupts.first(), if !self.interrupt_seen => Err(self.observe_interrupt(signal)),
            failure = wait_for_disk_stop(&mut published_stop) => Err(failure),
            result = task => Ok(result),
        };
        match result {
            Err(stop) => {
                self.begin_finalization(true);
                self.cancel_output_copy();
                Err(stop)
            }
            Ok(result) => {
                self.output_copy = None;
                let staged = match result {
                    Ok(Err(error)) if stage_discard_failed(&error) => {
                        let stop = Stop::infrastructure(error);
                        self.output_copy = Some(OutputCopy::DiscardFailed(stop.clone()));
                        Err(stop)
                    }
                    other => other
                        .map_err(Stop::infrastructure)
                        .and_then(|result| result.map_err(Stop::infrastructure)),
                };
                if let Err(stop) = self.check_deadline() {
                    self.begin_finalization(true);
                    if let Ok(staged) = staged {
                        self.output_copy = Some(OutputCopy::Discarding(discard(staged)));
                    }
                    return Err(stop);
                }
                staged
            }
        }
    }

    pub(super) fn cancel_output_copy(&mut self) {
        let Some(OutputCopy::Copying {
            task,
            cancelled,
            runtime,
        }) = self
            .output_copy
            .take_if(|copy| matches!(copy, OutputCopy::Copying { .. }))
        else {
            return;
        };
        cancelled.store(true, Ordering::Release);
        task.abort();
        // The cleanup supervisor owns the returned file even if completion raced the stop.
        self.output_copy = Some(OutputCopy::Discarding(runtime.spawn(async move {
            match task.await {
                Ok(Ok(staged)) => discard(staged).await.map_err(Stop::infrastructure)?,
                Ok(Err(error)) if stage_discard_failed(&error) => Err(Stop::infrastructure(error)),
                Ok(Err(_)) => Ok(()),
                Err(error) if error.is_cancelled() => Ok(()),
                Err(error) => Err(Stop::infrastructure(error)),
            }
        })));
    }

    pub(super) async fn join_output_copy(&mut self, deadline: Instant) -> Result<(), Stop> {
        self.cancel_output_copy();
        let Some(copy) = self.output_copy.as_mut() else {
            return Ok(());
        };
        let task = match copy {
            OutputCopy::Discarding(task) => task,
            OutputCopy::DiscardFailed(error) => return Err(error.clone()),
            OutputCopy::Copying { .. } => unreachable!("the output copy was cancelled"),
        };
        let result = tokio::time::timeout_at(deadline, task)
            .await
            .map_err(|_| Stop::infrastructure("output copy did not stop"))?
            .map_err(Stop::infrastructure)
            .and_then(std::convert::identity);
        self.output_copy = result
            .as_ref()
            .err()
            .cloned()
            .map(OutputCopy::DiscardFailed);
        result
    }
}

fn discard(staged: StagedArtifact) -> JoinHandle<Result<(), Stop>> {
    tokio::task::spawn_blocking(move || staged.discard().map_err(Stop::infrastructure))
}
