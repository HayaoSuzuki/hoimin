//! Compare the Lean stream graph with public effects. Candidate sequence,
//! worker identity and the sequential read cursor are independent.
#[path = "support/workers_model.rs"]
#[allow(dead_code)]
mod model;
#[path = "support/worker_recovery.rs"]
mod recovery;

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
    recoveries: Vec<Recovery>,
    control: recovery::Control,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Recovery {
    replies: Vec<(Request, [u64; 4])>,
    counts: [u64; 4],
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FailureEdge {
    ordinary: usize,
    delivery: Option<usize>,
    retired: Vec<bool>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Node {
    pending: Vec<(usize, usize)>,
    stops: Vec<(usize, usize)>,
    #[serde(default)]
    failures: Vec<FailureEdge>,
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

#[derive(Default, Debug, PartialEq)]
struct FailureCoverage {
    ordinary: usize,
    delivery: usize,
    parallel: usize,
    replies: usize,
    probes: usize,
    cascades: recovery::Coverage,
}

impl Machine {
    fn check_recovery_counts(&self, counts: [u64; 4], exit: i32) {
        let totals = self.state.summary();
        assert_eq!(
            [
                totals.killed,
                totals.survived,
                totals.not_run,
                totals.timeout
            ],
            counts
        );
        assert_eq!(totals.inconclusive, counts[2] + counts[3]);
        assert_eq!(
            [totals.out_of_memory, totals.process_limit, totals.error],
            [0; 3]
        );
        assert_eq!(self.state.exit_code(), exit);
        assert_eq!(self.state.pending_count(), self.pending.len());
    }

    fn probe_originals(&self, effects: &[&RunEffect], edge: &FailureEdge) {
        assert_eq!(edge.retired.len(), effects.len());
        for (effect, &retired) in effects.iter().zip(&edge.retired) {
            let id = effect.id();
            assert!(!self.state.is_effect_pending(id));
            assert_eq!(self.state.is_effect_retired(id), retired);
            let expected = if retired {
                MachineError::RetiredEffect(id)
            } else {
                MachineError::DuplicateEffect(id)
            };
            let callback = success(effect, MutationStatus::Killed);
            assert_eq!(
                transition(self.state.clone(), callback).unwrap_err(),
                expected
            );
        }
    }

    fn fail(
        mut self,
        graph: &Graph,
        failed: &EffectFailed,
        original: &[&RunEffect],
        edge: &FailureEdge,
        path_index: usize,
        cascade: Option<(&mut recovery::Coverage, &mut recovery::Seen)>,
    ) {
        self.pending.clear();
        self = self.send(RunEvent::EffectFailed(failed.clone()));
        self.probe_originals(original, edge);
        let path = &graph.recoveries[path_index];
        if let Some((coverage, seen)) = cascade {
            recovery::replay(
                graph,
                &self,
                path,
                failed,
                edge.delivery == Some(path_index),
                coverage,
                seen,
            );
        }
        for (request, counts) in &path.replies {
            self.check_recovery_counts(*counts, 2);
            assert_eq!(self.pending.len(), 1);
            let effect = self.pending.values().next().unwrap();
            assert!(self.state.is_effect_pending(effect.id()));
            assert_eq!(&self.request(effect), request);
            let phase = match request {
                Request::Start(_) | Request::Finish(..) | Request::Reuse(..) => RunPhase::Mutants,
                Request::Diagnostic => {
                    let RunEffect::EmitOutput(output) = effect else {
                        unreachable!()
                    };
                    let OutputEvent::Diagnostic(d) = &output.event else {
                        unreachable!()
                    };
                    assert_eq!(d.level, "error");
                    assert_eq!(d.code, failed.failure.code());
                    assert_eq!(d.message, failed.failure.message());
                    RunPhase::Finalize
                }
                Request::Cleanup => RunPhase::Cleaning,
                Request::Report | Request::Close => RunPhase::Finalize,
                other => panic!("unexpected request during failure recovery: {other:?}"),
            };
            assert_eq!(self.state.phase(), phase);
            self = self.reply(graph, request);
        }
        self.check_recovery_counts(path.counts, 2);
        assert!(self.pending.is_empty());
        assert_eq!(self.state.phase(), RunPhase::Finished);
        self.probe_originals(original, edge);
    }

    fn failures(
        &self,
        graph: &Graph,
        node: &Node,
        coverage: &mut FailureCoverage,
        exercised: &mut recovery::Seen,
    ) {
        if node.stops.is_empty() {
            assert!(node.failures.is_empty());
            return;
        }
        // Lean orders callbacks by physical slot. Rust effect IDs need
        // not be in slot order after an earlier worker was reassigned.
        let original: Vec<_> = node
            .pending
            .iter()
            .map(|&(key, _)| {
                self.pending
                    .values()
                    .find(|e| self.request(e) == graph.requests[key])
                    .unwrap()
            })
            .collect();
        assert_eq!(node.failures.len(), original.len());
        for (effect, edge) in original.iter().zip(&node.failures) {
            let mut inject = |failure, path: usize| {
                let recovery = &graph.recoveries[path];
                let failed = EffectFailed {
                    id: effect.id(),
                    failure,
                };
                let fresh = exercised.paths.insert(path);
                if fresh && path == edge.ordinary {
                    recovery::replay_admission(
                        graph,
                        self,
                        effect.id(),
                        &original,
                        edge,
                        &mut coverage.cascades.admissions,
                    );
                }
                let cascade = fresh.then_some((&mut coverage.cascades, &mut *exercised));
                self.clone()
                    .fail(graph, &failed, &original, edge, path, cascade);
                coverage.replies += recovery.replies.len();
                coverage.probes += 2 * original.len();
                coverage.parallel += usize::from(original.len() > 1);
            };
            inject(
                EffectFailure::Other {
                    code: "worker.fixture".into(),
                    message: "active request failed".into(),
                },
                edge.ordinary,
            );
            coverage.ordinary += 1;
            assert_eq!(
                edge.delivery.is_some(),
                matches!(effect, RunEffect::EmitOutput(_))
            );
            if let Some(path) = edge.delivery {
                assert_eq!(graph.recoveries[path].replies.len(), 2);
                for failure in [
                    EffectFailure::ReportIo {
                        operation: "write".into(),
                        message: "io".into(),
                    },
                    EffectFailure::ReportSerialization {
                        message: "serialization".into(),
                    },
                    EffectFailure::ReportState {
                        message: "state".into(),
                    },
                ] {
                    inject(failure, path);
                    coverage.delivery += 1;
                }
            }
        }
    }
}

fn replay(graph: &Graph, failures: &mut FailureCoverage) -> (usize, usize, usize) {
    let mut reached = vec![None; graph.nodes.len()];
    reached[0] = Some(Machine::start(graph));
    let mut exercised = recovery::Seen::default();
    let mut probes = 0;
    let mut replies = 0;
    let mut stops = 0;
    for (i, node) in graph.nodes.iter().enumerate() {
        let machine = reached[i]
            .take()
            .expect("reachable state in discovery order");
        machine.check(graph, i);
        machine.failures(graph, node, failures, &mut exercised);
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
    assert_eq!(exercised.paths.len(), graph.recoveries.len());
    if graph.outcomes.len() > graph.jobs && graph.stored.is_empty() && graph.max_mutants.is_none() {
        assert!(probes > 0, "missing callback from an earlier candidate");
    }
    // Every path above was replayed through termination. The longest
    // ordinary failure needs both acknowledgements per occupied slot.
    let longest = graph
        .nodes
        .iter()
        .flat_map(|node| &node.failures)
        .map(|edge| graph.recoveries[edge.ordinary].replies.len())
        .max();
    let bound = 2 * graph.jobs.min(graph.outcomes.len()) + 3 + usize::from(graph.session);
    assert_eq!(longest, (!graph.outcomes.is_empty()).then_some(bound));
    (graph.nodes.len(), replies, stops)
}

#[test]
fn worker_reuse_and_unread_drain_match_lean() {
    let corpus = include_str!("../../../formal/HoiminOracle/corpus/worker-stream.jsonl");
    let mut coverage = (0, 0, 0, 0);
    let mut failures = FailureCoverage::default();
    for line in corpus.lines() {
        let graph: Graph = serde_json::from_str(line).unwrap();
        let (states, replies, stops) = replay(&graph, &mut failures);
        coverage.0 += 1;
        coverage.1 += states;
        coverage.2 += replies;
        coverage.3 += stops;
    }
    assert_eq!(coverage, (21, 26_720, 37_063, 22_833));
    assert_eq!(
        failures,
        FailureCoverage {
            ordinary: 18_722,
            delivery: 17_310,
            parallel: 34_950,
            replies: 159_105,
            probes: 188_392,
            cascades: recovery::Coverage {
                paths: 1_462,
                states: 41_122,
                replies: 268_328,
                failures: 130_152,
                retries: 6_786,
                stops: 1_827,
                stop_replies: 3_184,
                admissions: recovery::AdmissionCoverage {
                    paths: 2_656,
                    evidence: 18_592,
                    interrupts: recovery::InterruptCoverage {
                        states: 153_510,
                        replies: 355_486,
                        retired: 387_942,
                        retained: 0,
                        restored: 0,
                        cleanup: 24_196,
                        tail: 32_908,
                        peaks: 208,
                    },
                },
                interrupts: recovery::InterruptCoverage {
                    states: 219_165,
                    replies: 523_163,
                    retired: 472_737,
                    retained: 90_204,
                    restored: 13_572,
                    cleanup: 31_518,
                    tail: 51_432,
                    peaks: 1_070,
                },
            },
        }
    );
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
