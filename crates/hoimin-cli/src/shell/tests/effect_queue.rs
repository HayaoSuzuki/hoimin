//! Reconstruct pending IDs from transition outputs, accepted completions
//! and stop outcomes. The core ledger is consulted only for assertions.
use super::*;
use std::mem::{Discriminant, discriminant};

type Entry = (EffectId, Discriminant<RunEffect>);

fn entry(effect: &RunEffect) -> Entry {
    (effect.id(), discriminant(effect))
}

pub(in crate::shell) fn receipt(event: &RunEvent) -> (Option<EffectId>, bool) {
    let sweep = matches!(
        event,
        RunEvent::DeadlineReached
            | RunEvent::DiskStopRequested(_)
            | RunEvent::CancellationRequested
            | RunEvent::EffectFailed(_)
    );
    (completion(event), sweep)
}

fn completion(event: &RunEvent) -> Option<EffectId> {
    Some(match event {
        RunEvent::StartRequested(_)
        | RunEvent::DiskStopRequested(_)
        | RunEvent::DeadlineReached
        | RunEvent::CancellationRequested => return None,
        RunEvent::TargetsResolved(v) => v.id,
        RunEvent::PreflightCompleted(v) => v.id,
        RunEvent::WorkerCreated(v) => v.id,
        RunEvent::BaselineFinished(v) | RunEvent::MutantFinished(v) => v.id,
        RunEvent::RemainingBudgetObserved(v) => v.id,
        RunEvent::AnalysisFinished(v) => v.id,
        RunEvent::CandidateLoaded(v) => v.id,
        RunEvent::MutationApplied(v) => v.id,
        RunEvent::WorkerReset(v) => v.id,
        RunEvent::OriginalsVerified(v) => v.id,
        RunEvent::SessionLoaded(v) => v.id,
        RunEvent::StoredResultLoaded(v) => v.id,
        RunEvent::SessionStarted(v) => v.id,
        RunEvent::ResultPersisted(v) => v.id,
        RunEvent::SessionFinished(v) => v.id,
        RunEvent::OutputEmitted(v) => v.id,
        RunEvent::CleanupFinished(v) | RunEvent::EnvironmentCleanupFailed { cleanup: v, .. } => {
            v.id
        }
        RunEvent::EffectFailed(v) => v.id,
    })
}

pub(in crate::shell) struct QueueAudit {
    next: u64,
    pending: BTreeSet<EffectId>,
    queue: VecDeque<Entry>,
}

impl QueueAudit {
    pub(in crate::shell) fn start(state: &RunState, initial: &[RunEffect]) -> Self {
        let mut audit = Self {
            next: 1,
            pending: BTreeSet::new(),
            queue: VecDeque::new(),
        };
        audit.advance(state, None, false, initial);
        audit
    }

    pub(in crate::shell) fn advance(
        &mut self,
        state: &RunState,
        completed: Option<EffectId>,
        sweep: bool,
        produced: &[RunEffect],
    ) {
        if let Some(id) = completed {
            assert!(self.pending.remove(&id), "completion of missing {id:?}");
            assert!(!state.is_effect_retired(id));
        }
        // A failed completion retires the remaining batch. An external
        // stop without replacements preserves the protected queue head.
        if sweep && (completed.is_some() || !produced.is_empty()) {
            assert!(self.pending.iter().all(|&id| state.is_effect_retired(id)));
            self.pending.clear();
        }
        if sweep {
            self.queue.retain(|(id, _)| self.pending.contains(id));
        }
        for effect in produced {
            let id = effect.id();
            assert_eq!(id, EffectId(self.next), "nonconsecutive allocation");
            self.next = self.next.checked_add(1).unwrap();
            assert!(self.pending.insert(id));
            self.queue.push_back(entry(effect));
        }
        assert_eq!(state.pending_count(), self.pending.len());
        for &id in &self.pending {
            assert!(state.is_effect_pending(id));
            assert!(!state.is_effect_retired(id));
        }
    }

    pub(in crate::shell) fn check(&self, actual: &VecDeque<RunEffect>) {
        assert!(
            actual.iter().map(entry).eq(self.queue.iter().copied()),
            "shell queue diverged from ledger order"
        );
    }

    // Only commit a dequeue at a stale skip or at routing. A retry
    // must restore the original head before the next transition.
    pub(in crate::shell) fn take(&mut self, effect: &RunEffect, routed: bool) {
        assert_eq!(
            self.queue.pop_front(),
            Some(entry(effect)),
            "wrong queue head"
        );
        assert_eq!(
            self.pending.contains(&effect.id()),
            routed,
            "stale dispatch or lost work"
        );
    }
}

#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
enum Stop {
    Cancel,
    Deadline,
    Disk,
}

