//! Artifact names stay relative to an owned directory even if its public path is
//! renamed or replaced. Callers own disk admission before these writes.
use crate::workspace::MeterReading;
use cap_fs_ext::DirExt;
use cap_std::fs::{Dir, OpenOptions};
use hoimin_core::{DiskDecision, DiskObservation, DiskPolicy, RunLimits};
use std::{io::Write, path::Path, sync::Arc};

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
}
impl Artifacts {
    pub fn create(path: &Path) -> std::io::Result<Self> {
        let parent = Dir::open_ambient_dir(
            path.parent()
                .ok_or_else(|| std::io::Error::other("missing output parent"))?,
            cap_std::ambient_authority(),
        )?;
        let name = path
            .file_name()
            .ok_or_else(|| std::io::Error::other("missing output name"))?;
        parent.create_dir(name)?;
        Ok(Self {
            directory: Arc::new(parent.open_dir_nofollow(name)?),
        })
    }
    pub fn capability(
        &self,
        path: camino::Utf8PathBuf,
    ) -> std::io::Result<crate::workspace::RootCapability> {
        crate::workspace::RootCapability::from_dir(&self.directory, path)
    }
    fn with_new_file(
        &self,
        name: &str,
        write: impl FnOnce(&mut cap_std::fs::File) -> std::io::Result<()>,
    ) -> std::io::Result<()> {
        let mut file = self
            .directory
            .open_with(name, OpenOptions::new().write(true).create_new(true))?;
        let result = write(&mut file).and_then(|()| file.sync_all());
        drop(file);
        if result.is_err() {
            let _ = self.directory.remove_file(name);
        }
        result
    }
    pub fn write(&self, name: &str, bytes: &[u8]) -> std::io::Result<()> {
        self.with_new_file(name, |file| file.write_all(bytes))
    }
    pub fn copy(&self, name: &str, source: &Path, expected: u64) -> std::io::Result<()> {
        let mut source = crate::artifacts::open_regular_file(source)?
            .ok_or_else(|| std::io::Error::other("execution output is not a regular file"))?;
        if source.metadata()?.len() != expected {
            return Err(std::io::Error::other("execution output length changed"));
        }
        #[cfg(test)]
        crate::io_faults::check("reduce.artifact.before_copy")?;
        // Use the size admitted by the runner as the transfer's byte budget.
        let mut source = crate::finite_file::SnapshotReader::borrowed(&mut source, expected);
        self.with_new_file(name, |target| {
            std::io::copy(&mut source, target).map(|_| ())
        })
    }
    pub fn remove(&self, name: &str) -> std::io::Result<()> {
        self.directory.remove_file(name)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::quint_itf::{number, states};
    use crate::workspace::FilesystemKey;
    use std::time::Duration;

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
        let result = artifacts.with_new_file("proposal.diff", |file| {
            file.write_all(b"partial")?;
            Err(std::io::Error::other("injected write failure"))
        });
        // Assert
        assert!(result.is_err());
        assert!(!path.join("proposal.diff").exists());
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
}
