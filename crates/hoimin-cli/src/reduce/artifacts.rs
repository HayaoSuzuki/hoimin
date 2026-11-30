//! Artifact names stay relative to an owned directory even if its public path is
//! renamed or replaced. Callers own disk admission before these writes.
use super::{
    artifact_rollback::PublishedArtifact,
    output_directory::{OutputDirectory, PreparedOutputDirectory},
    runner::{StageFailure, Stop},
};
use crate::interrupt::InterruptMonitor;
use crate::workspace::MeterReading;
use cap_std::fs::{Dir, OpenOptions};
use hoimin_core::{DiskDecision, DiskObservation, DiskPolicy, RunLimits};
use std::{
    io::{self, Read, Write},
    path::Path,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
};
use tokio::{sync::oneshot, time::Instant};

#[cfg(test)]
type OutputPrepareFault = (&'static str, Box<dyn FnOnce() -> io::Result<()> + Send>);

struct CancelOutputPreparation {
    cancelled: Arc<AtomicBool>,
    task: tokio::task::AbortHandle,
}

impl Drop for CancelOutputPreparation {
    fn drop(&mut self) {
        self.cancelled.store(true, Ordering::Release);
        self.task.abort();
    }
}

pub(super) const ARTIFACT_STAGE_PREFIX: &str = ".hoimin-artifact-";

pub(super) fn disk_policy(limits: &RunLimits) -> DiskPolicy {
    DiskPolicy {
        max_owned_bytes: limits.max_workspace_size,
        min_free_bytes: limits.min_free_space,
    }
}

pub(super) fn fits_on_disk(reading: &MeterReading, policy: DiskPolicy, additional: u64) -> bool {
    let Some(owned_bytes) = reading.owned_bytes.checked_add(additional) else {
        return false;
    };
    let Some(available_bytes) = reading
        .available_by_filesystem
        .values()
        .min()
        .and_then(|available| available.checked_sub(additional))
    else {
        return false;
    };
    matches!(
        policy.evaluate(DiskObservation {
            owned_bytes,
            available_bytes,
            measured_in: reading.elapsed
        }),
        DiskDecision::Continue
    )
}

#[derive(Clone)]
pub(super) struct Artifacts {
    directory: Arc<Dir>,
    staging_cleanup: Arc<Mutex<Option<StagingCleanup>>>,
}

/// Ready receipts can be discarded after their Tokio runtime has shut down.
#[derive(Clone)]
pub(super) struct StagingCleanup(mpsc::Sender<StagingDiscard>);

struct StagingDiscard {
    staged: StagedArtifact,
    settled: Option<oneshot::Sender<io::Result<()>>>,
}

impl StagingCleanup {
    fn start() -> io::Result<Self> {
        let (send, receive) = mpsc::channel::<StagingDiscard>();
        std::thread::Builder::new()
            .name("hoimin-reduce-staging-cleanup".to_owned())
            .spawn(move || {
                for StagingDiscard { staged, settled } in receive {
                    let result =
                        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| staged.discard()))
                            .unwrap_or_else(|_| Err(io::Error::other("staging cleanup panicked")));
                    if let Some(settled) = settled {
                        let _ = settled.send(result);
                    }
                }
            })?;
        Ok(Self(send))
    }

    pub(super) fn receipt(self, staged: StagedArtifact) -> StagingReceipt {
        StagingReceipt {
            staged: Some(staged),
            cleanup: self,
        }
    }
}

pub(super) struct StagingReceipt {
    staged: Option<StagedArtifact>,
    cleanup: StagingCleanup,
}

impl StagingReceipt {
    pub(super) fn claim(mut self) -> StagedArtifact {
        self.staged
            .take()
            .expect("staging receipt already consumed")
    }

    pub(super) async fn discard(mut self) -> io::Result<()> {
        let (settled, completed) = oneshot::channel();
        self.enqueue(Some(settled))?;
        completed.await.map_err(io::Error::other)?
    }

    fn enqueue(&mut self, settled: Option<oneshot::Sender<io::Result<()>>>) -> io::Result<()> {
        if let Some(staged) = self.staged.take() {
            self.cleanup
                .0
                .send(StagingDiscard { staged, settled })
                .map_err(|mpsc::SendError(StagingDiscard { mut staged, .. })| {
                    // Disarm inline removal when the cleanup worker cannot receive the file.
                    staged.name = None;
                    io::Error::other(
                        "staging cleanup worker is unavailable; temporary file retained",
                    )
                })?;
        }
        Ok(())
    }
}

impl Drop for StagingReceipt {
    fn drop(&mut self) {
        let _ = self.enqueue(None);
    }
}

/// The final name is installed even when removal of its staging alias fails.
#[derive(Debug)]
pub(super) struct FinalInstallation<T> {
    pub(super) artifact: T,
    pub(super) cleanup: io::Result<()>,
}