impl Stop {
    fn event(self) -> RunEvent {
        match self {
            Self::Cancel => RunEvent::CancellationRequested,
            Self::Deadline => RunEvent::DeadlineReached,
            Self::Disk => RunEvent::DiskStopRequested(DiskStopRequested {
                failure: hoimin_core::DiskFailure {
                    reason: hoimin_core::DiskFailureReason::MeasurementFailed("meter".into()),
                    secondary: Vec::new(),
                },
            }),
        }
    }
}

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
    early: [Stop; 3],
    late: Stop,
    deferred: bool,
    snapshots: Vec<Vec<u64>>,
    retired: Vec<u64>,
}

struct Driver {
    state: RunState,
    effects: VecDeque<RunEffect>,
    audit: QueueAudit,
    snapshots: Vec<Vec<u64>>,
}

impl Driver {
    fn new(config: RunConfig) -> Self {
        let state = RunState::new(
            "queue",
            config,
            hoimin_core::ResourceControl {
                mode: ResourceMode::Hard,
                mechanism: "test".into(),
            },
        );
        let (state, effects) = transition(state, RunEvent::StartRequested(StartRequested)).unwrap();
        let audit = QueueAudit::start(&state, &effects);
        let mut driver = Self {
            state,
            effects: effects.into(),
            audit,
            snapshots: vec![],
        };
        driver.snapshot();
        driver
    }

    fn snapshot(&mut self) {
        self.audit.check(&self.effects);
        self.snapshots
            .push(self.effects.iter().map(|e| e.id().0).collect());
    }

    fn advance(&mut self, event: RunEvent) {
        let (completed, sweep) = receipt(&event);
        let (state, produced) = transition(self.state.clone(), event).unwrap();
        self.audit.advance(&state, completed, sweep, &produced);
        if sweep {
            retain_machine_pending_effects(&mut self.effects, &state, &mut None, &mut Vec::new());
        }
        self.effects.extend(produced);
        self.state = state;
        self.snapshot();
    }

    fn retry(&mut self, event: RunEvent) {
        let head = self.effects.pop_front().unwrap();
        self.effects.push_front(head);
        self.advance(event);
    }

    fn acknowledge(&mut self) {
        let effect = self.effects.pop_front().unwrap();
        self.audit.take(&effect, true);
        let event = match effect {
            RunEffect::EmitOutput(output) => {
                RunEvent::OutputEmitted(hoimin_core::OutputEmitted { id: output.id })
            }
            RunEffect::Cleanup(cleanup) => {
                RunEvent::CleanupFinished(hoimin_core::CleanupFinished {
                    id: cleanup.id,
                    released_reservations: cleanup.reservations,
                })
            }
            other => panic!("unexpected effect {other:?}"),
        };
        self.advance(event);
    }

    fn run(mut self, case: &Case) {
        for stop in case.early {
            self.retry(stop.event());
        }
        self.acknowledge(); // run_started
        if case.early.contains(&Stop::Disk) {
            self.retry(case.late.event());
            self.acknowledge(); // disk diagnostic
        }
        self.retry(case.late.event());
        let Some(RunEffect::Cleanup(cleanup)) = self.effects.front() else {
            panic!("missing cleanup")
        };
        if case.deferred {
            // The shell requeues this request before reporting failure.
            self.retry(RunEvent::EffectFailed(EffectFailed::other(
                cleanup.id,
                hoimin_core::WORKSPACE_CLEANUP_DEFERRED,
                "still active",
            )));
            self.acknowledge(); // cleanup diagnostic
        } else {
            self.acknowledge();
        }
        self.retry(case.late.event());
        self.acknowledge(); // run_finished
        let retired: Vec<_> = (1..self.audit.next)
            .filter(|&id| self.state.is_effect_retired(EffectId(id)))
            .collect();
        assert_eq!(retired, case.retired, "{case:?}");
        assert_eq!(self.snapshots, case.snapshots, "{case:?}");
        assert_eq!(self.state.phase(), RunPhase::Finished);
        assert!(self.audit.pending.is_empty());
    }
}

#[test]
fn replay_lean_effect_queue_through_protected_heads_and_failed_cleanup() {
    let project = tempfile::tempdir().unwrap();
    let config = shell_setup_test_config(&project)
        .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
        .unwrap();
    let mut seen = BTreeSet::new();
    for line in include_str!("../../../../../formal/HoiminOracle/corpus/effect-queue.jsonl").lines()
    {
        let case: Case = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 1);
        assert!(seen.insert((case.early, case.late, case.deferred)));
        Driver::new(config.clone()).run(&case);
    }
    assert_eq!(seen.len(), 162);
}

#[test]
#[should_panic(expected = "shell queue diverged from ledger order")]
fn audit_detects_duplicate_retry() {
    let project = tempfile::tempdir().unwrap();
    let config = shell_setup_test_config(&project)
        .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
        .unwrap();
    let mut driver = Driver::new(config);
    driver.effects.push_front(driver.effects[0].clone());
    driver.snapshot();
}
