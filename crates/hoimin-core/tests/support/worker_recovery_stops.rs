//! Stop schedules start at one representative of each final stage per plan.
//! Measurement 1 is in a mixed batch and measurement 2 can arrive alone.
use super::{Coverage, Graph, Recovery, Stage, Witness};
use hoimin_core::*;
use serde::Deserialize;
use std::time::Duration;

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Signal {
    Cancel,
    Deadline,
    Disk(Vec<u8>),
}

fn observation(id: u8) -> DiskObservation {
    DiskObservation {
        owned_bytes: 4096 + u64::from(id),
        available_bytes: 1024 - u64::from(id),
        measured_in: Duration::from_millis(u64::from(id)),
    }
}

impl Signal {
    fn event(&self) -> RunEvent {
        let failure = match self {
            Self::Cancel => return RunEvent::CancellationRequested,
            Self::Deadline => return RunEvent::DeadlineReached,
            Self::Disk(ids) => match ids.as_slice() {
                [] => DiskFailure {
                    reason: DiskFailureReason::OwnedAdmissionRefused("no measurement".into()),
                    secondary: vec![],
                },
                [2] => DiskFailure {
                    reason: DiskFailureReason::FilesystemReserveReached(observation(2)),
                    secondary: vec![],
                },
                [1, 2] => DiskFailure {
                    reason: DiskFailureReason::MeasurementFailed("sampling failed".into()),
                    secondary: vec![
                        DiskSecondary::Observation {
                            reason: DiskStopReason::WorkspaceSizeExceeded,
                            value: observation(1),
                        },
                        DiskSecondary::Observation {
                            reason: DiskStopReason::FilesystemReserveReached,
                            value: observation(2),
                        },
                    ],
                },
                other => panic!("unknown observation batch {other:?}"),
            },
        };
        RunEvent::DiskStopRequested(DiskStopRequested { failure })
    }
}

fn check_observation(witness: &Witness, chosen: Option<u8>) {
    let report = &witness.machine.state.disk_summary().stop;
    let Some(id) = chosen else {
        assert!(report.is_none());
        return;
    };
    let actual = report.as_ref().unwrap();
    let value = observation(id);
    assert_eq!(actual.owned_bytes, Some(value.owned_bytes));
    assert_eq!(actual.available_bytes, Some(value.available_bytes));
    assert_eq!(actual.message, None);
    match id {
        1 => {
            assert_eq!(actual.code, WORKSPACE_SIZE_EXCEEDED);
            assert!(actual.secondary.starts_with(&[
                DiskSecondary::Error {
                    code: DISK_MEASUREMENT_FAILED.into(),
                    message: "sampling failed".into()
                },
                DiskSecondary::Observation {
                    reason: DiskStopReason::FilesystemReserveReached,
                    value: observation(2)
                }
            ]));
        }
        2 => assert_eq!(actual.code, FILESYSTEM_RESERVE_REACHED),
        _ => panic!("unexpected observation {id}"),
    }
}

pub(super) fn replay(
    graph: &Graph,
    witness: &Witness,
    path: &Recovery,
    index: usize,
    outputs: usize,
    coverage: &mut Coverage,
) {
    let nodes = &graph.control.nodes;
    let node = &nodes[index];
    let mut tail = Coverage::default();
    for schedule in &node.stops {
        let mut stopped = witness.clone();
        let mut chosen = None;
        for (signal, expected) in schedule {
            coverage.stops += 1;
            stopped.machine = stopped.machine.send(signal.event());
            stopped.check(&node.stage, path, outputs, 2);
            check_observation(&stopped, *expected);
            chosen = *expected;
        }
        // Strict stage descent from cleanup makes this suffix finite.
        let mut work = vec![(index, stopped)];
        while let Some((at, current)) = work.pop() {
            let source = &nodes[at];
            assert!(!matches!(
                source.stage,
                Stage::Drain(..) | Stage::Diagnostic(_)
            ));
            for &(input, target, advance) in &source.edges {
                let next = current.clone().reply(graph, input, advance, &mut tail);
                next.check(&nodes[target].stage, path, outputs, 2);
                check_observation(&next, chosen);
                work.push((target, next));
            }
        }
    }
    coverage.stop_replies += tail.replies;
}
