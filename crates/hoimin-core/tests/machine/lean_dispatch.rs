//! Follow every scan of up to four records, retaining the actual pending
//! requests through corrections and through each indexed handoff.
#[path = "lean_dispatch_drain.rs"]
mod drain;

use super::{
    complete_killed_candidate, fixture_candidate, ordered_selection,
    waiting_for_selection_with_jobs,
};
use hoimin_core::{
    AnalysisFinished, CandidateLoaded, CandidateReadTarget, CandidateSpoolRef, IntegrityCheckpoint,
    MachineError, MutationCandidate, RunEffect, RunEvent, RunPhase, RunSelection, RunState,
    VerificationSampling, VerificationSelection, transition,
};
use serde::Deserialize;
use std::collections::BTreeSet;

#[derive(Deserialize)]
struct Graph {
    ordered: bool,
    requested: Vec<u64>,
    priority: Vec<u64>,
    nodes: Vec<Node>,
}

#[derive(Deserialize)]
struct Node {
    phase: Phase,
    edges: Vec<Edge>,
    drains: Vec<drain::Scenario>,
}

#[derive(Deserialize, Debug)]
#[serde(tag = "kind", content = "id", rename_all = "camelCase")]
enum Phase {
    Scanning,
    Applying(u64),
    Fetching(u64),
    Finished,
}

#[derive(Deserialize, Debug)]
struct Edge {
    event: Event,
    result: Reply,
    dispatch: Option<u64>,
    target: usize,
}

#[derive(Deserialize, Debug, Copy, Clone)]
#[serde(tag = "kind", content = "id", rename_all = "camelCase")]
enum Event {
    Supply(u64),
    Eof,
    WrongWorker,
    Complete,
    Body(Option<u64>),
}

#[derive(Deserialize, Debug, Copy, Clone)]
#[serde(tag = "kind", content = "id", rename_all = "camelCase")]
enum Reply {
    Accepted,
    Missing(u64),
    WrongWorker,
    Mismatch(u64),
}

// Lean IDs represent string ranks. In particular "m10" sorts before "m2".
fn candidate(rank: u64) -> MutationCandidate {
    fixture_candidate(match rank {
        1 => 1,
        2 => 10,
        3 => 2,
        _ => panic!("unknown rank {rank}"),
    })
}

fn name(rank: u64) -> String {
    candidate(rank).id
}

fn selections(graph: &Graph) -> Vec<RunSelection> {
    let ids: Vec<_> = graph.requested.iter().copied().map(name).collect();
    let priority: Vec<_> = graph.priority.iter().copied().map(name).collect();
    if !graph.ordered {
        let metadata =
            VerificationSelection::candidate_ids(ids.len().max(1), priority.len(), false).unwrap();
        let selection = RunSelection::explicit(ids, metadata).unwrap();
        assert_eq!(
            selection
                .candidate_ids()
                .unwrap()
                .iter()
                .cloned()
                .collect::<Vec<_>>(),
            priority
        );
        return vec![selection];
    }
    let top = ordered_selection(ids.clone());
    assert_eq!(top.ordered_ids(), Some(priority.as_slice()));
    let mut modes = vec![top];
    if !ids.is_empty() && ids == priority {
        let sampling = VerificationSampling::new(3, 42, ids.clone()).unwrap();
        let metadata = VerificationSelection::sample(ids.len(), sampling).unwrap();
        modes.push(RunSelection::ordered(ids, metadata).unwrap());
    }
    modes
}

fn spool() -> CandidateSpoolRef {
    CandidateSpoolRef {
        token: "dispatch".into(),
        records: 4,
    }
}

struct Replay {
    state: RunState,
    pending: Vec<RunEffect>,
    scanned: usize,
    killed: u64,
}

impl Replay {
    fn start(selection: RunSelection, jobs: u32) -> Self {
        let (state, effects) = waiting_for_selection_with_jobs(selection, jobs);
        let [RunEffect::AnalyzeFile(request)] = effects.as_slice() else {
            panic!("expected analysis: {effects:?}");
        };
        let (state, pending) = transition(
            state,
            RunEvent::AnalysisFinished(AnalysisFinished {
                id: request.id,
                spool: Some(spool()),
                truncated: false,
                diagnostics: Vec::new(),
            }),
        )
        .unwrap();
        Self {
            state,
            pending,
            scanned: 0,
            killed: 0,
        }
    }

    fn check(&self, graph: &Graph, phase: &Phase) {
        assert_eq!(self.state.pending_count(), self.pending.len());
        assert_eq!(self.state.summary().killed, self.killed);
        assert_eq!(self.state.exit_code(), 0);
        let mut applies = Vec::new();
        let mut read = None;
        for effect in &self.pending {
            assert!(self.state.is_effect_pending(effect.id()));
            match effect {
                RunEffect::ApplyMutation(request) => {
                    assert_eq!(request.worker as usize, applies.len());
                    applies.push(request.candidate.id.clone());
                }
                RunEffect::ReadCandidate(request) => {
                    assert_eq!(request.worker as usize, applies.len());
                    assert_eq!(request.spool, spool());
                    assert!(read.replace(request.target.clone()).is_none());
                }
                RunEffect::VerifyOriginals(request) => {
                    assert_eq!(request.checkpoint, IntegrityCheckpoint::PreFinalReport);
                    assert!(matches!(phase, Phase::Finished));
                }
                other => panic!("unexpected candidate effect {other:?}"),
            }
        }
        let ready = graph.ordered && !graph.priority.is_empty();
        if graph.ordered {
            let expected: Vec<_> = graph
                .priority
                .iter()
                .copied()
                .take(applies.len())
                .map(name)
                .collect();
            assert_eq!(applies, expected);
        }
        let machine_phase = match *phase {
            Phase::Scanning => {
                assert_eq!(read, Some(CandidateReadTarget::Next));
                assert_eq!(self.pending.len(), 1);
                RunPhase::Mutants
            }
            Phase::Applying(id) => {
                assert_eq!(applies, [name(id)]);
                assert_eq!(self.pending.len(), 1);
                RunPhase::Mutants
            }
            Phase::Fetching(id) => {
                assert_eq!(read, Some(CandidateReadTarget::Id(name(id))));
                RunPhase::Mutants
            }
            Phase::Finished if ready => {
                assert_eq!(applies.len(), graph.priority.len());
                assert_eq!(self.pending.len(), applies.len());
                RunPhase::Mutants
            }
            Phase::Finished => {
                assert!(matches!(
                    self.pending.as_slice(),
                    [RunEffect::VerifyOriginals(_)]
                ));
                RunPhase::Finalize
            }
        };
        assert_eq!(self.state.phase(), machine_phase);
    }

