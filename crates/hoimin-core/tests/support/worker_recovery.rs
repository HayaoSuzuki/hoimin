//! Replay the Lean recovery control graph on top of a concrete active failure.
//! The graph chooses the next stage and how far to move in the original
//! candidate sequence. Keep payloads from the actual events for comparison.
#[path = "worker_recovery_interrupt.rs"]
mod interrupt;
pub(super) use interrupt::{AdmissionCoverage, InterruptCoverage, replay_admission};
#[path = "worker_recovery_stops.rs"]
mod stops;

use super::{Graph, Machine, Recovery, Request, success};
use hoimin_core::*;
use serde::Deserialize;
use std::collections::HashSet;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Control {
    ordinary: Vec<usize>,
    delivery: usize,
    nodes: Vec<Node>,
    interrupt: interrupt::Table,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Node {
    stage: Stage,
    edges: Vec<(Input, usize, usize)>,
    stops: Vec<Vec<(stops::Signal, Option<u8>)>>,
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
enum Input {
    Ack,
    Fail,
    Delivery,
    #[serde(skip)]
    Serialization,
    #[serde(skip)]
    State,
    Defer,
}

#[derive(Clone, Debug, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
enum Reason {
    Original,
    Replacement,
    Delivery,
    Verification,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Stage {
    Drain(usize, bool),
    Diagnostic(Reason),
    Cleanup(bool),
    CleanupDiagnostic(bool, DiskCleanupStatus),
    Report(DiskCleanupStatus),
    CloseSession,
    Done,
}

#[derive(Default, Debug, PartialEq)]
pub(super) struct Coverage {
    pub paths: usize,
    pub states: usize,
    pub replies: usize,
    pub failures: usize,
    pub retries: usize,
    pub stops: usize,
    pub stop_replies: usize,
    pub interrupts: InterruptCoverage,
    pub admissions: AdmissionCoverage,
}

#[derive(Default)]
pub(super) struct Seen {
    pub paths: HashSet<usize>,
    stages: HashSet<usize>,
}

#[derive(Clone)]
struct Witness {
    machine: Machine,
    cursor: usize,
    reason: Reason,
    cause: EffectFailure,
    broken: bool,
    cleanup: Option<EffectFailure>,
}

fn diagnostic(effect: &RunEffect, failure: &EffectFailure) {
    let RunEffect::EmitOutput(output) = effect else {
        panic!("missing output")
    };
    let OutputEvent::Diagnostic(d) = &output.event else {
        panic!("missing diagnostic")
    };
    assert_eq!(d.level, "error");
    assert_eq!(d.code, failure.code());
    assert_eq!(d.message, failure.message());
}

impl Witness {
    fn check(&self, stage: &Stage, path: &Recovery, outputs: usize, exit: i32) {
        let machine = &self.machine;
        let (candidate, counts) = &path.replies[self.cursor];
        machine.check_recovery_counts(*counts, exit);
        if matches!(stage, Stage::Done) {
            assert!(machine.pending.is_empty());
            assert_eq!(machine.state.phase(), RunPhase::Finished);
            return;
        }
        assert_eq!(machine.pending.len(), 1);
        let effect = machine.pending.values().next().unwrap();
        assert!(machine.state.is_effect_pending(effect.id()));
        let (request, phase) = match stage {
            Stage::Drain(n, reissued) => {
                assert_eq!(outputs - self.cursor, *n);
                assert_eq!(*reissued, self.reason == Reason::Replacement);
                (candidate, RunPhase::Mutants)
            }
            Stage::Diagnostic(reason) => {
                assert_eq!(reason, &self.reason);
                diagnostic(effect, &self.cause);
                (&Request::Diagnostic, RunPhase::Finalize)
            }
            Stage::Cleanup(broken) => {
                assert_eq!(*broken, self.broken);
                (&Request::Cleanup, RunPhase::Cleaning)
            }
            Stage::CleanupDiagnostic(broken, status) => {
                assert_eq!(*broken, self.broken);
                let failed = self.cleanup.as_ref().unwrap();
                assert_eq!(
                    *status == DiskCleanupStatus::Deferred,
                    failed.code() == WORKSPACE_CLEANUP_DEFERRED
                );
                diagnostic(effect, failed);
                (&Request::Diagnostic, RunPhase::Finalize)
            }
            Stage::Report(status) => {
                assert!(!self.broken);
                let RunEffect::EmitOutput(output) = effect else {
                    panic!("missing report")
                };
                let OutputEvent::RunFinished(summary) = &output.event else {
                    panic!("missing summary")
                };
                let [cleanup] = summary.disk.cleanup.as_slice() else {
                    panic!("expected one cleanup")
                };
                assert_eq!(&summary.disk, machine.state.disk_summary());
                assert_eq!(cleanup.root_id, "execution");
                assert_eq!(cleanup.owner, "hoimin");
                assert_eq!(cleanup.status, *status);
                assert_eq!(
                    cleanup.details,
                    self.cleanup
                        .iter()
                        .map(EffectFailure::message)
                        .collect::<Vec<_>>()
                );
                (&Request::Report, RunPhase::Finalize)
            }
            Stage::CloseSession => (&Request::Close, RunPhase::Finalize),
            Stage::Done => unreachable!(),
        };
        assert_eq!(&machine.request(effect), request);
        assert_eq!(machine.state.phase(), phase);
    }

    fn reply(
        mut self,
        graph: &Graph,
        input: Input,
        advance: usize,
        coverage: &mut Coverage,
    ) -> Self {
        let effect = self.machine.pending.values().next().unwrap();
        let request = self.machine.request(effect);
        coverage.replies += 1;
        self.cursor += advance;
        if input == Input::Ack {
            self.machine = self.machine.reply(graph, &request);
            return self;
        }
        coverage.failures += 1;
        let id = effect.id();
        let message = format!("secondary failure at {id:?}");
        let failure = match input {
            Input::Delivery | Input::Serialization | Input::State => {
                assert!(matches!(effect, RunEffect::EmitOutput(_)));
                self.broken = true;
                match input {
                    Input::Serialization => EffectFailure::ReportSerialization { message },
                    Input::State => EffectFailure::ReportState { message },
                    _ => EffectFailure::ReportIo {
                        operation: "write".into(),
                        message,
                    },
                }
            }
            Input::Defer => {
                assert_eq!(request, Request::Cleanup);
                EffectFailure::Other {
                    code: WORKSPACE_CLEANUP_DEFERRED.into(),
                    message,
                }
            }
            Input::Fail => EffectFailure::Other {
                code: "recovery.fixture".into(),
                message,
            },
            Input::Ack => unreachable!(),
        };
        match request {
            Request::Start(_) | Request::Finish(..) | Request::Reuse(..) => {
                self.reason = if self.broken {
                    Reason::Delivery
                } else {
                    coverage.retries += 1;
                    Reason::Replacement
                };
                self.cause = failure.clone();
            }
            Request::Verify => {
                self.reason = Reason::Verification;
                self.cause = failure.clone();
            }
            Request::Cleanup => self.cleanup = Some(failure.clone()),
            _ => {}
        }
        let late = success(effect, MutationStatus::Killed);
        self.machine.pending.clear();
        self.machine = self
            .machine
            .send(RunEvent::EffectFailed(EffectFailed { id, failure }));
        let state = &self.machine.state;
        assert!(!state.is_effect_pending(id));
        assert!(!state.is_effect_retired(id));
        assert_eq!(
            transition(state.clone(), late).unwrap_err(),
            MachineError::DuplicateEffect(id)
        );
        self
    }
}

// Expand each (mode, journal cursor) once per distinct recovery path.
// At joins, including the retry loop, follow acknowledgements all the
// way to termination so the incoming failure payload is still checked.
pub(super) fn replay(
    graph: &Graph,
    machine: &Machine,
    path: &Recovery,
    failed: &EffectFailed,
    delivery: bool,
    coverage: &mut Coverage,
    exercised: &mut Seen,
) {
    let outputs = path
        .replies
        .iter()
        .position(|(r, _)| *r == Request::Diagnostic)
        .unwrap();
    let table = &graph.control;
    let root = if delivery {
        table.delivery
    } else {
        table.ordinary[outputs]
    };
    let start = Witness {
        machine: machine.clone(),
        cursor: 0,
        broken: delivery,
        reason: if delivery {
            Reason::Delivery
        } else {
            Reason::Original
        },
        cause: failed.failure.clone(),
        cleanup: None,
    };
    interrupt::replay(
        graph,
        &start,
        path,
        outputs,
        delivery,
        &mut coverage.interrupts,
    );
    coverage.paths += 1;
    let mut seen = HashSet::new();
    let mut work = vec![(root, start)];
    while let Some((index, witness)) = work.pop() {
        let node = &table.nodes[index];
        witness.check(&node.stage, path, outputs, 2);
        if !node.stops.is_empty() && exercised.stages.insert(index) {
            stops::replay(graph, &witness, path, index, outputs, coverage);
        }
        let expand = seen.insert((index, witness.cursor));
        coverage.states += usize::from(expand);
        if matches!(node.stage, Stage::Done) {
            assert_eq!(node.edges, []);
            continue;
        }
        assert!(node.edges.iter().any(|edge| edge.0 == Input::Ack));
        for &(input, target, advance) in &node.edges {
            if expand && input == Input::Delivery {
                for kind in [Input::Serialization, Input::State] {
                    let next = witness.clone().reply(graph, kind, advance, coverage);
                    work.push((target, next));
                }
            }
            if expand || input == Input::Ack {
                let next = witness.clone().reply(graph, input, advance, coverage);
                work.push((target, next));
            }
        }
    }
}