pub(super) struct StagedArtifact {
    directory: Arc<Dir>,
    name: Option<String>,
    file: Option<cap_std::fs::File>,
}

#[derive(Debug, thiserror::Error)]
#[error("{operation} (discard staged artifact: {discard})")]
struct StageDiscardError {
    operation: io::Error,
    discard: io::Error,
}

#[derive(Debug, thiserror::Error)]
#[error("{}", .0.reason)]
struct TrialPublicationDenied(Stop);

pub(super) fn stage_discard_failed(error: &io::Error) -> bool {
    error
        .get_ref()
        .is_some_and(<dyn std::error::Error + Send + Sync>::is::<StageDiscardError>)
}

impl StagedArtifact {
    #[cfg(test)]
    pub(super) fn publish(self, destination: &str) -> io::Result<()> {
        self.publish_final(destination, &|| Ok(()))?.cleanup
    }

    pub(super) fn publish_final(
        mut self,
        destination: &str,
        admit: &super::ArtifactCheckpoint<'_>,
    ) -> io::Result<FinalInstallation<()>> {
        drop(self.file.take());
        match self.publish_name(destination, &|| admit_final_name(admit)) {
            Ok(()) => Ok(FinalInstallation {
                artifact: (),
                cleanup: self.cleanup_final(),
            }),
            Err(error) => Err(self.reject(error)),
        }
    }

    pub(super) fn publish_tracked(
        mut self,
        destination: &'static str,
        admit: &super::ArtifactCheckpoint<'_>,
    ) -> io::Result<FinalInstallation<PublishedArtifact>> {
        if let Err(error) = self.publish_name(destination, &|| admit_final_name(admit)) {
            return Err(self.reject(error));
        }
        let published = PublishedArtifact::new(
            Arc::clone(&self.directory),
            destination,
            self.file
                .take()
                .expect("finished artifact retains its file handle"),
        );
        Ok(FinalInstallation {
            artifact: published,
            cleanup: self.cleanup_final(),
        })
    }

    fn cleanup_final(self) -> io::Result<()> {
        crate::io_faults::checked_io!("reduce.final_output.cleanup", self.discard())
    }

    /// The cleanup result is separate evidence from a successful publication.
    /// The hard-link fallback can install the final name and fail to remove the staging alias.
    pub(super) fn publish_trial(
        mut self,
        destination: &str,
        check_stop: impl Fn() -> Result<(), Stop>,
    ) -> Result<io::Result<()>, StageFailure> {
        drop(self.file.take());
        if let Err(stop) = check_stop() {
            return Err(StageFailure::from(stop).after_discard(destination, self.discard()));
        }
        // Native preparation and a failed exclusive rename can both outlast the preflight.
        match self.publish_name(destination, &|| {
            crate::io_faults::checked_io!(
                "reduce.trial_output.before_admission",
                check_stop().map_err(|stop| io::Error::other(TrialPublicationDenied(stop)))
            )?;
            crate::io_faults::checked_io!("reduce.trial_output.publish", Ok(()))
        }) {
            Ok(()) => Ok(self.discard()),
            Err(error) => Err(match error.downcast::<TrialPublicationDenied>() {
                Ok(TrialPublicationDenied(stop)) => {
                    StageFailure::from(stop).after_discard(destination, self.discard())
                }
                Err(error) => self.reject(error).into(),
            }),
        }
    }

    fn publish_name(
        &mut self,
        destination: &str,
        admit: &super::ArtifactCheckpoint<'_>,
    ) -> io::Result<()> {
        let source = self.name.as_deref().expect("owned staging name");
        #[cfg(windows)]
        {
            crate::workspace::rename_regular_file_noreplace(
                self.directory.as_ref(),
                source.as_ref(),
                destination.as_ref(),
                admit,
            )?;
            self.name = None;
        }
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        {
            use rustix::{
                fs::{RenameFlags, renameat_with},
                io::Errno,
            };
            admit()?;
            match renameat_with(
                self.directory.as_ref(),
                source,
                self.directory.as_ref(),
                destination,
                RenameFlags::NOREPLACE,
            ) {
                Ok(()) => self.name = None,
                // Filesystems without exclusive rename can still publish a complete file by link.
                Err(Errno::NOSYS | Errno::INVAL | Errno::OPNOTSUPP) => {
                    admit()?;
                    self.directory
                        .hard_link(source, self.directory.as_ref(), destination)?;
                }
                Err(error) => return Err(error.into()),
            }
        }
        #[cfg(all(unix, not(any(target_os = "linux", target_os = "macos"))))]
        {
            admit()?;
            self.directory
                .hard_link(source, self.directory.as_ref(), destination)?;
        }
        Ok(())
    }

    pub(super) fn discard(mut self) -> io::Result<()> {
        self.remove_staging_name()
    }

