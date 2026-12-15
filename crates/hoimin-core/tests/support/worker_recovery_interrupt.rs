//! Interleave stops and replies before cleanup. Keep the actual ancestor
//! failures so that shared states cannot supply a diagnostic's payload.
use super::{
    Coverage, Graph, Input, Reason, Recovery, Request, Stage, Witness, diagnostic, success,
};
#[path = "worker_recovery_admission.rs"]
mod admission;
use crate::model::stop_event;
pub(crate) use admission::AdmissionCoverage;
pub(crate) use admission::replay as replay_admission;
use hoimin_core::*;
use serde::Deserialize;
use std::collections::HashSet;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Table {
    ordinary: Vec<usize>,
    delivery: usize,
    nodes: Vec<Node>,
    peaks: Vec<Peak>,
    delivery_peak: Peak,
    admission: Vec<usize>,
    admission_peak: Peak,
    refusals: [admission::Refusal; 2],
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Node {
    stage: Pending,
    exit: i32,
    disk: bool,
    broken: bool,
    edges: Vec<(Event, usize, usize, bool)>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Pending {
    Drain(usize, bool),
    Notice(Reason),
    Verify,
    DiskDrain,
    DiskFinal,
    Cleanup,
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
enum Event {
    Ack,
    Fail,
    Delivery,
    Cancel,
    Deadline,
    Disk,
}

#[derive(Debug, Default, PartialEq)]
pub(crate) struct InterruptCoverage {
    pub states: usize,
    pub replies: usize,
    pub retired: usize,
    pub retained: usize,
    pub restored: usize,
    pub cleanup: usize,
    pub tail: usize,
    pub peaks: usize,
}

#[derive(Clone)]
struct Trace<'a> {
    admission: Option<&'a admission::Refusal>,
    witness: Witness,
    saved: Option<(Reason, EffectFailure)>,
    first_disk: Option<u64>,
    disk_events: u64,
}

impl Trace<'_> {
    fn check(&self, node: &Node, path: &Recovery, outputs: usize) {
        let w = &self.witness;
        let m = &w.machine;
        assert_eq!(node.broken, w.broken);
        if let Some(refusal) = self.admission {
            assert!(node.disk);
            assert!(!matches!(
                node.stage,
                Pending::DiskDrain | Pending::DiskFinal
            ));
            refusal.check_primary(&m.state);
        } else {
            assert_eq!(node.disk, self.first_disk.is_some());
            assert_eq!(
                m.state.disk_summary().stop.as_ref().map(|s| (
                    &*s.code,
                    s.owned_bytes,
                    s.available_bytes
                )),
                self.first_disk
                    .map(|n| (FILESYSTEM_RESERVE_REACHED, Some(4096), Some(n)))
            );
        }
        m.check_recovery_counts(path.replies[w.cursor].1, node.exit);
        assert_eq!(m.pending.len(), 1);
        let effect = m.pending.values().next().unwrap();
        assert!(m.state.is_effect_pending(effect.id()));
        match &node.stage {
            Pending::Drain(n, r) => w.check(&Stage::Drain(*n, *r), path, outputs, node.exit),
            Pending::Notice(reason) => {
                assert_eq!(m.state.phase(), RunPhase::Finalize);
                let (kind, failure) = match (&self.saved, reason) {
                    (Some((kind, failure)), Reason::Original | Reason::Replacement) => {
                        (kind, failure)
                    }
                    _ => (&w.reason, &w.cause),
                };
                assert_eq!(kind, reason);
                diagnostic(effect, failure);
            }
            Pending::Verify => {
                assert_eq!(m.state.phase(), RunPhase::Finalize);
                assert_eq!(m.request(effect), Request::Verify);
            }
            Pending::DiskDrain | Pending::DiskFinal => {
                assert_eq!(
                    m.state.phase(),
                    if matches!(node.stage, Pending::DiskDrain) {
                        RunPhase::Mutants
                    } else {
                        RunPhase::Finalize
                    }
                );
                let n = self.first_disk.unwrap();
                diagnostic(
                    effect,
                    &EffectFailure::Other {
                        code: FILESYSTEM_RESERVE_REACHED.into(),
                        message: format!(
                            "disk policy stopped execution; owned bytes: 4096; available bytes: {n}"
                        ),
                    },
                );
            }
            Pending::Cleanup => w.check(&Stage::Cleanup(node.broken), path, outputs, node.exit),
        }
    }

    fn stop(mut self, cause: u8, retain: bool, counts: &mut InterruptCoverage) -> Self {
        if cause == 2 {
            self.disk_events += 1;
            self.first_disk.get_or_insert(self.disk_events);
        }
        let event = stop_event(cause, self.disk_events);
        let mut m = self.witness.machine;
        let id = *m.pending.keys().next().unwrap();
        let old = if retain { None } else { m.pending.remove(&id) };
        self.witness.machine = m.send(event);
        let state = &self.witness.machine.state;
        if let Some(old) = old {
            counts.retired += 1;
            assert!(state.is_effect_retired(id));
            assert!(!state.is_effect_pending(id));
            let callback = success(&old, MutationStatus::Killed);
            assert_eq!(
                transition(state.clone(), callback).unwrap_err(),
                MachineError::RetiredEffect(id)
            );
        } else {
            counts.retained += 1;
            assert!(state.is_effect_pending(id));
            assert!(!state.is_effect_retired(id));
        }
        self
    }

    fn advance(
        mut self,
        graph: &Graph,
        event: Event,
        advance: usize,
        retain: bool,
        counts: &mut InterruptCoverage,
    ) -> Self {
        let reply = match event {
            Event::Ack => Some(Input::Ack),
            Event::Fail => Some(Input::Fail),
            Event::Delivery => Some(Input::Delivery),
            Event::Cancel | Event::Deadline | Event::Disk => None,
        };
        if let Some(input) = reply {
            counts.replies += 1;
            assert!(!retain);
            let m = &self.witness.machine;
            if input == Input::Delivery
                && m.state.phase() == RunPhase::Mutants
                && m.request(m.pending.values().next().unwrap()) != Request::Diagnostic
            {
                self.saved = Some((self.witness.reason.clone(), self.witness.cause.clone()));
            }
            self.witness = self
                .witness
                .reply(graph, input, advance, &mut Coverage::default());
        } else {
            assert_eq!(advance, 0);
            let cause = match event {
                Event::Cancel => 0,
                Event::Deadline => 1,
                Event::Disk => 2,
                _ => unreachable!(),
            };
            return self.stop(cause, retain, counts);
        }
        self
    }
}

// Continue the same Rust machine across the boundary using the existing
// cleanup graph, with the exit status inherited from the interrupt graph.
fn finish(
    graph: &Graph,
    path: &Recovery,
    outputs: usize,
    node: &Node,
    mut w: Witness,
    counts: &mut InterruptCoverage,
) {
    let nodes = &graph.control.nodes;
    let mut at = nodes
        .iter()
        .position(|n| matches!(n.stage, Stage::Cleanup(b) if b == node.broken))
        .unwrap();
    counts.cleanup += 1;
    for _ in 0..=4 {
        let current = &nodes[at];
        w.check(&current.stage, path, outputs, node.exit);
        if matches!(current.stage, Stage::Done) {
            return;
        }
        let &(input, target, advance) = current
            .edges
            .iter()
            .find(|edge| edge.0 == Input::Ack)
            .unwrap();
        w = w.reply(graph, input, advance, &mut Coverage::default());
        counts.tail += 1;
        at = target;
    }
    panic!("cleanup failed to terminate");
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Peak {
    before: Vec<Event>,
    after: Vec<Input>,
    expected: usize,
}

impl Peak {
    // Follow the constructive bound witness as one uninterrupted Rust
    // history, including repeated visits to the same abstract state.
    fn replay(&self, graph: &Graph, path: &Recovery, outputs: usize, mut trace: Trace<'_>) {
        let table = &graph.control.interrupt;
        let mut at = if trace.admission.is_some() {
            table.admission[outputs]
        } else if trace.witness.broken {
            table.delivery
        } else {
            table.ordinary[outputs]
        };
        let mut early = InterruptCoverage::default();
        for &event in &self.before {
            let node = &table.nodes[at];
            trace.check(node, path, outputs);
            let &(_, target, advance, retain) =
                node.edges.iter().find(|edge| edge.0 == event).unwrap();
            trace = trace.advance(graph, event, advance, retain, &mut early);
            at = target;
        }
        let boundary = &table.nodes[at];
        trace.check(boundary, path, outputs);
        assert!(matches!(boundary.stage, Pending::Cleanup));
        let nodes = &graph.control.nodes;
        let mut at = nodes
            .iter()
            .position(|n| matches!(n.stage, Stage::Cleanup(b) if b == boundary.broken))
            .unwrap();
        let mut w = trace.witness;
        let mut late = Coverage::default();
        for &input in &self.after {
            let &(_, target, advance) =
                nodes[at].edges.iter().find(|edge| edge.0 == input).unwrap();
            w = w.reply(graph, input, advance, &mut late);
            w.check(&nodes[target].stage, path, outputs, boundary.exit);
            at = target;
        }
        assert!(matches!(nodes[at].stage, Stage::Done));
        assert_eq!(early.replies + late.replies, self.expected);
    }
}

pub(super) fn replay(
    graph: &Graph,
    start: &Witness,
    path: &Recovery,
    outputs: usize,
    delivery: bool,
    counts: &mut InterruptCoverage,
) {
    let table = &graph.control.interrupt;
    let root = if delivery {
        table.delivery
    } else {
        table.ordinary[outputs]
    };
    let trace = Trace {
        admission: None,
        witness: start.clone(),
        saved: None,
        first_disk: None,
        disk_events: 0,
    };
    if delivery {
        table
            .delivery_peak
            .replay(graph, path, outputs, trace.clone());
        counts.peaks += 1;
    } else if outputs == 2 * graph.jobs.min(graph.outcomes.len()) {
        for peak in &table.peaks {
            peak.replay(graph, path, outputs, trace.clone());
            counts.peaks += 1;
        }
    }
    explore(graph, path, outputs, root, trace, counts);
}

fn explore(
    graph: &Graph,
    path: &Recovery,
    outputs: usize,
    root: usize,
    trace: Trace<'_>,
    counts: &mut InterruptCoverage,
) {
    let table = &graph.control.interrupt;
    let mut work = vec![(root, trace)];
    let mut seen = HashSet::new();
    while let Some((at, trace)) = work.pop() {
        let node = &table.nodes[at];
        trace.check(node, path, outputs);
        if !seen.insert((at, trace.witness.cursor)) {
            continue;
        }
        counts.states += 1;
        if matches!(node.stage, Pending::Cleanup) {
            assert_eq!(node.edges.len(), 0);
            finish(graph, path, outputs, node, trace.witness, counts);
            continue;
        }
        assert!(node.edges.iter().any(|(e, ..)| matches!(e, Event::Ack)));
        for &(event, target, advance, retain) in &node.edges {
            let next = trace.clone().advance(graph, event, advance, retain, counts);
            if matches!(node.stage, Pending::DiskFinal)
                && matches!(table.nodes[target].stage, Pending::Notice(_))
            {
                counts.restored += 1;
                assert!(next.saved.is_some());
            }
            work.push((target, next));
        }
    }
}
