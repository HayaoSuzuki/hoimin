use std::ffi::OsString;
use std::fs::File;
use std::io::{self, Seek, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use camino::Utf8PathBuf;
use cap_std::fs::{Dir, OpenOptions};
use hoimin_core::RunConfig;
use tokio::time::Instant;
use zstd::stream::write::Encoder;

use crate::artifacts::report_archive::{ArchiveReader, PROGRESS_BYTES, WINDOW_LOG};
use crate::artifacts::run_report::{ReportReadError, read_progress_archive};
use crate::workspace::DiskWriteBudget;

const STAGED_FILE: &str = "report.zst";

pub(crate) struct Destination {
    parent: Arc<Dir>,
    name: OsString,
    path: PathBuf,
}

impl Destination {
    pub(crate) fn open(
        config: &RunConfig,
        protected: &[PathBuf],
        requested: &Path,
    ) -> io::Result<Self> {
        let entry =
            crate::metrics_destination::open_archive_destination(config, protected, requested)?;
        let (parent, name, path) = entry.into_entry();
        match parent.symlink_metadata(&name) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                Ok(Self { parent, name, path })
            }
            Err(error) => Err(error),
            Ok(_) => Err(io::Error::new(
                io::ErrorKind::AlreadyExists,
                "report destination already exists",
            )),
        }
    }

    pub(crate) fn path(&self) -> &Path {
        &self.path
    }
}

#[derive(Debug, thiserror::Error)]
#[error("{phase}: {source}")]
pub(crate) struct SaveError {
    phase: &'static str,
    #[source]
    source: io::Error,
}

impl SaveError {
    fn new(phase: &'static str, source: io::Error) -> Self {
        Self { phase, source }
    }

    fn readback(error: ReportReadError) -> Self {
        let kind = match &error {
            ReportReadError::Read { source, .. } => source.kind(),
            ReportReadError::Parse { source, .. } => {
                source.io_error_kind().unwrap_or(io::ErrorKind::InvalidData)
            }
            _ => io::ErrorKind::InvalidData,
        };
        Self::new("readback", io::Error::new(kind, error))
    }

    pub(crate) fn is_timeout(&self) -> bool {
        self.source.kind() == io::ErrorKind::TimedOut
    }
}

pub(crate) struct Receipt {
    pub(crate) save: Result<(), SaveError>,
    pub(crate) cleanup: io::Result<()>,
}

#[derive(Default)]
struct Admission {
    stopped: bool,
    attempted: bool,
}

/// The install call and a waiter giving up are ordered under this lock.
/// The lock does not cover a filesystem operation.
pub(crate) struct CommitGate {
    deadline: Instant,
    admission: Mutex<Admission>,
}

impl CommitGate {
    pub(crate) fn new(deadline: Instant) -> Self {
        Self {
            deadline,
            admission: Mutex::default(),
        }
    }

    pub(crate) fn stop(&self) -> bool {
        let mut state = self
            .admission
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.stopped = true;
        state.attempted
    }

    fn check_time(&self, state: &Admission) -> io::Result<()> {
        if state.stopped || Instant::now() >= self.deadline {
            Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "report save cutoff reached",
            ))
        } else {
            Ok(())
        }
    }

    fn check(&self) -> io::Result<()> {
        let state = self
            .admission
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        self.check_time(&state)
    }

    fn begin_install(&self) -> io::Result<()> {
        let mut state = self
            .admission
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        self.check_time(&state)?;
        state.attempted = true;
        drop(state);
        crate::io_faults::checked_io!("report.archive.install", Ok(()))
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    fn failed_rename(&self) {
        let mut state = self
            .admission
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.attempted = false;
    }
}

pub(crate) struct ArchiveOutput {
    encoder: Option<Encoder<'static, Stage>>,
    destination: Destination,
    stage_name: String,
    stage_path: PathBuf,
    budget: Arc<DiskWriteBudget>,
    emitted: blake3::Hasher,
    bytes: u64,
    summary_delivered: bool,
    failure: Option<SaveError>,
}