    fn follow(&self, edge: &Edge) -> Option<Self> {
        let last = self.pending.last().unwrap();
        let result = match (edge.event, last) {
            (Event::Complete, RunEffect::ApplyMutation(apply)) => Ok(complete_killed_candidate(
                self.state.clone(),
                &self.pending,
                &apply.candidate.id,
            )),
            (event, RunEffect::ReadCandidate(read)) => {
                let (worker, supplied) = match event {
                    Event::Supply(id) => (read.worker, Some(id)),
                    Event::Eof => (read.worker, None),
                    Event::Body(id) => (read.worker, id),
                    Event::WrongWorker => (99, Some(1)),
                    Event::Complete => panic!("completion on a read"),
                };
                transition(
                    self.state.clone(),
                    RunEvent::CandidateLoaded(CandidateLoaded {
                        id: read.id,
                        worker,
                        candidate: supplied.map(candidate),
                    }),
                )
            }
            _ => panic!("wrong input {edge:?} for {last:?}"),
        };
        let expected_error = match edge.result {
            Reply::Accepted => None,
            Reply::Missing(id) => Some(MachineError::SelectedCandidateMissing(name(id))),
            Reply::WrongWorker => Some(MachineError::UnknownWorker(99)),
            Reply::Mismatch(id) => {
                let (Event::Body(body), RunEffect::ReadCandidate(read)) = (edge.event, last) else {
                    panic!("identity error without indexed read");
                };
                Some(MachineError::CandidateIdentityMismatch {
                    worker: read.worker,
                    expected: name(id),
                    received: body.map(name),
                })
            }
        };
        if let Some(error) = expected_error {
            assert_eq!(result.unwrap_err(), error);
            assert_eq!(edge.dispatch, None);
            return None;
        }
        let (state, effects) = result.unwrap();
        assert!(!state.is_effect_pending(last.id()));
        let dispatched: Vec<_> = effects
            .iter()
            .filter_map(|effect| match effect {
                RunEffect::ApplyMutation(apply) => Some(apply.candidate.clone()),
                _ => None,
            })
            .collect();
        assert_eq!(
            dispatched,
            edge.dispatch.map(candidate).into_iter().collect::<Vec<_>>()
        );
        let mut pending = self.pending[..self.pending.len() - 1].to_vec();
        pending.extend(effects);
        Some(Self {
            state,
            pending,
            scanned: self.scanned + usize::from(matches!(edge.event, Event::Supply(_))),
            killed: self.killed + u64::from(matches!(edge.event, Event::Complete)),
        })
    }
}

fn replay(graph: &Graph, selection: RunSelection) -> (usize, usize) {
    let jobs = if graph.ordered {
        u32::try_from(graph.priority.len().max(1)).unwrap()
    } else {
        1
    };
    let mut work = vec![(0, Replay::start(selection, jobs))];
    let mut visited = BTreeSet::new();
    let mut states = BTreeSet::new();
    let mut count = 0;
    let mut drains = 0;
    while let Some((source, current)) = work.pop() {
        states.insert(source);
        let node = &graph.nodes[source];
        current.check(graph, &node.phase);
        for scenario in &node.drains {
            scenario.check(&current);
            drains += 1;
        }
        for (index, edge) in node.edges.iter().enumerate() {
            if current.scanned == 4 && matches!(edge.event, Event::Supply(_)) {
                continue;
            }
            count += 1;
            visited.insert((source, index));
            if let Some(next) = current.follow(edge) {
                // A skipped discovery still consumes a record. Every other
                // accepted edge moves forward in the generated graph.
                assert!(edge.target > source || next.scanned > current.scanned);
                work.push((edge.target, next));
            } else {
                // Rejections return only an error. Other edges independently
                // probe the same source, including corrected indexed bodies.
                assert_eq!(edge.target, source);
            }
        }
    }
    assert_eq!(states.len(), graph.nodes.len());
    assert_eq!(
        visited.len(),
        graph
            .nodes
            .iter()
            .map(|node| node.edges.len())
            .sum::<usize>()
    );
    (count, drains)
}

#[test]
fn candidate_graphs_match_every_public_dispatch() {
    let mut plans = BTreeSet::new();
    let mut count = 0;
    let mut drains = 0;
    for line in
        include_str!("../../../../formal/HoiminOracle/corpus/candidate-dispatch.jsonl").lines()
    {
        let graph: Graph = serde_json::from_str(line).unwrap();
        assert!(plans.insert((graph.ordered, graph.requested.clone())));
        for mode in selections(&graph) {
            let (regular, interrupted) = replay(&graph, mode);
            count += regular;
            drains += interrupted;
        }
    }
    assert_eq!(plans.len(), 14);
    assert_eq!(count, 12_701);
    assert_eq!(drains, 15_178);
}
