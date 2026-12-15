//! Hold a real hard-link installation at the first or second unlink.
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
}

pub(super) fn unsupported() -> io::Result<()> {
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    return Err(rustix::io::Errno::NOSYS.into());
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    unreachable!("no exclusive rename fallback on this platform")
}

fn fail() -> io::Result<()> {
    Err(io::Error::other("injected stage unlink failure"))
}

pub(super) fn arm(
    point: Point,
    competitor: Option<PathBuf>,
    pause: impl FnOnce() -> io::Result<()> + 'static,
) -> crate::io_faults::Guard {
    const UNLINK: &str = "report.archive.unlink_stage";
    let guard = crate::io_faults::arm_action("report.archive.rename", 0, move || {
        if let Some(path) = competitor {
            std::fs::write(path, COMPETING).unwrap();
        }
        unsupported()
    });
    match point {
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
    let points = [
        Point::Clean,
        Point::Retry,
        Point::Retain,
        Point::DropRetry,
        Point::DropRetain,
    ];
    let mut counts = [0; 5];
    for (index, line) in corpus.lines().enumerate() {
        let case: Schedule = serde_json::from_str(line).unwrap();
        let plan = points.iter().position(|p| *p == case.point).unwrap();
        counts[plan] += 1;
        replay(case, &format!("worker-cleanup.jsonl:{}", index + 1)).await;
    }
    assert_eq!(counts, [32; 5]);
}