    pub(super) fn reject(self, operation: io::Error) -> io::Error {
        match self.discard() {
            Ok(()) => operation,
            Err(discard) => io::Error::other(StageDiscardError { operation, discard }),
        }
    }

    fn remove_staging_name(&mut self) -> io::Result<()> {
        drop(self.file.take());
        if let Some(name) = self.name.as_deref() {
            match crate::io_faults::checked_io!(
                "reduce.artifact.discard",
                self.directory.remove_file(name)
            ) {
                Ok(()) => {}
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => return Err(error),
            }
            self.name = None;
        }
        Ok(())
    }
}

fn admit_final_name(admit: &super::ArtifactCheckpoint<'_>) -> io::Result<()> {
    crate::io_faults::checked_io!("reduce.final_output.before_admission", admit())?;
    crate::io_faults::checked_io!("reduce.final_output.publish", Ok(()))
}

impl Drop for StagedArtifact {
    fn drop(&mut self) {
        let _ = self.remove_staging_name();
    }
}
impl Artifacts {
    pub(super) async fn prepare(
        path: &Path,
        deadline: Instant,
        interrupts: &mut InterruptMonitor,
    ) -> Result<Self, Stop> {
        Self::prepare_inner(
            path,
            deadline,
            interrupts,
            #[cfg(test)]
            None,
        )
        .await
    }

    async fn prepare_inner(
        path: &Path,
        deadline: Instant,
        interrupts: &mut InterruptMonitor,
        #[cfg(test)] fault: Option<OutputPrepareFault>,
    ) -> Result<Self, Stop> {
        if Instant::now() >= deadline {
            return Err(Stop::budget());
        }
        let path = path.to_owned();
        let cancelled = Arc::new(AtomicBool::new(false));
        let worker_cancelled = Arc::clone(&cancelled);
        let mut task = tokio::task::spawn_blocking(move || {
            #[cfg(test)]
            let _fault =
                fault.map(|(point, action)| crate::io_faults::arm_action(point, 0, action));
            OutputDirectory::prepare(&path, || {
                if worker_cancelled.load(Ordering::Acquire) || Instant::now() >= deadline {
                    Err(io::Error::other("output directory preparation stopped"))
                } else {
                    Ok(())
                }
            })
            .and_then(|prepared| PreparedOutputDirectory::new(prepared, deadline))
        });
        let _cancel_on_drop = CancelOutputPreparation {
            cancelled,
            task: task.abort_handle(),
        };
        let prepared = tokio::select! {
            biased;
            () = tokio::time::sleep_until(deadline) => return Err(Stop::budget()),
            signal = interrupts.first() => return Err(if Instant::now() >= deadline {
                Stop::budget()
            } else {
                Stop::interrupt(signal)
            }),
            result = &mut task => result,
        };
        if Instant::now() >= deadline {
            return Err(Stop::budget());
        }
        let prepared = prepared
            .map_err(Stop::infrastructure)?
            .map_err(Stop::infrastructure)?;
        prepared
            .publish(|directory| Self::publish_directory(directory).map_err(Stop::infrastructure))
            .unwrap_or_else(|| Err(Stop::budget()))
    }

    #[cfg(test)]
    pub fn create(path: &Path) -> std::io::Result<Self> {
        Self::publish_directory(&mut OutputDirectory::prepare(path, || Ok(()))?)
    }

    fn publish_directory(prepared: &mut OutputDirectory) -> io::Result<Self> {
        let directory = prepared.publish()?;
        #[cfg(test)]
        crate::io_faults::check("reduce.output.published")?;
        Ok(Self {
            directory: Arc::new(directory),
            staging_cleanup: Arc::new(Mutex::new(None)),
        })
    }

    pub(super) fn staging_cleanup(&self) -> io::Result<StagingCleanup> {
        let mut cleanup = self
            .staging_cleanup
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(cleanup) = cleanup.as_ref() {
            return Ok(cleanup.clone());
        }
        let worker = StagingCleanup::start()?;
        *cleanup = Some(worker.clone());
        Ok(worker)
    }

