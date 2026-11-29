use std::{
    io,
    sync::{Arc, Mutex, MutexGuard},
};

use tokio::{task::JoinHandle, time::Instant};

use super::{ArtifactCheckpoint, runner::Stop};
use crate::interrupt::InterruptMonitor;

#[cfg(test)]
pub(super) type PublicationFault = (
    &'static str,
    usize,
    Box<dyn FnOnce() -> io::Result<()> + Send>,
);

#[derive(Debug)]
pub(super) struct FinalPublicationFailure {
    pub(super) stop: Stop,
    pub(super) unconfirmed: bool,
}

impl From<Stop> for FinalPublicationFailure {
    fn from(stop: Stop) -> Self {
        Self {
            stop,
            unconfirmed: false,
        }
    }
}

struct Admission {
    cutoff: Instant,
    progress: Mutex<Progress>,
}

#[derive(Default)]
struct Progress {
    closed: bool,
    started: bool,
}

impl Admission {
    fn progress(&self) -> MutexGuard<'_, Progress> {
        self.progress
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn admit(&self) -> io::Result<()> {
        let mut progress = self.progress();
        if progress.closed || Instant::now() >= self.cutoff {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "final publication admission closed",
            ));
        }
        // The waiter can close admission while the filesystem operation is still active.
        progress.started = true;
        Ok(())
    }

    fn close(&self) -> bool {
        let mut progress = self.progress();
        progress.closed = true;
        progress.started
    }
}

pub(super) struct FinalPublication<T> {
    completion: JoinHandle<io::Result<T>>,
    admission: Arc<Admission>,
    name: &'static str,
}

impl<T> Drop for FinalPublication<T> {
    fn drop(&mut self) {
        self.admission.close();
    }
}

impl<T: Send + 'static> FinalPublication<T> {
    pub(super) fn spawn(
        name: &'static str,
        cutoff: Instant,
        install: impl FnOnce(&ArtifactCheckpoint<'_>) -> io::Result<T> + Send + 'static,
        #[cfg(test)] fault: Option<PublicationFault>,
    ) -> Self {
        let admission = Arc::new(Admission {
            cutoff,
            progress: Mutex::new(Progress::default()),
        });
        let worker_admission = Arc::clone(&admission);
        let completion = tokio::task::spawn_blocking(move || {
            #[cfg(test)]
            let _fault = fault
                .map(|(point, skip, action)| crate::io_faults::arm_action(point, skip, action));
            install(&|| worker_admission.admit())
        });
        Self {
            completion,
            admission,
            name,
        }
    }

    pub(super) async fn wait(
        mut self,
        interrupts: &mut InterruptMonitor,
        interrupt_seen: bool,
    ) -> (Result<T, FinalPublicationFailure>, bool) {
        let cutoff = self.admission.cutoff;
        let (stop, interrupted) = tokio::select! {
            biased;
            () = tokio::time::sleep_until(cutoff) => (Stop::budget(), false),
            signal = interrupts.first(), if !interrupt_seen => (Stop::interrupt(signal), true),
            receipt = &mut self.completion => {
                if Instant::now() >= cutoff {
                    return (Err(self.uncertain_or_rejected(Stop::budget())), false);
                }
                let result = match receipt {
                    Ok(result) => result.map_err(|error| Stop::infrastructure(error).into()),
                    Err(error) => Err(self.uncertain_or_rejected(Stop::infrastructure(error))),
                };
                return (result, false);
            }
        };
        // A queued worker keeps ownership of disposal of its staging file.
        let stop = if Instant::now() >= cutoff {
            Stop::budget()
        } else {
            stop
        };
        (Err(self.uncertain_or_rejected(stop)), interrupted)
    }

    fn uncertain_or_rejected(&self, mut stop: Stop) -> FinalPublicationFailure {
        let unconfirmed = self.admission.close();
        if unconfirmed {
            stop.reason = format!(
                "{} publication was not confirmed ({}); check {}",
                self.name, stop.reason, self.name,
            );
        }
        FinalPublicationFailure { stop, unconfirmed }
    }
}