impl ArchiveOutput {
    #[cfg(test)]
    pub(crate) fn test_budget(&self) -> Arc<DiskWriteBudget> {
        Arc::clone(&self.budget)
    }

    pub(crate) fn start(destination: Destination, budget: Arc<DiskWriteBudget>) -> Self {
        let entry = format!(".hoimin-report-{}", uuid::Uuid::new_v4());
        let path = destination.path.with_file_name(&entry);
        Self {
            encoder: None,
            destination,
            stage_name: entry,
            stage_path: path,
            budget,
            emitted: blake3::Hasher::new(),
            bytes: 0,
            summary_delivered: false,
            failure: None,
        }
    }

    fn open_stage(&self) -> io::Result<Encoder<'static, Stage>> {
        // The first report event arrives after discovery and preflight. The
        // exact reserved staging path was already excluded from worker copies.
        let directory =
            crate::workspace::create_owned_directory(&self.destination.parent, &self.stage_name)?;
        let mut stage = Stage {
            directory: Some(directory),
            file: None,
            path: Utf8PathBuf::from(self.stage_path.to_string_lossy().into_owned()),
            budget: Arc::clone(&self.budget),
            stored: 0,
            gate: None,
            staging_name: false,
            published: false,
        };
        let mut options = OpenOptions::new();
        options.read(true).write(true).create_new(true);
        #[cfg(unix)]
        {
            use cap_std::fs::OpenOptionsExt as _;
            options.mode(0o600);
        }
        stage.file = Some(
            stage
                .directory()
                .open_with(STAGED_FILE, &options)?
                .into_std(),
        );
        stage.staging_name = true;
        let mut encoder = Encoder::new(stage, 3)?;
        encoder.include_checksum(true)?;
        encoder.window_log(WINDOW_LOG)?;
        Ok(encoder)
    }

    pub(crate) fn staging_path(&self) -> &Path {
        &self.stage_path
    }

    pub(crate) fn feed(&mut self, bytes: &[u8]) {
        if self.failure.is_some() {
            return;
        }
        if bytes.len() as u64 > PROGRESS_BYTES - self.bytes {
            self.failure = Some(SaveError::new(
                "encode",
                io::Error::other("decoded report byte limit exceeded"),
            ));
            return;
        }
        if self.encoder.is_none() {
            match self.open_stage() {
                Ok(encoder) => self.encoder = Some(encoder),
                Err(error) => {
                    self.failure = Some(SaveError::new("open stage", error));
                    return;
                }
            }
        }
        if let Err(error) = self
            .encoder
            .as_mut()
            .expect("stage opened")
            .write_all(bytes)
        {
            self.failure = Some(SaveError::new("write", error));
            return;
        }
        self.emitted.update(bytes);
        self.bytes += bytes.len() as u64;
    }

    pub(crate) fn mark_summary(&mut self) {
        self.summary_delivered = true;
    }

    pub(crate) fn mark_live_failure(&mut self) {
        if self.failure.is_none() {
            self.failure = Some(SaveError::new(
                "live report",
                io::Error::other("stdout delivery failed"),
            ));
        }
    }

    pub(crate) fn finish(mut self, gate: &Arc<CommitGate>) -> Receipt {
        let save = self.install(gate);
        let cleanup = self
            .encoder
            .as_mut()
            .map_or(Ok(()), |encoder| encoder.get_mut().discard());
        Receipt { save, cleanup }
    }

    fn install(&mut self, gate: &Arc<CommitGate>) -> Result<(), SaveError> {
        if let Some(error) = self.failure.take() {
            return Err(error);
        }
        if !self.summary_delivered {
            return Err(SaveError::new(
                "live report",
                io::Error::other("run_finished was not delivered"),
            ));
        }
        let encoder = self.encoder.as_mut().ok_or_else(|| {
            SaveError::new("close frame", io::Error::other("no staged report data"))
        })?;
        encoder.get_mut().gate = Some(Arc::clone(gate));
        gate.check()
            .and_then(|()| encoder.do_finish())
            .map_err(|error| SaveError::new("close frame", error))?;
        let stage = encoder.get_mut();
        gate.check()
            .and_then(|()| stage.sync())
            .map_err(|error| SaveError::new("sync", error))?;
        gate.check()
            .map_err(|error| SaveError::new("readback", error))?;
        let mut file = stage.file();
        file.rewind()
            .map_err(|error| SaveError::new("readback", error))?;
        let length = stage.stored;
        let reader = ArchiveReader::new(CheckedRead { file, gate }, length, PROGRESS_BYTES, None)
            .map_err(|error| SaveError::new("readback", error))?;
        let (_, decoded) =
            read_progress_archive(self.destination.path(), reader).map_err(SaveError::readback)?;
        if decoded != self.emitted.finalize() {
            return Err(SaveError::new(
                "readback",
                io::Error::other("decoded report differs from stdout"),
            ));
        }
        stage
            .publish(&self.destination, gate)
            .map_err(|error| SaveError::new("publish", error))
    }
}