    pub fn capability(
        &self,
        path: camino::Utf8PathBuf,
    ) -> std::io::Result<crate::workspace::RootCapability> {
        crate::workspace::RootCapability::from_dir(&self.directory, path)
    }
    fn stage_file(
        &self,
        destination: &str,
        write: impl FnOnce(&mut cap_std::fs::File) -> io::Result<()>,
    ) -> io::Result<StagedArtifact> {
        match self.directory.symlink_metadata(destination) {
            Ok(_) => return Err(io::Error::new(io::ErrorKind::AlreadyExists, destination)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        let name = format!("{ARTIFACT_STAGE_PREFIX}{}", uuid::Uuid::new_v4());
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(windows)]
        {
            use cap_std::fs::OpenOptionsExt;
            use windows_sys::Win32::Storage::FileSystem::{
                FILE_GENERIC_WRITE, FILE_READ_ATTRIBUTES,
            };

            options.access_mode(FILE_GENERIC_WRITE | FILE_READ_ATTRIBUTES);
        }
        let mut file = self.directory.open_with(&name, &options)?;
        let mut staged = StagedArtifact {
            directory: Arc::clone(&self.directory),
            name: Some(name),
            file: None,
        };
        let result = write(&mut file).and_then(|()| file.sync_all());
        if let Err(error) = result {
            drop(file);
            return Err(staged.reject(error));
        }
        staged.file = Some(file);
        Ok(staged)
    }
    pub(super) fn stage_write_checked(
        &self,
        name: &str,
        bytes: &[u8],
        check: impl Fn() -> io::Result<()>,
    ) -> io::Result<StagedArtifact> {
        check()?;
        let staged = self.stage_file(name, |file| {
            #[cfg(test)]
            crate::io_faults::check("reduce.artifact.final_write_started")?;
            for chunk in bytes.chunks(64 * 1024) {
                check()?;
                file.write_all(chunk)?;
            }
            check()
        })?;
        if let Err(error) = check() {
            return Err(staged.reject(error));
        }
        Ok(staged)
    }
    #[cfg(test)]
    pub fn write(&self, name: &str, bytes: &[u8]) -> std::io::Result<()> {
        self.stage_write_checked(name, bytes, || Ok(()))?
            .publish(name)
    }
    pub(super) fn stage_copy(
        &self,
        name: &str,
        source: &Path,
        expected: u64,
        check: impl Fn() -> io::Result<()>,
    ) -> io::Result<StagedArtifact> {
        check()?;
        let mut source = crate::artifacts::open_regular_file(source)?
            .ok_or_else(|| std::io::Error::other("execution output is not a regular file"))?;
        if source.metadata()?.len() != expected {
            return Err(std::io::Error::other("execution output length changed"));
        }
        #[cfg(test)]
        crate::io_faults::check("reduce.artifact.before_copy")?;
        check()?;
        // Use the size admitted by the runner as the transfer's byte budget.
        let mut source = CheckedRead {
            source: crate::finite_file::SnapshotReader::borrowed(&mut source, expected),
            check: &check,
        };
        let staged = self.stage_file(name, |target| {
            #[cfg(test)]
            crate::io_faults::check("reduce.artifact.copy_started")?;
            std::io::copy(&mut source, target)?;
            check()
        })?;
        if let Err(error) = check() {
            return Err(staged.reject(error));
        }
        Ok(staged)
    }
    #[cfg(test)]
    fn copy(&self, name: &str, source: &Path, expected: u64) -> io::Result<()> {
        self.stage_copy(name, source, expected, || Ok(()))?
            .publish(name)
    }
}

struct CheckedRead<R, F> {
    source: R,
    check: F,
}

impl<R: Read, F: Fn() -> io::Result<()>> Read for CheckedRead<R, F> {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        (self.check)()?;
        self.source.read(buffer)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::quint_itf::{number, states};
    use crate::workspace::FilesystemKey;
    use std::time::Duration;

