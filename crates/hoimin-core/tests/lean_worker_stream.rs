//! Compare the Lean stream graph with public effects. Candidate sequence,
//! worker identity and the sequential read cursor are independent.
#[path = "support/workers_model.rs"]
#[allow(dead_code)]
mod model;

use hoimin_core::*;
use model::{candidate, index, stop_event, success};
use serde::Deserialize;
use std::collections::BTreeMap;

#[derive(Debug, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
enum Request {
    Read(u32),
    Lookup(u32, usize),
    Apply(u32, usize),
    Start(usize),
    Run(u32, usize),
    Save(u32, usize, MutationStatus),
    Finish(usize, MutationStatus),
    Reuse(usize, MutationStatus),
    Reset(u32),
    Diagnostic,
    Verify,
    Cleanup,
    Report,
    Close,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Graph {
    jobs: usize,
    session: bool,
    outcomes: Vec<MutationStatus>,
    max_mutants: Option<usize>,
    #[serde(default)]
    stored: Vec<Option<MutationStatus>>,
    requests: Vec<Request>,
    nodes: Vec<Node>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Node {
    pending: Vec<(usize, usize)>,
    stops: Vec<(usize, usize)>,
    counts: [u64; 4],
    exit: i32,
}

#[derive(Clone)]
struct Machine {
    state: RunState,
    pending: BTreeMap<EffectId, RunEffect>,
    sequence: u64,
    cursor: usize,
    previous: BTreeMap<u32, (String, EffectId, MutationStatus)>,
}

fn body(c: &MutationCandidate) -> usize {
    let id = index(&c.id);
    assert_eq!(c, &candidate(id));
    id
}

impl Machine {
    fn start(graph: &Graph) -> Self {
        let (state, pending, sequence) = model::bootstrap(
            graph.session,
            graph.jobs,
            Some(graph.outcomes.len()),
            graph.max_mutants,
        );
        Self {
            state,
            pending,
            sequence,
            cursor: 0,
            previous: BTreeMap::new(),
        }
    }

    fn request(&self, effect: &RunEffect) -> Request {
        match effect {
            RunEffect::ReadCandidate(r) => {
                assert_eq!(r.target, CandidateReadTarget::Next);
                Request::Read(r.worker)
            }
            RunEffect::LookupStoredResult(r) => {
                assert_eq!(r.run_id, self.state.run_id());
                Request::Lookup(r.worker, index(&r.mutant_id))
            }
            RunEffect::ApplyMutation(r) => Request::Apply(r.worker, body(&r.candidate)),
            RunEffect::RunMutant(r) => Request::Run(r.context.worker, index(&r.context.mutant_id)),
            RunEffect::PersistResult(r) => {
                assert_eq!(r.result.run_id, self.state.run_id());
                Request::Save(
                    r.worker,
                    body(&r.result.candidate),
                    r.result.outcome.status(),
                )
            }
            RunEffect::ResetWorker(r) => Request::Reset(r.worker),
            RunEffect::EmitOutput(r) => match &r.event {
                OutputEvent::MutantStarted(v) => {
                    let id = index(&v.mutant_id);
                    assert_eq!(v.mutant_sequence, candidate(id).sequence);
                    Request::Start(id)
                }
                OutputEvent::MutantFinished(v) => {
                    let id = body(&v.candidate);
                    match &v.outcome {
                        MutationOutcome::Reused { .. } => {
                            assert!(v.outcome.elapsed().is_zero());
                            assert!(v.outcome.output().is_none());
                            Request::Reuse(id, v.outcome.status())
                        }
                        MutationOutcome::Executed { .. } => Request::Finish(id, v.outcome.status()),
                        MutationOutcome::NotRun => Request::Finish(id, MutationStatus::NotRun),
                    }
                }
                OutputEvent::Diagnostic(_) => Request::Diagnostic,
                OutputEvent::RunFinished(v) => {
                    assert_eq!(&v.counts, self.state.summary());
                    assert_eq!(v.exit_code, self.state.exit_code());
                    assert_eq!(v.complete, v.exit_code == 0);
                    Request::Report
                }
                other => panic!("unexpected stream output {other:?}"),
            },
            RunEffect::VerifyOriginals(r) => {
                assert_eq!(r.checkpoint, IntegrityCheckpoint::PreFinalReport);
                Request::Verify
            }
            RunEffect::Cleanup(_) => Request::Cleanup,
            RunEffect::FinishSession(r) => {
                assert_eq!(r.run_id, self.state.run_id());
                assert_eq!(r.complete, self.state.exit_code() == 0);
                Request::Close
            }
            other => panic!("unexpected stream effect {other:?}"),
        }
    }

    fn check(&self, graph: &Graph, at: usize) {
        let node = &graph.nodes[at];
        let totals = self.state.summary();
        assert_eq!(
            [
                totals.killed,
                totals.survived,
                totals.not_run,
                totals.timeout
            ],
            node.counts,
            "state {at}"
        );
        assert_eq!(self.state.exit_code(), node.exit, "state {at}");
        assert_eq!(self.state.pending_count(), self.pending.len());
        let mut actual: Vec<_> = self
            .pending
            .values()
            .map(|effect| {
                assert!(self.state.is_effect_pending(effect.id()));
                self.request(effect)
            })
            .collect();
        for &(key, _) in &node.pending {
            let expected = &graph.requests[key];
            let pos = actual
                .iter()
                .position(|r| r == expected)
                .unwrap_or_else(|| panic!("state {at}: expected {expected:?} among {actual:?}"));
            actual.swap_remove(pos);
        }
        assert!(actual.is_empty(), "extra effects at {at}: {actual:?}");
        assert_eq!(
            self.pending.is_empty(),
            self.state.phase() == RunPhase::Finished
        );
        if self.pending.is_empty() {
            assert_eq!(self.cursor, graph.outcomes.len());
        }
    }

    fn send(mut self, event: RunEvent) -> Self {
        let (state, effects) = transition(self.state, event).unwrap();
        self.state = state;
        for effect in effects {
            if let RunEffect::EmitOutput(r) = &effect {
                self.sequence += 1;
                assert_eq!(r.event.run_id(), self.state.run_id());
                assert_eq!(r.event.sequence(), self.sequence);
            }
            assert!(self.pending.insert(effect.id(), effect).is_none());
        }
        self
    }

    // A reused worker can receive a callback with an old effect ID, or
    // a current lookup ID carrying the previous candidate's result.
    fn probe_reassignment(&self, effect: &RunEffect) -> bool {
        let (worker, current) = match effect {
            RunEffect::LookupStoredResult(r) => (r.worker, &r.mutant_id),
            RunEffect::RunMutant(r) => (r.context.worker, &r.context.mutant_id),
            _ => return false,
        };
        let Some((old, id, status)) = self.previous.get(&worker) else {
            return false;
        };
        assert_ne!(old, current);
        if let RunEffect::LookupStoredResult(r) = effect {
            let stale = RunEvent::StoredResultLoaded(StoredResultLoaded {
                id: r.id,
                worker,
                result: Some(StoredResult {
                    mutant_id: old.clone(),
                    status: *status,
                }),
            });
            assert!(matches!(transition(self.state.clone(), stale),
                Err(MachineError::SessionIdentityMismatch { worker: got, field: "mutant_id", .. }) if got == worker));
        } else {
            let stale = RunEvent::MutantFinished(model::process(*id, worker, *status));
            assert!(matches!(transition(self.state.clone(), stale),
                Err(MachineError::DuplicateEffect(got)) if got == *id));
        }
        true
    }

    fn lookup_reply(graph: &Graph, effect: &RunEffect) -> RunEvent {
        let RunEffect::LookupStoredResult(r) = effect else {
            panic!("expected lookup");
        };
        let stored = graph.stored.get(index(&r.mutant_id)).copied().flatten();
        RunEvent::StoredResultLoaded(StoredResultLoaded {
            id: r.id,
            worker: r.worker,
            result: stored.map(|status| StoredResult {
                mutant_id: r.mutant_id.clone(),
                status,
            }),
        })
    }

    fn reply(mut self, graph: &Graph, expected: &Request) -> Self {
        let id = self
            .pending
            .values()
            .find(|effect| &self.request(effect) == expected)
            .expect("checked public request")
            .id();
        let effect = self.pending.remove(&id).unwrap();
        let event = match &effect {
            RunEffect::ReadCandidate(r) => {
                let next = (self.cursor < graph.outcomes.len()).then(|| candidate(self.cursor));
                self.cursor += usize::from(next.is_some());
                RunEvent::CandidateLoaded(CandidateLoaded {
                    id,
                    worker: r.worker,
                    candidate: next,
                })
            }
            RunEffect::LookupStoredResult(_) => Self::lookup_reply(graph, &effect),
            RunEffect::RunMutant(r) => {
                let status = graph.outcomes[index(&r.context.mutant_id)];
                self.previous
                    .insert(r.context.worker, (r.context.mutant_id.clone(), id, status));
                success(&effect, status)
            }
            _ => success(&effect, MutationStatus::Killed),
        };
        self.send(event)
    }

    // Keep this exact stopped machine through the whole drain, even
    // when other histories have the same Lean successor.
    fn finish_stop(mut self, graph: &Graph, mut at: usize, replies: usize) -> Self {
        assert!(replies <= 3 * graph.outcomes.len() + 6);
        for _ in 0..replies {
            let [(key, target)] = graph.nodes[at].pending.as_slice() else {
                panic!("expected one stopped request in state {at}");
            };
            self = self.reply(graph, &graph.requests[*key]);
            at = *target;
            self.check(graph, at);
        }
        assert_eq!(self.state.phase(), RunPhase::Finished);
        self
    }

    fn stop(mut self, cause: usize) -> Self {
        let old = std::mem::take(&mut self.pending);
        let stopped = self.send(stop_event(u8::try_from(cause).unwrap(), 1024));
        for (id, effect) in old {
            assert!(stopped.state.is_effect_retired(id));
            let late = success(&effect, MutationStatus::Killed);
            assert!(matches!(transition(stopped.state.clone(), late),
                Err(MachineError::RetiredEffect(got)) if got == id));
        }
        stopped
    }
}

fn replay(graph: &Graph) -> (usize, usize, usize) {
    let mut reached = vec![None; graph.nodes.len()];
    reached[0] = Some(Machine::start(graph));
    let mut probes = 0;
    let mut replies = 0;
    let mut stops = 0;
    for (i, node) in graph.nodes.iter().enumerate() {
        let machine = reached[i]
            .take()
            .expect("reachable state in discovery order");
        machine.check(graph, i);
        for effect in machine.pending.values() {
            probes += usize::from(machine.probe_reassignment(effect));
        }
        let mut check = |next: Machine, target: usize| {
            next.check(graph, target);
            if target > i && reached[target].is_none() {
                reached[target] = Some(next);
            }
        };
        for &(key, target) in &node.pending {
            check(machine.clone().reply(graph, &graph.requests[key]), target);
            replies += 1;
        }
        for (cause, &(target, cost)) in node.stops.iter().enumerate() {
            let next = machine.clone().stop(cause);
            check(next.clone(), target);
            next.finish_stop(graph, target, cost);
            stops += 1;
        }
    }
    if graph.outcomes.len() > graph.jobs && graph.stored.is_empty() && graph.max_mutants.is_none() {
        assert!(probes > 0, "missing callback from an earlier candidate");
    }
    (graph.nodes.len(), replies, stops)
}

#[test]
fn worker_reuse_and_unread_drain_match_lean() {
    let corpus = include_str!("../../../formal/HoiminOracle/corpus/worker-stream.jsonl");
    let mut coverage = (0, 0, 0, 0);
    for line in corpus.lines() {
        let graph: Graph = serde_json::from_str(line).unwrap();
        let (states, replies, stops) = replay(&graph);
        coverage.0 += 1;
        coverage.1 += states;
        coverage.2 += replies;
        coverage.3 += stops;
    }
    assert_eq!(coverage, (21, 26_720, 37_063, 22_833));
}

// The single-candidate resume model stops at the next read. Keep the
// same machine through the unread suffix and retry the original request
// after session close, even if worker zero has since read more candidates.
#[test]
fn cancelled_first_lookup_or_reuse_survives_stream_shutdown() {
    let corpus = include_str!("../../../formal/HoiminOracle/corpus/worker-stream.jsonl");
    let mut cases = 0;
    for line in corpus.lines() {
        let graph: Graph = serde_json::from_str(line).unwrap();
        let Some(Some(hit @ (MutationStatus::Killed | MutationStatus::Survived))) =
            graph.stored.first().copied()
        else {
            continue;
        };
        if graph.jobs != 1 || graph.max_mutants.is_some() {
            continue;
        }
        let unread = graph.outcomes.len() - 1;
        let mut machine = Machine::start(&graph);
        let mut at = 0;
        for request in &[Request::Read(0), Request::Lookup(0, 0), Request::Start(0)] {
            let [(key, target)] = graph.nodes[at].pending.as_slice() else {
                panic!("expected one sequential request");
            };
            assert_eq!(&graph.requests[*key], request);
            machine = machine.reply(&graph, request);
            at = *target;
            let (drain, replies) = graph.nodes[at].stops[0];
            let obsolete = machine.pending.values().next().unwrap();
            let (first, reused, late) = match machine.request(obsolete) {
                Request::Lookup(0, 0) => (2, false, Machine::lookup_reply(&graph, obsolete)),
                Request::Start(0) => (2, true, success(obsolete, hit)),
                Request::Reuse(0, status) if status == hit => (1, true, success(obsolete, hit)),
                other => panic!("unexpected first candidate request: {other:?}"),
            };
            assert_eq!(replies, first + 3 * unread + 5);
            let done = machine.clone().stop(0).finish_stop(&graph, drain, replies);
            let counts = done.state.summary();
            assert_eq!(
                counts.not_run,
                u64::try_from(unread).unwrap() + u64::from(!reused)
            );
            assert_eq!(
                counts.killed,
                u64::from(reused && hit == MutationStatus::Killed)
            );
            assert_eq!(
                counts.survived,
                u64::from(reused && hit == MutationStatus::Survived)
            );
            assert_eq!(
                transition(done.state, late).unwrap_err(),
                MachineError::RetiredEffect(obsolete.id())
            );
            cases += 1;
        }
    }
    assert_eq!(cases, 6);
}
