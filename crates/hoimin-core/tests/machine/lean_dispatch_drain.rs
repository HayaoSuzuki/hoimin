//! Interrupt discovery or an ordered handoff. Compare the read targets
//! and `NotRun` outputs with Lean for each combination of unavailable bodies.
use super::{Replay, candidate, name, spool};
use hoimin_core::{
    CandidateLoaded, CandidateReadTarget, EffectFailed, IntegrityCheckpoint, MachineError,
    MutationApplied, MutationOutcome, OutputEmitted, OutputEvent, RunEffect, RunEvent, RunPhase,
    RunState, transition,
};
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Scenario {
    fail_first: bool,
    held: Vec<u64>,
    reads: Vec<u64>,
    failures: Vec<bool>,
    reports: Vec<u64>,
}

struct Waiting {
    state: RunState,
    effect: RunEffect,
}

impl Waiting {
    fn advance(self, event: RunEvent) -> Self {
        let old = self.effect.id();
        let (state, effects) = transition(self.state, event).unwrap();
        let [effect] = <[_; 1]>::try_from(effects).expect("one drain continuation");
        assert_eq!(state.pending_count(), 1);
        assert!(state.is_effect_pending(effect.id()));
        assert!(!state.is_effect_pending(old));
        Self { state, effect }
    }

    fn interrupt(self, fail: bool) -> Self {
        let RunEffect::ReadCandidate(read) = &self.effect else {
            panic!("expected read, got {:?}", self.effect);
        };
        let id = read.id;
        let retry = RunEvent::CandidateLoaded(CandidateLoaded {
            id,
            worker: read.worker,
            candidate: None,
        });
        let event = if fail {
            RunEvent::EffectFailed(EffectFailed::other(
                id,
                "fixture.read.failed",
                "body unavailable",
            ))
        } else {
            RunEvent::DeadlineReached
        };
        let next = self.advance(event);
        assert_eq!(next.state.is_effect_retired(id), !fail);
        let error = if fail {
            MachineError::DuplicateEffect(id)
        } else {
            MachineError::RetiredEffect(id)
        };
        assert_eq!(transition(next.state.clone(), retry).unwrap_err(), error);
        next
    }

    fn ack(self) -> Self {
        let event = RunEvent::OutputEmitted(OutputEmitted {
            id: self.effect.id(),
        });
        self.advance(event)
    }

    fn read_body(self, rank: u64, fail: bool, reports: &mut Vec<String>) -> Self {
        let RunEffect::ReadCandidate(read) = &self.effect else {
            panic!("expected indexed read for {rank}");
        };
        assert_eq!(read.spool, spool());
        assert_eq!(read.target, CandidateReadTarget::Id(name(rank)));
        if fail {
            return self.interrupt(true);
        }
        let event = RunEvent::CandidateLoaded(CandidateLoaded {
            id: read.id,
            worker: read.worker,
            candidate: Some(candidate(rank)),
        });
        self.advance(event).report(rank, reports)
    }

    fn report(self, rank: u64, reports: &mut Vec<String>) -> Self {
        let RunEffect::EmitOutput(output) = &self.effect else {
            panic!("expected start output");
        };
        let OutputEvent::MutantStarted(start) = &output.event else {
            panic!("wrong start output");
        };
        assert_eq!(start.mutant_id, name(rank));
        let finished = self.ack();
        let RunEffect::EmitOutput(output) = &finished.effect else {
            panic!("expected finish output");
        };
        let OutputEvent::MutantFinished(finish) = &output.event else {
            panic!("wrong finish output");
        };
        assert_eq!(finish.outcome, MutationOutcome::NotRun);
        assert_eq!(finish.candidate, candidate(rank));
        assert_eq!(finished.state.summary().not_run, reports.len() as u64);
        reports.push(finish.candidate.id.clone());
        let next = finished.ack();
        let summary = next.state.summary();
        assert_eq!(summary.not_run, reports.len() as u64);
        assert_eq!(summary.inconclusive, summary.not_run);
        next
    }
}

impl Scenario {
    pub(super) fn check(&self, current: &Replay) {
        let last = current.pending.last().unwrap();
        let source = Waiting {
            state: current.state.clone(),
            effect: last.clone(),
        };
        let mut waiting = if matches!(last, RunEffect::ReadCandidate(_)) {
            assert_eq!(current.pending.len(), self.held.len() + 1);
            source.interrupt(self.fail_first)
        } else {
            assert!(!self.fail_first);
            assert_eq!(current.pending.len(), self.held.len());
            source.advance(RunEvent::DeadlineReached)
        };
        let mut reports = Vec::new();
        for (&rank, request) in self.held.iter().zip(&current.pending) {
            let RunEffect::ApplyMutation(apply) = request else {
                panic!("expected a worker-owned candidate");
            };
            assert_eq!(apply.candidate, candidate(rank));
            assert!(waiting.state.is_effect_retired(apply.id));
            let late = RunEvent::MutationApplied(MutationApplied {
                id: apply.id,
                worker: apply.worker,
            });
            assert_eq!(
                transition(waiting.state.clone(), late).unwrap_err(),
                MachineError::RetiredEffect(apply.id)
            );
            // The body is already resident, so no indexed read precedes its start.
            waiting = waiting.report(rank, &mut reports);
        }
        assert_eq!(self.reads.len(), self.failures.len());
        for (&rank, &fail) in self.reads.iter().zip(&self.failures) {
            waiting = waiting.read_body(rank, fail, &mut reports);
            assert_eq!(waiting.state.summary().not_run, reports.len() as u64);
        }
        assert_eq!(
            reports,
            self.reports.iter().copied().map(name).collect::<Vec<_>>()
        );
        assert_eq!(waiting.state.phase(), RunPhase::Finalize);
        if self.fail_first || self.failures.contains(&true) {
            let RunEffect::EmitOutput(output) = waiting.effect else {
                panic!("expected read failure diagnostic");
            };
            let OutputEvent::Diagnostic(diagnostic) = output.event else {
                panic!("unexpected final output");
            };
            assert_eq!(diagnostic.code, "fixture.read.failed");
            assert_eq!(diagnostic.message, "body unavailable");
            assert_eq!(waiting.state.exit_code(), 2);
        } else {
            let RunEffect::VerifyOriginals(verify) = waiting.effect else {
                panic!("expected pre-report verification");
            };
            assert_eq!(verify.checkpoint, IntegrityCheckpoint::PreFinalReport);
            assert_eq!(waiting.state.exit_code(), 4);
        }
    }
}