    #[tokio::test]
    async fn unavailable_staging_worker_reports_an_error_without_unlinking_inline() {
        let temporary = tempfile::tempdir().unwrap();
        let output = temporary.path().join("output");
        let artifacts = Artifacts::create(&output).unwrap();
        let staged = artifacts
            .stage_write_checked("report.json", b"{}", || Ok(()))
            .unwrap();
        let (send, receive) = mpsc::channel();
        drop(receive);
        let receipt = StagingCleanup(send).receipt(staged);
        let probe = crate::io_faults::arm_action("reduce.artifact.discard", 0, || Ok(()));

        let error = receipt.discard().await.unwrap_err();

        assert!(
            error
                .to_string()
                .contains("staging cleanup worker is unavailable")
        );
        assert!(
            !probe.triggered(),
            "unavailable worker caused an inline unlink"
        );
        assert_eq!(std::fs::read_dir(&output).unwrap().count(), 1);
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_artifact_capacity_headroomStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_artifact_capacity_exactOwnedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_artifact_capacity_exactReserveStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_artifact_capacity_ownedOverflowStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_artifact_capacity_reserveOverflowStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_artifact_capacity_missingStep_0.itf.json"))]
    fn quint_reduce_artifact_capacity_uses_live_disk_thresholds(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let reading = MeterReading {
            owned_bytes: number(&expected["owned"]),
            available_by_filesystem: expected["free"]
                .as_array()
                .unwrap()
                .iter()
                .enumerate()
                .map(|(index, free)| (FilesystemKey(u64::try_from(index).unwrap()), number(free)))
                .collect(),
            conservative_entries: false,
            elapsed: Duration::ZERO,
        };
        let policy = DiskPolicy {
            max_owned_bytes: number(&expected["limit"]).try_into().unwrap(),
            min_free_bytes: number(&expected["reserve"]).try_into().unwrap(),
        };

        let admitted = fits_on_disk(&reading, policy, number(&expected["additional"]));

        assert_eq!(admitted, expected["fits"].as_bool().unwrap());
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_artifact_copy_growStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_artifact_copy_shrinkStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_artifact_copy_exactStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_artifact_copy_zeroStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_artifact_copy_mismatchStep_0.itf.json"))]
    fn quint_reduce_artifact_copy_uses_admitted_length(#[case] trace: &str) {
        let states = states(trace);
        let observed = &states[1]["s"];
        let expected = &states.last().unwrap()["s"];
        let retained = number(&observed["retained"]);
        let initial_length = number(&observed["observed"]);
        let available = number(&expected["available"]);
        let parent = tempfile::tempdir().unwrap();
        let source = parent.path().join("spool");
        let output = parent.path().join("output");
        let payload = vec![b'x'; usize::try_from(initial_length).unwrap()];
        std::fs::write(&source, &payload).unwrap();
        let artifacts = Artifacts::create(&output).unwrap();
        let fault = (available != initial_length).then(|| {
            let source = source.clone();
            crate::io_faults::arm_action("reduce.artifact.before_copy", 0, move || {
                std::fs::OpenOptions::new()
                    .write(true)
                    .open(source)?
                    .set_len(available)
            })
        });

        let result = artifacts.copy("execution.bin", &source, retained);

        if let Some(fault) = fault {
            assert!(fault.triggered());
        }
        let destination = output.join("execution.bin");
        let error_kind = match expected["phase"]["tag"].as_str().unwrap() {
            "Published" => {
                result.unwrap();
                let bytes = std::fs::read(destination).unwrap();
                assert_eq!(bytes.len() as u64, number(&expected["output"]));
                assert_eq!(bytes, payload);
                return;
            }
            "LengthMismatch" => std::io::ErrorKind::Other,
            "Grew" => std::io::ErrorKind::InvalidData,
            "Shrank" => std::io::ErrorKind::UnexpectedEof,
            phase => panic!("unexpected copy phase {phase}"),
        };
        assert_eq!(result.unwrap_err().kind(), error_kind);
        assert!(!destination.exists());
    }
    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_output_directory_heldDeadlineStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_output_directory_readyInterruptStep_0.itf.json"))]
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn quint_output_directory_stops_while_preparing(#[case] trace: &str) {
        use std::time::Duration;

        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let interrupted = expected["stop"]["tag"] == "Interrupted";
        let parent = tempfile::tempdir().unwrap();
        let output = parent.path().join("output");
        let task_path = output.clone();
        let (signals, received) = tokio::sync::mpsc::unbounded_channel();
        let mut interrupts = crate::interrupt::spawn_test_monitor(received, |_| {
            panic!("unexpected second interrupt")
        });
        let (entered, started) = tokio::sync::oneshot::channel();
        let (release, gate) = std::sync::mpsc::channel();
        let point = if interrupted {
            "reduce.output.ready"
        } else {
            "reduce.output.prepare"
        };
        let fault: OutputPrepareFault = (
            point,
            Box::new(move || {
                entered.send(()).unwrap();
                gate.recv_timeout(Duration::from_secs(5)).unwrap();
                Ok(())
            }),
        );
        let deadline = Instant::now()
            + if interrupted {
                Duration::from_secs(4)
            } else {
                Duration::from_millis(600)
            };
        let mut task = tokio::spawn(async move {
            Artifacts::prepare_inner(&task_path, deadline, &mut interrupts, Some(fault)).await
        });
        tokio::time::timeout(Duration::from_secs(1), started)
            .await
            .unwrap()
            .unwrap();
        if interrupted {
            signals.send(Ok(())).unwrap();
        }
        let Ok(outcome) = tokio::time::timeout(Duration::from_millis(1400), &mut task).await else {
            release.send(()).unwrap();
            let _ = task.await;
            panic!("reduce waited for output directory preparation after it stopped");
        };
        let Err(stop) = outcome.unwrap() else {
            panic!("stopped session accepted an output directory");
        };
        assert_eq!(stop.exit_code, if interrupted { 130 } else { 4 });
        assert_eq!(output.exists(), expected["created"].as_bool().unwrap());
        release.send(()).unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while std::fs::read_dir(parent.path()).unwrap().next().is_some() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
    }

    #[cfg(any(target_os = "linux", target_os = "macos", windows))]
    #[test]
    fn quint_output_directory_handoff_keeps_the_created_directory() {
        let trace = include_str!(
            "../../../../formal/quint/traces/reduce_output_directory_replacementStep_0.itf.json"
        );
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let parent = tempfile::tempdir().unwrap();
        let output = parent.path().join("output");
        let retained = parent.path().join("retained");
        let dest = output.clone();
        let moved = retained.clone();
        let fault = crate::io_faults::arm_action("reduce.output.published", 0, move || {
            std::fs::rename(&dest, moved)?;
            std::fs::create_dir(&dest)?;
            std::fs::write(dest.join("existing"), b"foreign")
        });

        let artifacts = Artifacts::create(&output).unwrap();
        assert!(fault.triggered());
        artifacts.write("report.json", b"owned").unwrap();

        assert_eq!(expected["written"]["tag"], "Owned");
        assert_eq!(
            std::fs::read(retained.join("report.json")).unwrap(),
            b"owned"
        );
        assert!(!output.join("report.json").exists());
        assert_eq!(std::fs::read(output.join("existing")).unwrap(), b"foreign");
    }

    #[rstest::rstest]
    #[case::synchronous(false)]
    #[case::asynchronous(true)]
    #[tokio::test]
    async fn quint_output_directory_collision_preserves_the_new_occupant(
        #[case] asynchronous: bool,
    ) {
        let trace = include_str!(
            "../../../../formal/quint/traces/reduce_output_directory_collisionStep_0.itf.json"
        );
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let parent = tempfile::tempdir().unwrap();
        let output = parent.path().join("output");
        let dest = output.clone();
        let occupy = move || {
            std::fs::create_dir(&dest)?;
            std::fs::write(dest.join("existing"), b"foreign")
        };

        if asynchronous {
            let (_signals, received) = tokio::sync::mpsc::unbounded_channel();
            let mut interrupts = crate::interrupt::spawn_test_monitor(received, |_| {
                panic!("unexpected second interrupt")
            });
            let fault: OutputPrepareFault = ("reduce.output.ready", Box::new(occupy));
            let Err(stop) = Artifacts::prepare_inner(
                &output,
                Instant::now() + Duration::from_secs(30),
                &mut interrupts,
                Some(fault),
            )
            .await
            else {
                panic!("output preparation replaced an existing directory");
            };
            assert_eq!(stop.exit_code, 3);
            tokio::time::timeout(Duration::from_secs(2), async {
                while std::fs::read_dir(parent.path()).unwrap().count() > 1 {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            })
            .await
            .expect("collision staging directory should be discarded");
        } else {
            let fault = crate::io_faults::arm_action("reduce.output.ready", 0, occupy);
            let Err(error) = Artifacts::create(&output) else {
                panic!("output creation replaced an existing directory");
            };
            assert!(fault.triggered());
            assert_eq!(error.kind(), io::ErrorKind::AlreadyExists);
        }
        assert_eq!(expected["phase"]["tag"], "Collision");
        assert_eq!(std::fs::read(output.join("existing")).unwrap(), b"foreign");
        assert_eq!(
            std::fs::read_dir(parent.path()).unwrap().count() > 1,
            expected["stage"]
        );
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn output_directory_rejects_a_replaced_staging_entry() {
        use crate::reduce::output_directory::OUTPUT_STAGE_PREFIX;

        let parent = tempfile::tempdir().unwrap();
        let directory = parent.path().to_owned();
        let output = directory.join("output");
        let fault = crate::io_faults::arm_action("reduce.output.ready", 0, move || {
            let staged = std::fs::read_dir(&directory)?
                .map(|entry| entry.unwrap())
                .find(|entry| {
                    entry
                        .file_name()
                        .to_string_lossy()
                        .starts_with(OUTPUT_STAGE_PREFIX)
                })
                .expect("prepared staging directory");
            std::fs::rename(staged.path(), directory.join("retained"))?;
            std::fs::create_dir(staged.path())?;
            std::fs::write(staged.path().join("existing"), b"foreign")
        });

        let Err(error) = Artifacts::create(&output) else {
            panic!("handoff accepted a replaced staging entry");
        };
        assert!(fault.triggered());
        assert!(
            error
                .to_string()
                .contains("staged output directory was replaced")
        );
        assert!(!output.exists());
        let retained = std::fs::read_dir(parent.path())
            .unwrap()
            .map(|entry| entry.unwrap())
            .find(|entry| {
                entry
                    .file_name()
                    .to_string_lossy()
                    .starts_with(OUTPUT_STAGE_PREFIX)
            })
            .unwrap();
        assert_eq!(
            std::fs::read(retained.path().join("existing")).unwrap(),
            b"foreign"
        );
    }

    #[cfg(unix)]
    #[test]
    fn output_directory_replacement_cannot_redirect_publication() {
        // Arrange
        let parent = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let path = parent.path().join("output");
        let artifacts = Artifacts::create(&path).unwrap();
        let retained = parent.path().join("retained");
        std::fs::rename(&path, &retained).unwrap();
        std::os::unix::fs::symlink(outside.path(), &path).unwrap();
        // Act
        artifacts.write("report.json", b"evidence").unwrap();
        // Assert
        assert_eq!(
            (
                std::fs::read(retained.join("report.json")).unwrap(),
                outside.path().join("report.json").exists()
            ),
            (b"evidence".to_vec(), false)
        );
    }
    #[test]
    fn failed_write_removes_partial_artifact() {
        // Arrange
        let parent = tempfile::tempdir().unwrap();
        let path = parent.path().join("output");
        let artifacts = Artifacts::create(&path).unwrap();
        // Act
        let result = artifacts.stage_file("proposal.diff", |file| {
            file.write_all(b"partial")?;
            assert!(!path.join("proposal.diff").exists());
            Err(std::io::Error::other("injected write failure"))
        });
        // Assert
        assert!(result.is_err());
        assert!(!path.join("proposal.diff").exists());
        assert!(std::fs::read_dir(path).unwrap().next().is_none());
    }

    #[test]
    fn a_copy_error_reports_failed_staging_discard() {
        let parent = tempfile::tempdir().unwrap();
        let path = parent.path().join("output");
        let artifacts = Artifacts::create(&path).unwrap();
        let fault = crate::io_faults::arm("reduce.artifact.discard");

        let Err(error) = artifacts.stage_file("execution.bin", |file| {
            file.write_all(b"partial")?;
            Err(io::Error::other("copy failed"))
        }) else {
            panic!("the copy failure was lost");
        };

        assert!(fault.triggered());
        assert!(stage_discard_failed(&error));
        assert!(
            error
                .to_string()
                .contains("copy failed (discard staged artifact:")
        );
        assert!(!path.join("execution.bin").exists());
    }

    #[cfg(unix)]
    #[test]
    fn failed_final_alias_cleanup_preserves_the_published_hard_link() {
        let parent = tempfile::tempdir().unwrap();
        let path = parent.path().join("output");
        let artifacts = Artifacts::create(&path).unwrap();
        let staged = artifacts
            .stage_write_checked("report.json", b"evidence", || Ok(()))
            .unwrap();
        artifacts
            .directory
            .hard_link(
                staged.name.as_deref().unwrap(),
                &artifacts.directory,
                "report.json",
            )
            .unwrap();
        let fault = crate::io_faults::arm("reduce.artifact.discard");

        assert!(staged.cleanup_final().is_err());
        assert!(fault.triggered());
        assert_eq!(
            std::fs::read(path.join("report.json")).unwrap(),
            b"evidence"
        );
    }

    #[test]
    fn artifact_creation_does_not_overwrite_existing_evidence() {
        // Arrange
        let parent = tempfile::tempdir().unwrap();
        let path = parent.path().join("output");
        let artifacts = Artifacts::create(&path).unwrap();
        artifacts.write("report.json", b"first").unwrap();
        // Act
        let result = artifacts.write("report.json", b"second");
        // Assert
        assert!(result.is_err());
    }
    #[test]
    fn quint_output_directory_cancels_a_dropped_queued_preparation() {
        use std::future::Future;
        use std::task::{Context, Waker};

        let history = states(include_str!(
            "../../../../formal/quint/traces/reduce_output_directory_droppedQueuedStep_0.itf.json"
        ));
        let expected = &history.last().unwrap()["s"];
        let admitted = history
            .iter()
            .any(|state| state["s"]["phase"]["tag"] == "Staging");
        let runtime = tokio::runtime::Builder::new_current_thread()
            .max_blocking_threads(1)
            .enable_all()
            .build()
            .unwrap();
        runtime.block_on(async {
            let parent = tempfile::tempdir().unwrap();
            let output = parent.path().join("output");
            let (_signals, received) = tokio::sync::mpsc::unbounded_channel();
            let mut interrupts = crate::interrupt::spawn_test_monitor(received, |_| {
                panic!("unexpected second interrupt")
            });
            let (entered, entered_rx) = tokio::sync::oneshot::channel();
            let (release, gate) = std::sync::mpsc::channel();
            let worker = tokio::task::spawn_blocking(move || {
                entered.send(()).unwrap();
                gate.recv_timeout(Duration::from_secs(5)).unwrap();
            });
            tokio::time::timeout(Duration::from_secs(2), entered_rx)
                .await
                .unwrap()
                .unwrap();
            let (started, started_rx) = tokio::sync::oneshot::channel();
            let fault: OutputPrepareFault = (
                "reduce.output.prepare",
                Box::new(move || {
                    started.send(()).unwrap();
                    Ok(())
                }),
            );
            let mut preparation = Box::pin(Artifacts::prepare_inner(
                &output,
                Instant::now() + Duration::from_secs(30),
                &mut interrupts,
                Some(fault),
            ));
            assert!(
                preparation
                    .as_mut()
                    .poll(&mut Context::from_waker(Waker::noop()))
                    .is_pending()
            );
            drop(preparation);
            release.send(()).unwrap();
            worker.await.unwrap();
            let settled = tokio::time::timeout(Duration::from_secs(2), started_rx)
                .await
                .expect("output preparation settled");
            assert_eq!(
                settled.is_ok(),
                admitted,
                "abandoned output preparation reached filesystem admission"
            );
            assert_eq!(output.exists(), expected["created"]);
        });
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    struct OutputPreparationReadyWake(tokio::sync::Notify);

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    impl std::task::Wake for OutputPreparationReadyWake {
        fn wake(self: Arc<Self>) {
            self.0.notify_one();
        }
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[rstest::rstest]
    #[case::runtime_shutdown(false, include_str!("../../../../formal/quint/traces/reduce_output_directory_droppedReadyShutdownStep_0.itf.json"))]
    #[case::parked_deadline(true, include_str!("../../../../formal/quint/traces/reduce_output_directory_parkedDeadlineStep_0.itf.json"))]
    #[test]
    fn quint_output_directory_discards_an_unread_directory(
        #[case] parked_until_deadline: bool,
        #[case] trace: &str,
    ) {
        use std::future::Future;
        use std::task::{Context, Waker};

        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        if parked_until_deadline {
            assert!(history.iter().any(|row| {
                row["s"]["phase"]["tag"] == "Expired"
                    && row["s"]["stage"] == false
                    && row["s"]["stop"]["tag"] == "NoStop"
            }));
            assert_eq!(expected["stop"]["tag"], "Deadline");
        }
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let (parent, output, probe) = runtime.block_on(async {
            let parent = tempfile::tempdir().unwrap();
            let output = parent.path().join("output");
            let (_signals, received) = tokio::sync::mpsc::unbounded_channel();
            let mut interrupts = crate::interrupt::spawn_test_monitor(received, |_| {
                panic!("unexpected second interrupt")
            });
            let (entered, entered_rx) = tokio::sync::oneshot::channel();
            let (release, gate) = std::sync::mpsc::channel();
            let fault: OutputPrepareFault = (
                "reduce.output.ready",
                Box::new(move || {
                    entered.send(()).unwrap();
                    gate.recv_timeout(Duration::from_secs(5))
                        .map_err(std::io::Error::other)
                }),
            );
            let deadline =
                Instant::now() + Duration::from_secs(if parked_until_deadline { 4 } else { 30 });
            let mut preparation = Box::pin(Artifacts::prepare_inner(
                &output,
                deadline,
                &mut interrupts,
                Some(fault),
            ));
            let ready = Arc::new(OutputPreparationReadyWake(tokio::sync::Notify::new()));
            let waker = Waker::from(Arc::clone(&ready));
            assert!(
                preparation
                    .as_mut()
                    .poll(&mut Context::from_waker(&waker))
                    .is_pending()
            );
            tokio::time::timeout(Duration::from_secs(2), entered_rx)
                .await
                .unwrap()
                .unwrap();
            release.send(()).unwrap();
            tokio::time::timeout(Duration::from_secs(2), ready.0.notified())
                .await
                .expect("output preparation completed before its receipt was read");
            assert!(Instant::now() < deadline);
            assert_eq!(std::fs::read_dir(parent.path()).unwrap().count(), 1);
            let probe = crate::io_faults::arm_action("reduce.output.discard", 0, || Ok(()));
            if parked_until_deadline {
                tokio::time::timeout_at(deadline + Duration::from_secs(3), async {
                    while std::fs::read_dir(parent.path()).unwrap().next().is_some() {
                        tokio::time::sleep(Duration::from_millis(10)).await;
                    }
                })
                .await
                .expect("worker removed the unread directory at the cutoff");
                assert!(Instant::now() >= deadline);
                // Observe the stop after cleanup has completed without polling the waiter.
                let result = tokio::time::timeout(Duration::from_secs(2), preparation)
                    .await
                    .expect("parked waiter observes its deadline");
                let Err(stop) = result else {
                    panic!("parked output preparation published after its deadline");
                };
                assert_eq!((stop.exit_code, stop.reason.as_str()), (4, "total_timeout"));
            } else {
                drop(preparation);
            }
            (parent, output, probe)
        });
        drop(runtime);

        let settle_by = std::time::Instant::now() + Duration::from_secs(2);
        while std::fs::read_dir(parent.path()).unwrap().next().is_some() {
            assert!(
                std::time::Instant::now() < settle_by,
                "unread output directory was not removed"
            );
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(output.exists(), expected["created"]);
        let discard_thread = if probe.triggered() {
            "FormerWaiter"
        } else {
            "BlockingWorker"
        };
        assert_eq!(discard_thread, expected["discardThread"]["tag"]);
    }
}
