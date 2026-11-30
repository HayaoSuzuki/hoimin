use std::{
    io,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

use tokio::{task::JoinHandle, time::Instant};

use super::{
    Observation, Runner, StagedArtifact, Stop,
    output_copy::{ArtifactWork, StageFailure, discard},
    wait_for_disk_stop,
};

type Publication = Result<(Observation, io::Result<()>), StageFailure>;
type Receipt = Result<Publication, tokio::task::JoinError>;

pub(super) struct TrialPublication {
    completion: JoinHandle<Publication>,
    cancellation: CancelTrialPublicationOnDrop,
    name: String,
}

struct CancelTrialPublicationOnDrop(Arc<AtomicBool>);

impl CancelTrialPublicationOnDrop {
    fn cancel(&self) {
        self.0.store(true, Ordering::Release);
    }
}

impl Drop for CancelTrialPublicationOnDrop {
    fn drop(&mut self) {
        self.cancel();
    }
}

impl TrialPublication {
    pub(super) fn cancel(&self) {
        // A queued task still owns the staging file and must discard it off-thread.
        self.cancellation.cancel();
    }

    pub(super) async fn join_until(&mut self, deadline: Instant) -> Result<Receipt, Stop> {
        tokio::time::timeout_at(deadline, &mut self.completion)
            .await
            .map_err(|_| {
                Stop::infrastructure(format!(
                    "publication of {} did not settle by the shutdown deadline",
                    self.name
                ))
            })
    }
}

impl Runner {
    pub(super) async fn publish_trial_output(
        &mut self,
        staged: StagedArtifact,
        observation: Observation,
    ) -> Result<(), Stop> {
        if let Err(stop) = self.check_trial_stop().await {
            self.artifact_work = Some(ArtifactWork::Settling(discard(staged)));
            return Err(stop);
        }
        let cancelled = Arc::new(AtomicBool::new(false));
        let worker_cancelled = Arc::clone(&cancelled);
        // The runner retains the receipt after this wait is dropped.
        let _cancel_wait = CancelTrialPublicationOnDrop(Arc::clone(&cancelled));
        let deadline = self.deadline;
        let name = observation.output.clone();
        let mut recorded_disk_stop = self.monitor.stop_receiver();
        let worker_disk_stop = recorded_disk_stop.clone();
        #[cfg(test)]
        let fault = self.trial_publication_fault.take();
        let completion = tokio::task::spawn_blocking(move || {
            #[cfg(test)]
            let _fault =
                fault.map(|(point, action)| crate::io_faults::arm_action(point, 0, action));
            let cleanup = staged.publish_trial(&observation.output, || {
                if worker_cancelled.load(Ordering::Acquire) || Instant::now() >= deadline {
                    return Err(Stop::budget());
                }
                if let Some(failure) = worker_disk_stop.borrow().as_ref() {
                    return Err(Stop::disk_failure(failure));
                }
                Ok(())
            })?;
            Ok((observation, cleanup))
        });
        self.artifact_work = Some(ArtifactWork::PublishingTrial(TrialPublication {
            completion,
            cancellation: CancelTrialPublicationOnDrop(cancelled),
            name,
        }));
        let Some(ArtifactWork::PublishingTrial(task)) = &mut self.artifact_work else {
            unreachable!("trial publication just started")
        };
        let result = tokio::select! {
            biased;
            () = tokio::time::sleep_until(deadline) => Err(Stop::budget()),
            signal = self.interrupts.first(), if !self.interrupt_seen => Err(self.observe_interrupt(signal)),
            failure = wait_for_disk_stop(&mut recorded_disk_stop) => Err(failure),
            receipt = &mut task.completion => Ok(receipt),
        };
        match result {
            Ok(receipt) => {
                let outcome = self.accept_trial_publication(receipt);
                self.check_deadline()?;
                outcome.map_err(|failure| failure.stop)
            }
            Err(stop) => {
                self.begin_finalization(true);
                self.cancel_artifact_work();
                self.check_deadline()?;
                Err(stop)
            }
        }
    }

    pub(super) fn accept_trial_publication(
        &mut self,
        receipt: Receipt,
    ) -> Result<(), StageFailure> {
        let result = match receipt {
            Ok(Ok((observation, cleanup))) => {
                let result = cleanup.map_err(|error| StageFailure {
                    stop: Stop::infrastructure(format!(
                        "discard staging alias for {}: {error}",
                        observation.output
                    )),
                    unresolved: true,
                });
                self.observations.push(observation);
                result
            }
            Ok(Err(failure)) => Err(failure),
            Err(error) => Err(StageFailure {
                stop: Stop::infrastructure(error),
                unresolved: true,
            }),
        };
        self.artifact_work = result
            .as_ref()
            .err()
            .filter(|failure| failure.unresolved)
            .map(|failure| ArtifactWork::Unresolved(failure.stop.clone()));
        result
    }
}
