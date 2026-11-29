use std::{fs, io, path::Path};

use super::{CgroupPopulationError, ResourceError, cleanup_error, control_file};

pub(super) fn is_owned_directory(
    root: &Path,
    path: &Path,
    check_budget: &impl Fn(&Path) -> Result<(), ResourceError>,
    read_type: impl FnOnce() -> io::Result<fs::FileType>,
) -> Result<bool, ResourceError> {
    check_budget(path)?;
    let file_type = control_file::finish_optional_read(
        read_type().map_err(|error| cleanup_error(path, error).into()),
        || check_budget(path),
        || match fs::symlink_metadata(path) {
            Ok(_) => Ok(true),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
            Err(error) => Err(cleanup_error(path, error)),
        },
    )
    .map_err(CgroupPopulationError::into_resource_error)?;
    let Some(file_type) = file_type else {
        return Ok(false);
    };
    if file_type.is_symlink() {
        return Err(cleanup_error(
            path,
            io::Error::other("symlink inside owned cgroup subtree"),
        ));
    }
    if !file_type.is_dir() {
        return Ok(false);
    }
    if !path.starts_with(root) {
        return Err(cleanup_error(
            path,
            io::Error::other("cgroup traversal escaped owned subtree"),
        ));
    }
    Ok(true)
}

#[cfg(test)]
mod tests {
    use std::{cell::Cell, fs, io, os::unix::fs::symlink};

    use crate::quint_itf::{number, states};

    use super::{ResourceError, cleanup_error, is_owned_directory};

    #[rstest::rstest]
    #[case::directory(include_str!("../../../../../formal/quint/traces/cgroup_directory_entry_directoryStep_0.itf.json"))]
    #[case::other(include_str!("../../../../../formal/quint/traces/cgroup_directory_entry_otherStep_0.itf.json"))]
    #[case::symlink(include_str!("../../../../../formal/quint/traces/cgroup_directory_entry_symlinkStep_0.itf.json"))]
    #[case::absent(include_str!("../../../../../formal/quint/traces/cgroup_directory_entry_absentStep_0.itf.json"))]
    #[case::present(include_str!("../../../../../formal/quint/traces/cgroup_directory_entry_presentStep_0.itf.json"))]
    #[case::failed_probe(include_str!("../../../../../formal/quint/traces/cgroup_directory_entry_probeFailedStep_0.itf.json"))]
    #[case::before_type(include_str!("../../../../../formal/quint/traces/cgroup_directory_entry_beforeTypeStep_0.itf.json"))]
    #[case::before_probe(include_str!("../../../../../formal/quint/traces/cgroup_directory_entry_beforeProbeStep_0.itf.json"))]
    fn cgroup_directory_entry_matches_quint(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let budget = number(&expected["budget"]);
        let fixture = tempfile::tempdir().unwrap();
        let root = fixture.path();
        let entry = expected["entry"]["tag"].as_str().unwrap();
        let probe = expected["probe"]["tag"].as_str().unwrap();
        let path = if probe == "ProbeError" {
            let file = root.join("file");
            fs::write(&file, b"").unwrap();
            file.join("child")
        } else {
            root.join("child")
        };
        match entry {
            "Directory" => fs::create_dir(&path).unwrap(),
            "Other" => fs::write(&path, b"").unwrap(),
            "Symlink" | "Missing" if probe == "Exists" => {
                symlink(root.join("absent-target"), &path).unwrap();
            }
            _ => (),
        }

        let checks = Cell::new(0);
        let mut classified = false;
        let result = is_owned_directory(
            root,
            &path,
            &|candidate| {
                assert_eq!(candidate, path);
                let used = checks.replace(checks.get() + 1);
                if used >= budget {
                    return Err(cleanup_error(candidate, io::ErrorKind::TimedOut.into()));
                }
                Ok(())
            },
            || {
                classified = true;
                if entry == "Missing" {
                    return Err(io::ErrorKind::NotFound.into());
                }
                fs::symlink_metadata(&path).map(|metadata| metadata.file_type())
            },
        );
        let outcome = match result {
            Ok(true) => "Visit",
            Ok(false) => "Skip",
            Err(ResourceError::CgroupCleanup {
                path: failed,
                source,
            }) => {
                assert_eq!(failed, path);
                match source.kind() {
                    io::ErrorKind::TimedOut => "TimedOut",
                    io::ErrorKind::NotFound => "TypeFailure",
                    _ if source.raw_os_error() == Some(libc::ENOTDIR) => "ProbeFailure",
                    _ if source.to_string() == "symlink inside owned cgroup subtree" => "Reject",
                    _ => panic!("unexpected directory error: {source:?}"),
                }
            }
            other => panic!("unexpected entry classification: {other:?}"),
        };
        assert_eq!(outcome, expected["outcome"]["tag"]);
        assert_eq!(classified, expected["classified"] == true);
        assert_eq!(
            checks.get(),
            u64::from(classified)
                + u64::from(expected["probed"] == true)
                + u64::from(outcome == "TimedOut")
        );
    }
}