struct CheckedRead<'a> {
    file: &'a File,
    gate: &'a CommitGate,
}

impl std::io::Read for CheckedRead<'_> {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        self.gate.check()?;
        crate::io_faults::checked_io!("report.archive.readback", self.file.read(bytes))
    }
}

struct Stage {
    directory: Option<Dir>,
    file: Option<File>,
    path: Utf8PathBuf,
    budget: Arc<DiskWriteBudget>,
    stored: u64,
    gate: Option<Arc<CommitGate>>,
    staging_name: bool,
    published: bool,
}

impl Stage {
    fn file(&self) -> &File {
        self.file.as_ref().expect("open archive stage")
    }
    fn directory(&self) -> &Dir {
        self.directory.as_ref().expect("owned archive stage")
    }

    fn sync(&mut self) -> io::Result<()> {
        self.flush()?;
        self.file().sync_all()
    }

    fn release_charge(&mut self) -> io::Result<()> {
        if self.stored != 0 {
            self.budget
                .release_external_staging(self.stored)
                .map_err(io::Error::other)?;
            self.stored = 0;
        }
        Ok(())
    }

    fn publish(&mut self, output: &Destination, gate: &CommitGate) -> io::Result<()> {
        let source = self.directory();
        #[cfg(unix)]
        {
            use cap_fs_ext::OsMetadataExt as _;
            use std::os::unix::fs::MetadataExt as _;
            let verified = self.file().metadata()?;
            let entry = source.symlink_metadata(STAGED_FILE)?;
            if !entry.is_file() || (entry.dev(), entry.ino()) != (verified.dev(), verified.ino()) {
                return Err(io::Error::other("report staging file identity changed"));
            }
        }
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        let moved = {
            use rustix::fs::{RenameFlags, renameat_with};
            use rustix::io::Errno;
            gate.begin_install()?;
            match crate::io_faults::checked_io!(
                "report.archive.rename",
                renameat_with(
                    source,
                    STAGED_FILE,
                    output.parent.as_ref(),
                    &output.name,
                    RenameFlags::NOREPLACE,
                )
                .map_err(io::Error::from)
            ) {
                Ok(()) => true,
                Err(error)
                    if matches!(
                        Errno::from_io_error(&error),
                        Some(Errno::NOSYS | Errno::INVAL | Errno::OPNOTSUPP)
                    ) =>
                {
                    gate.failed_rename();
                    gate.begin_install()?;
                    source.hard_link(STAGED_FILE, &output.parent, &output.name)?;
                    false
                }
                Err(error) => return Err(error),
            }
        };
        #[cfg(all(unix, not(any(target_os = "linux", target_os = "macos"))))]
        let moved = {
            gate.begin_install()?;
            source.hard_link(STAGED_FILE, &output.parent, &output.name)?;
            false
        };
        #[cfg(windows)]
        let moved = {
            crate::workspace::install_archive_noreplace(
                source,
                self.file(),
                std::ffi::OsStr::new(STAGED_FILE),
                output.parent.as_ref(),
                &output.name,
                &|| gate.begin_install(),
            )?;
            true
        };
        self.staging_name = !moved;
        self.published = true;
        Ok(())
    }

