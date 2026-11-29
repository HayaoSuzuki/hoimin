use std::fs;
use std::io::Write;
use std::num::NonZeroU64;
use std::sync::{Arc, mpsc};
use std::time::Duration;

use camino::Utf8Path;

use super::WorkerRoot;
use crate::quint_itf::{number, states};
use crate::workspace::{
    DiskMeter, DiskWriteBudget, RootCapability, SystemAvailableSpace, WorkspaceError,
};

#[rstest::rstest]
#[case(include_str!("../../../../../formal/quint/traces/shell_worker_write_capacity_bothFitStep_0.itf.json"))]
#[case(include_str!("../../../../../formal/quint/traces/shell_worker_write_capacity_pendingBlocksSecondStep_0.itf.json"))]
#[case(include_str!("../../../../../formal/quint/traces/shell_worker_write_capacity_firstRefusedStep_0.itf.json"))]
#[case(include_str!("../../../../../formal/quint/traces/shell_worker_write_capacity_partialWriteStep_0.itf.json"))]
fn quint_worker_payloads_hold_capacity_until_the_synchronous_write_returns(#[case] trace: &str) {
    let history = states(trace);
    let expected = &history.last().unwrap()["s"];
    let input = &expected["input"];
    let bytes = |field: &str| vec![b'x'; usize::try_from(number(&input[field])).unwrap()];
    let directory = tempfile::tempdir().unwrap();
    let path = Utf8Path::from_path(directory.path()).unwrap();
    fs::write(path.join("other"), bytes("other")).unwrap();
    fs::write(path.join("left"), bytes("leftOld")).unwrap();
    fs::write(path.join("right"), bytes("rightOld")).unwrap();
    let meter = || {
        DiskMeter::new(
            vec![RootCapability::open(path).unwrap()],
            SystemAvailableSpace,
        )
    };
    let budget = DiskWriteBudget::new(
        hoimin_core::DiskPolicy {
            max_owned_bytes: number(&expected["limit"]).try_into().unwrap(),
            min_free_bytes: NonZeroU64::MIN,
        },
        None,
        meter(),
    );
    let mut root = WorkerRoot::open(path.to_owned()).unwrap();
    root.set_shared_write_budget(Some(Arc::new(budget)));

    let left = Utf8Path::new("left");
    let right = Utf8Path::new("right");
    if expected["leftGranted"] == false {
        assert!(matches!(
            root.write(left, &bytes("leftNew")),
            Err(WorkspaceError::OwnedWorkspaceLimit { .. })
        ));
    } else {
        std::thread::scope(|scope| {
            let root = &root;
            let (entered, pending) = mpsc::channel();
            let (release, resume) = mpsc::channel();
            let amount = number(&input["leftNew"]);
            let written = bytes("leftWritten");
            let partial = written.len() as u64 != amount;
            let first = scope.spawn(move || {
                root.with_write_file(left, |file| {
                    root.with_admitted_payload(file, left, amount, |file| {
                        entered.send(()).unwrap();
                        resume.recv().unwrap();
                        file.write_all(&written).unwrap();
                        if partial {
                            return Err(WorkspaceError::io(
                                "left write",
                                left,
                                "injected short write",
                            ));
                        }
                        Ok(())
                    })
                })
            });
            pending.recv_timeout(Duration::from_secs(5)).unwrap();
            assert_eq!(fs::metadata(path.join(left)).unwrap().len(), 0);
            let second = root.write(right, &bytes("rightNew"));
            release.send(()).unwrap();
            let first = first.join().unwrap();
            if partial {
                assert!(matches!(
                    first,
                    Err(WorkspaceError::Io {
                        operation: "left write",
                        ..
                    })
                ));
            } else {
                first.unwrap();
            }
            if expected["rightGranted"] == true {
                second.unwrap();
            } else {
                assert!(matches!(
                    second,
                    Err(WorkspaceError::OwnedWorkspaceLimit { .. })
                ));
            }
        });
    }
    assert_eq!(
        fs::metadata(path.join(left)).unwrap().len(),
        number(&expected["leftLength"])
    );
    assert_eq!(
        fs::metadata(path.join(right)).unwrap().len(),
        number(&expected["rightLength"])
    );
    assert_eq!(
        meter().measure().unwrap().owned_bytes,
        number(&expected["visible"])
    );
}
