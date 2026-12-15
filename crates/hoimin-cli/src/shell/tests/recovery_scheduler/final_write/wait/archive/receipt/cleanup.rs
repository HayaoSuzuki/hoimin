//! Hold archive cleanup at an unlink or the final directory removal.
use super::*;
use std::io;

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
#[allow(clippy::struct_excessive_bools)] // Observations from different points in the worker.
pub(super) struct Expected {
    pub(super) failed: bool,
    pub(super) charged_at_pause: bool,
    pub(super) named: bool,
    pub(super) charged: bool,
    pub(super) directory: Option<Directory>,
}

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Directory {
    pub(super) retained: bool,
    pub(super) error: Outcome,
    pub(super) named_at_pause: bool,
}

#[derive(Debug, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Outcome {
    Ok,
    File,
    Directory,
}

impl Outcome {
    pub(super) fn observed(result: &io::Result<()>) -> Self {
        match result {
            Ok(()) => Self::Ok,
            Err(error) if error.kind() == io::ErrorKind::DirectoryNotEmpty => Self::Directory,
            Err(error) => {
                assert_eq!(error.to_string(), UNLINK_ERROR);
                Self::File
            }
        }
    }
}

const UNLINK_ERROR: &str = "injected stage unlink failure";
const MARKER: &str = "unrelated";
const PAYLOAD: &[u8] = b"keep this file";

pub(super) fn check_directory(stage: &Path, blocked: bool) {
    let entries = std::fs::read_dir(stage)
        .unwrap()
        .map(|e| e.unwrap().file_name())
        .collect::<Vec<_>>();
    if blocked {
        assert_eq!(entries, [MARKER]);
        assert_eq!(std::fs::read(stage.join(MARKER)).unwrap(), PAYLOAD);
    } else {
        assert_eq!(entries, [] as [std::ffi::OsString; 0]);
    }
}

pub(super) fn prepare_directory(stage: &Path, blocked: bool) {
    check_directory(stage, false);
    if blocked {
        std::fs::write(stage.join(MARKER), PAYLOAD).unwrap();
    }
}

pub(super) fn unsupported() -> io::Result<()> {
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    return Err(rustix::io::Errno::NOSYS.into());
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    unreachable!("no exclusive rename fallback on this platform")
}

fn fail() -> io::Result<()> {
    Err(io::Error::other(UNLINK_ERROR))
}

pub(super) fn arm(
    point: Point,
    competitor: Option<PathBuf>,
    pause: impl FnOnce() -> io::Result<()> + 'static,
) -> crate::io_faults::Guard {
    const UNLINK: &str = "report.archive.unlink_stage";
    let occupied = competitor.is_some();
    let guard = crate::io_faults::arm_action("report.archive.rename", 0, move || {
        if let Some(path) = competitor {
            std::fs::write(path, COMPETING).unwrap();
        }
        if point == Point::DirectoryRename {
            Ok(())
        } else {
            unsupported()
        }
    });
    match point {
        Point::DirectoryRename | Point::DirectoryLink | Point::DirectoryRetry => {
            if point == Point::DirectoryRetry {
                guard.then_after(UNLINK, 0, fail);
            }
            if point != Point::DirectoryRename || occupied {
                guard.then_after(UNLINK, 0, || Ok(()));
            }
            guard.then_after("report.archive.remove_stage", 0, pause);
        }
        Point::Clean => guard.then_after(UNLINK, 0, pause),
        Point::Retry | Point::Retain => {
            guard.then_after(UNLINK, 0, move || {
                pause()?;
                fail()
            });
            guard.then_after(UNLINK, 0, move || {
                if point == Point::Retry {
                    Ok(())
                } else {
                    fail()
                }
            });
        }
        Point::DropRetry | Point::DropRetain => {
            guard.then_after(UNLINK, 0, fail);
            guard.then_after(UNLINK, 0, move || {
                pause()?;
                if point == Point::DropRetry {
                    Ok(())
                } else {
                    fail()
                }
            });
        }
        _ => unreachable!(),
    }
    guard
}

pub(super) fn check_links(path: &Path, stage: &Path, published: bool, named: bool) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt as _;
        let dest = path.symlink_metadata().unwrap();
        assert!(dest.is_file());
        assert_eq!(dest.nlink(), if published && named { 2 } else { 1 });
        if named {
            let src = stage.join("report.zst").symlink_metadata().unwrap();
            assert!(src.is_file());
            assert_eq!(
                (src.dev(), src.ino()) == (dest.dev(), dest.ino()),
                published
            );
            assert_eq!(src.nlink(), if published { 2 } else { 1 });
        }
    }
    #[cfg(not(unix))]
    let _ = (path, stage, published, named);
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
#[tokio::test(flavor = "current_thread")]
async fn cleanup_matches_lean() {
    // Each history starts and resumes a real CLI session. Keep one
    // cleanup history active at a time alongside the other shell tests.
    let corpus = include_str!(
        "../../../../../../../../../../formal/HoiminOracle/corpus/worker-cleanup.jsonl"
    );
    let plans = [
        (Point::Clean, None),
        (Point::Retry, None),
        (Point::Retain, None),
        (Point::DropRetry, None),
        (Point::DropRetain, None),
        (Point::DirectoryRename, Some(false)),
        (Point::DirectoryRename, Some(true)),
        (Point::DirectoryLink, Some(false)),
        (Point::DirectoryLink, Some(true)),
        (Point::DirectoryRetry, Some(false)),
        (Point::DirectoryRetry, Some(true)),
    ];
    let mut counts = [0; 11];
    for (index, line) in corpus.lines().enumerate() {
        let case: Schedule = serde_json::from_str(line).unwrap();
        let plan = plans
            .iter()
            .position(|p| *p == (case.point, case.directory_blocked))
            .unwrap();
        counts[plan] += 1;
        replay(case, &format!("worker-cleanup.jsonl:{}", index + 1)).await;
    }
    assert_eq!(counts, [32; 11]);
}