    fn discard(&mut self) -> io::Result<()> {
        self.file.take();
        // A remaining hard link is only a private alias of caller-owned bytes.
        if self.published {
            self.release_charge()?;
        }
        if self.staging_name {
            crate::io_faults::checked_io!(
                "report.archive.unlink_stage",
                self.directory().remove_file(STAGED_FILE)
            )?;
            self.staging_name = false;
        }
        self.release_charge()?;
        if let Some(directory) = self.directory.take() {
            crate::io_faults::checked_io!(
                "report.archive.remove_stage",
                directory.remove_open_dir()
            )?;
        }
        Ok(())
    }
}

impl Drop for Stage {
    fn drop(&mut self) {
        let _ = self.discard();
    }
}

impl Write for Stage {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if bytes.is_empty() {
            return Ok(0);
        }
        if let Some(gate) = &self.gate {
            gate.check()?;
        }
        if bytes.len() as u64 > PROGRESS_BYTES - self.stored {
            return Err(io::Error::other("stored report byte limit exceeded"));
        }
        let reservation = self
            .budget
            .reserve(
                &self.path,
                bytes.len() as u64,
                self.file(),
                self.stored == 0,
            )
            .map_err(io::Error::other)?;
        if let Some(gate) = &self.gate {
            gate.check()?;
        }
        let claim = reservation.begin_write();
        let result = self.file().write(bytes);
        let written = result.as_ref().copied().unwrap_or(0) as u64;
        self.stored += written;
        claim.complete_external(written).map_err(io::Error::other)?;
        result
    }

    fn flush(&mut self) -> io::Result<()> {
        self.file().flush()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TEST_OWNED_LIMIT: u64 = 8192;

    fn archive_in(directory: &Path) -> ArchiveOutput {
        let parent = Dir::open_ambient_dir(directory, cap_std::ambient_authority()).unwrap();
        let destination = Destination {
            parent: Arc::new(parent),
            name: "report.zst".into(),
            path: directory.join("report.zst"),
        };
        let budget = Arc::new(DiskWriteBudget::new(
            hoimin_core::DiskPolicy {
                max_owned_bytes: TEST_OWNED_LIMIT.try_into().unwrap(),
                min_free_bytes: 1.try_into().unwrap(),
            },
            Some(0),
            crate::workspace::DiskMeter::new(Vec::new(), crate::workspace::SystemAvailableSpace),
        ));
        ArchiveOutput::start(destination, budget)
    }

    #[test]
    fn a_timeout_while_parsing_the_staged_frame_remains_a_timeout() {
        // Arrange.
        let error = ReportReadError::Parse {
            path: "report.zst".into(),
            source: serde_json::Error::io(io::Error::new(io::ErrorKind::TimedOut, "cutoff")),
        };

        // Act.
        let result = SaveError::readback(error);

        // Assert.
        assert!(result.is_timeout());
    }

    #[test]
    fn a_stop_before_installation_cannot_admit_a_late_syscall() {
        // Arrange.
        let gate = CommitGate::new(Instant::now() + std::time::Duration::from_secs(10));
        assert!(!gate.stop());

        // Act.
        let result = gate.begin_install();

        // Assert.
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::TimedOut);
    }

    #[test]
    fn a_stop_after_admission_reports_an_unconfirmed_installation() {
        // Arrange.
        let gate = CommitGate::new(Instant::now() + std::time::Duration::from_secs(10));
        gate.begin_install().unwrap();

        // Act.
        let unconfirmed = gate.stop();

        // Assert.
        assert!(unconfirmed);
    }

    #[tokio::test(start_paused = true)]
    async fn install_admission_rejects_the_exact_deadline() {
        let until_deadline = std::time::Duration::from_secs(1);
        let gate = CommitGate::new(Instant::now() + until_deadline);
        gate.check().unwrap();

        tokio::time::advance(until_deadline).await;

        assert_eq!(Instant::now(), gate.deadline);
        assert_eq!(
            gate.begin_install().unwrap_err().kind(),
            io::ErrorKind::TimedOut
        );
        assert!(!gate.stop());
    }

    #[rstest::rstest]
    #[case::first_read(0, "readback")]
    #[case::eof_probe(1, "publish")]
    fn stopping_during_a_staged_read_prevents_installation(
        #[case] previous_reads: usize,
        #[case] failure_phase: &str,
    ) {
        let temporary = tempfile::tempdir().unwrap();
        let mut archive = archive_in(temporary.path());
        let path = archive.destination.path().to_owned();
        let stage = archive.staging_path().to_owned();
        archive.feed(include_bytes!(
            "../../tests/golden/events/schema-v10-current.jsonl"
        ));
        archive.mark_summary();
        let gate = Arc::new(CommitGate::new(
            Instant::now() + std::time::Duration::from_secs(10),
        ));
        let stop = Arc::clone(&gate);
        let pending_stage = stage.join(STAGED_FILE);
        let destination = path.clone();
        // The small archive uses one data read and one EOF probe. Stop after
        // admission of the chosen read, so that read may still return normally.
        let hook =
            crate::io_faults::arm_action("report.archive.readback", previous_reads, move || {
                assert!(!stop.stop());
                assert!(pending_stage.is_file());
                assert!(!destination.exists());
                Ok(())
            });

        let receipt = archive.finish(&gate);

        assert!(hook.triggered());
        let error = receipt.save.unwrap_err();
        assert_eq!(error.phase, failure_phase);
        assert!(error.is_timeout());
        assert!(!gate.stop());
        assert!(receipt.cleanup.is_ok());
        assert!(!stage.exists());
        assert!(!path.exists());
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[rstest::rstest]
    #[case::not_implemented(rustix::io::Errno::NOSYS)]
    #[case::invalid_argument(rustix::io::Errno::INVAL)]
    #[case::not_supported(rustix::io::Errno::OPNOTSUPP)]
    fn stopping_after_rename_admission_prevents_link_fallback(#[case] errno: rustix::io::Errno) {
        let temporary = tempfile::tempdir().unwrap();
        let mut archive = archive_in(temporary.path());
        let path = archive.destination.path().to_owned();
        let stage = archive.staging_path().to_owned();
        archive.feed(include_bytes!(
            "../../tests/golden/events/schema-v10-current.jsonl"
        ));
        archive.mark_summary();
        let gate = Arc::new(CommitGate::new(
            Instant::now() + std::time::Duration::from_secs(10),
        ));
        let stop = Arc::clone(&gate);
        let pending_stage = stage.join(STAGED_FILE);
        let destination = path.clone();
        let hook = crate::io_faults::arm_action("report.archive.rename", 0, move || {
            assert!(
                stop.stop(),
                "rename admission must be visible to the waiter"
            );
            assert!(pending_stage.is_file());
            assert!(!destination.exists());
            Err(errno.into())
        });

        let receipt = archive.finish(&gate);

        assert!(hook.triggered());
        let error = receipt.save.unwrap_err();
        assert_eq!(error.phase, "publish");
        assert!(error.is_timeout());
        assert!(!gate.stop(), "the rejected rename must clear admission");
        assert!(receipt.cleanup.is_ok());
        assert!(!stage.exists());
        assert!(!path.exists());
    }

    #[test]
    fn a_finished_frame_with_invalid_jsonl_never_reaches_the_final_name() {
        // Arrange.
        let temporary = tempfile::tempdir().unwrap();
        let mut archive = archive_in(temporary.path());
        let path = archive.destination.path().to_owned();
        let stage = archive.staging_path().to_owned();
        archive.feed(b"{}\n");
        archive.mark_summary();
        let gate = Arc::new(CommitGate::new(
            Instant::now() + std::time::Duration::from_secs(10),
        ));

        // Act.
        let receipt = archive.finish(&gate);

        // Assert.
        assert_eq!(receipt.save.unwrap_err().phase, "readback");
        assert!(receipt.cleanup.is_ok());
        assert!(!path.exists());
        assert!(!stage.exists());
    }

    #[rstest::rstest]
    #[case::one_byte_below_owned_limit(false)]
    #[case::at_owned_limit(true)]
    fn frame_footer_must_fit_the_remaining_owned_capacity(#[case] reaches_limit: bool) {
        use crate::workspace::WorkspaceError;

        let jsonl = include_bytes!("../../tests/golden/events/schema-v10-current.jsonl");
        let flushed_archive = |directory: &Path| {
            let mut archive = archive_in(directory);
            archive.feed(jsonl);
            archive.mark_summary();
            archive.encoder.as_mut().unwrap().flush().unwrap();
            archive
        };
        let gate = || {
            Arc::new(CommitGate::new(
                Instant::now() + std::time::Duration::from_secs(10),
            ))
        };

        // Measure the complete frame with the same encoder and flush schedule.
        let reference = tempfile::tempdir().unwrap();
        let archive = flushed_archive(reference.path());
        let reference_file = archive.destination.path().to_owned();
        let receipt = archive.finish(&gate());
        receipt.save.unwrap();
        receipt.cleanup.unwrap();
        let complete_size = std::fs::metadata(reference_file).unwrap().len();

        let temporary = tempfile::tempdir().unwrap();
        let archive = flushed_archive(temporary.path());
        let output = archive.destination.path().to_owned();
        let stage = archive.staging_path().to_owned();
        let staged_size = std::fs::metadata(stage.join(STAGED_FILE)).unwrap().len();
        assert!(staged_size > 0 && staged_size < complete_size);
        let budget = Arc::clone(&archive.budget);
        let probe_path = Utf8PathBuf::from_path_buf(temporary.path().join("other-output")).unwrap();
        let probe_file = File::create_new(&probe_path).unwrap();
        let competing_bytes = TEST_OWNED_LIMIT - complete_size - u64::from(!reaches_limit);
        let _pending = budget
            .reserve(&probe_path, competing_bytes, &probe_file, false)
            .unwrap();
        let readback = reaches_limit.then(|| crate::io_faults::arm("report.archive.readback"));

        let receipt = archive.finish(&gate());

        receipt.cleanup.unwrap();
        assert!(!stage.exists());
        if let Some(readback) = readback {
            let error = receipt.save.unwrap_err();
            assert_eq!(error.phase, "close frame");
            let cause = error
                .source
                .get_ref()
                .and_then(|source| source.downcast_ref::<WorkspaceError>());
            assert!(matches!(
                cause,
                Some(WorkspaceError::OwnedWorkspaceLimit {
                    planned: TEST_OWNED_LIMIT,
                    limit: TEST_OWNED_LIMIT
                })
            ));
            assert!(!readback.triggered());
            assert!(!output.exists());
        } else {
            receipt.save.unwrap();
            assert_eq!(std::fs::metadata(&output).unwrap().len(), complete_size);
            assert_eq!(crate::test_report::read_saved(&output), jsonl);
        }
        let remaining = TEST_OWNED_LIMIT - competing_bytes - 1;
        drop(
            budget
                .reserve(&probe_path, remaining, &probe_file, false)
                .unwrap(),
        );
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[rstest::rstest]
    #[case::after_hard_link(true)]
    #[case::after_destination_collision(false)]
    fn failed_stage_unlink_keeps_only_unpublished_bytes_charged(#[case] published: bool) {
        use crate::workspace::WorkspaceError;
        use std::os::unix::fs::MetadataExt;

        let temporary = tempfile::tempdir().unwrap();
        let mut archive = archive_in(temporary.path());
        let output = archive.destination.path().to_owned();
        let staged = archive.staging_path().join(STAGED_FILE);
        let jsonl = include_bytes!("../../tests/golden/events/schema-v10-current.jsonl");
        archive.feed(jsonl);
        archive.mark_summary();
        let gate = Arc::new(CommitGate::new(
            Instant::now() + std::time::Duration::from_secs(10),
        ));
        if published {
            let no_exclusive_rename =
                crate::io_faults::arm_action("report.archive.rename", 0, || {
                    Err(rustix::io::Errno::NOSYS.into())
                });
            archive.install(&gate).unwrap();
            assert!(no_exclusive_rename.triggered());
            assert_eq!(
                std::fs::metadata(&staged).unwrap().ino(),
                std::fs::metadata(&output).unwrap().ino()
            );
        } else {
            std::fs::write(&output, b"competing report").unwrap();
            let error = archive.install(&gate).unwrap_err();
            assert_eq!(error.phase, "publish");
            assert_eq!(error.source.kind(), io::ErrorKind::AlreadyExists);
        }

        let staged_size = std::fs::metadata(&staged).unwrap().len();
        let probe_path = Utf8PathBuf::from_path_buf(temporary.path().join("probe")).unwrap();
        let probe_file = File::create_new(&probe_path).unwrap();
        let budget = Arc::clone(&archive.budget);
        let probe_write = || budget.reserve(&probe_path, TEST_OWNED_LIMIT - 1, &probe_file, false);
        let stage = archive.encoder.as_mut().unwrap().get_mut();
        let unlink = crate::io_faults::arm("report.archive.unlink_stage");

        let cleanup = stage.discard();

        assert!(unlink.triggered());
        assert!(cleanup.is_err());
        assert!(staged.is_file());
        if published {
            drop(probe_write().unwrap());
            assert_eq!(crate::test_report::read_saved(&output), jsonl);
        } else {
            let WorkspaceError::OwnedWorkspaceLimit { planned, limit } = probe_write().unwrap_err()
            else {
                panic!("failed cleanup must retain the staged charge");
            };
            assert_eq!(limit, TEST_OWNED_LIMIT);
            assert_eq!(planned, TEST_OWNED_LIMIT - 1 + staged_size);
            assert_eq!(std::fs::read(&output).unwrap(), b"competing report");
        }

        stage.discard().unwrap();
        assert!(!staged.exists());
        drop(probe_write().unwrap());
        assert!(output.is_file());
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn failed_directory_removal_consumes_the_handle_before_drop() {
        let temporary = tempfile::tempdir().unwrap();
        let mut archive = archive_in(temporary.path());
        let directory = archive.staging_path().to_owned();
        archive.feed(include_bytes!(
            "../../tests/golden/events/schema-v10-current.jsonl"
        ));
        let marker = directory.join("other");
        std::fs::write(&marker, b"keep").unwrap();
        let stage = archive.encoder.as_mut().unwrap().get_mut();
        let error = stage.discard().unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::DirectoryNotEmpty);
        assert!(!directory.join(STAGED_FILE).try_exists().unwrap());
        assert_eq!(archive.budget.external_staged_for_test(), 0);
        // A second attempt could now remove the empty directory.
        std::fs::remove_file(marker).unwrap();
        drop(archive);
        assert!(directory.is_dir());
    }

    #[rstest::rstest]
    #[case::matching_output(b'\n', true)]
    #[case::same_length_whitespace_change(b' ', false)]
    fn readback_requires_exact_stdout_bytes(#[case] staged_byte: u8, #[case] should_save: bool) {
        let temporary = tempfile::tempdir().unwrap();
        let mut archive = archive_in(temporary.path());
        let path = archive.destination.path().to_owned();
        let stage = archive.staging_path().to_owned();
        let jsonl = include_bytes!("../../tests/golden/events/schema-v10-current.jsonl");
        archive.feed(jsonl);
        // Schedule the final emitted byte and the corresponding encoder write independently.
        archive.emitted.update(b"\n");
        archive.bytes += 1;
        archive
            .encoder
            .as_mut()
            .unwrap()
            .write_all(&[staged_byte])
            .unwrap();
        archive.mark_summary();
        let gate = Arc::new(CommitGate::new(
            Instant::now() + std::time::Duration::from_secs(10),
        ));

        let receipt = archive.finish(&gate);

        assert!(receipt.cleanup.is_ok());
        assert!(!stage.exists());
        if should_save {
            receipt.save.unwrap();
            assert_eq!(
                crate::test_report::read_saved(&path),
                [jsonl.as_slice(), b"\n"].concat()
            );
        } else {
            let error = receipt.save.unwrap_err();
            assert_eq!(error.phase, "readback");
            assert_eq!(
                error.source.to_string(),
                "decoded report differs from stdout"
            );
            assert!(!path.exists());
        }
    }
}
