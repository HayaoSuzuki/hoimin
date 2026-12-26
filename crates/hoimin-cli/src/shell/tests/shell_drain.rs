//! Replay the shell admission check across inner drain and outer recovery.
use super::*;
use hoimin_core::disk::DiskComponentState;
use serde::Deserialize;

/// Compare actual registrations across all handler clones with the ordered
/// sequence of prepared requests that won the scheduler's dispatch lock.
#[derive(Default)]
pub(in crate::shell) struct SchedulerAudit {
    charged: u64,
    worker: Option<EffectId>,
    submitted: Vec<EffectId>,
    draining: bool,
}

impl SchedulerAudit {
    pub(in crate::shell) fn start(process: &ProcessHandler) -> Self {
        assert!(
            process
                .observe_registrations_for_tests()
                .lock()
                .unwrap()
                .is_empty()
        );
        Self::default()
    }

    pub(in crate::shell) fn admit(&mut self, effect: &RunEffect) {
        assert!(!self.draining, "admission after drain entry");
        self.charged += 1;
        self.worker = match effect {
            RunEffect::RunBaseline(_) | RunEffect::RunMutant(_) => Some(effect.id()),
            RunEffect::AnalyzeFile(_) => None,
            _ => panic!("unexpected guarded effect {effect:?}"),
        };
    }

    pub(in crate::shell) fn submit(&mut self, id: EffectId) {
        assert!(!self.draining, "submission after drain entry");
        assert_eq!(self.worker.take(), Some(id));
        self.submitted.push(id);
    }

    pub(in crate::shell) fn drain(
        &mut self,
        process: &ProcessHandler,
        state: &ExecutionFinalization,
    ) {
        self.draining = true;
        assert_eq!(state.snapshot().dispatched, self.charged);
        assert_eq!(
            *process.observe_registrations_for_tests().lock().unwrap(),
            self.submitted,
            "handler registrations differ from scheduled submissions"
        );
    }
}

#[test]
#[should_panic(expected = "handler registrations differ from scheduled submissions")]
fn audit_detects_unpolled_work_from_an_independent_clone() {
    let dir = tempfile::tempdir().unwrap();
    let process = ProcessHandler::new(
        ResourceBackend::Portable(PortableBackend::for_tests()),
        Utf8PathBuf::from_path_buf(dir.path().to_owned()).unwrap(),
    );
    let other = process.clone();
    let mut audit = SchedulerAudit::start(&process);
    let [(baseline, _), _] = worker_dispatch_requests(Vec::new());
    drop(other.register_run(baseline.request));
    assert_eq!(process.active_lifecycles_for_tests(), 0);
    audit.drain(&process, &ExecutionFinalization::new().unwrap());
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
    prior: Vec<bool>,
    fresh: [bool; 3],
    settled: [bool; 3],
    active: u64,
    dispatched: u64,
    admitted: bool,
    safe: bool,
    quiescent: bool,
}

fn evidence([process_reaped, output_drained, monitor_joined]: [bool; 3]) -> DrainEvidence {
    DrainEvidence {
        process_reaped,
        output_drained,
        monitor_joined,
    }
}

fn guarded_effects() -> [RunEffect; 3] {
    let mutant = process_effect(1);
    let RunEffect::RunMutant(request) = &mutant else {
        unreachable!()
    };
    [
        RunEffect::AnalyzeFile(hoimin_core::AnalyzeFile {
            id: EffectId(2),
            target: TargetSlice {
                path: "pkg/a.py".into(),
                lines: vec![],
                symbols: vec![],
            },
            final_target: true,
        }),
        RunEffect::RunBaseline(RunProcess {
            id: EffectId(3),
            context: hoimin_core::BaselineContext {
                worker: 0,
                run_id: "run-1".into(),
            },
            argv: request.argv.clone(),
            cwd: request.cwd.clone(),
            limits: request.limits,
        }),
        mutant,
    ]
}

#[test]
#[should_panic(expected = "handler registrations differ from scheduled submissions")]
fn audit_detects_reordered_registrations_with_the_same_effects() {
    let dir = tempfile::tempdir().unwrap();
    let process = ProcessHandler::new(
        ResourceBackend::Portable(PortableBackend::for_tests()),
        Utf8PathBuf::from_path_buf(dir.path().to_owned()).unwrap(),
    );
    let mut audit = SchedulerAudit::start(&process);
    let mut state = ExecutionFinalization::new().unwrap();
    let [_, baseline, mutant] = guarded_effects();
    for effect in [&baseline, &mutant] {
        assert!(state.apply(DiskLifecycleEvent::DispatchRequested));
        audit.admit(effect);
        audit.submit(effect.id());
    }
    let (RunEffect::RunBaseline(first), RunEffect::RunMutant(second)) = (baseline, mutant) else {
        unreachable!()
    };
    drop(process.register_run(second.into()));
    drop(process.register_run(first.into()));
    assert_eq!(process.active_lifecycles_for_tests(), 0);
    audit.drain(&process, &state);
}

fn record_prior(state: &mut ExecutionFinalization, prior: &[bool]) {
    use DiskLifecycleEvent::{
        OutputDrainFailed, OutputDrainSucceeded, ProcessDrainFailed, ProcessDrainSucceeded,
    };
    match prior {
        [] => return,
        [process, output, monitor] => {
            let safe = state
                .observe_inner_drains(evidence([*process, *output, *monitor]))
                .unwrap();
            assert_eq!(safe, *process && *output && *monitor);
        }
        // Seed partial records directly. The inner helper normally settles
        // all three components in one synchronous call.
        [process] | [process, _] => {
            assert!(state.apply(if *process {
                ProcessDrainSucceeded
            } else {
                ProcessDrainFailed
            }));
            if let Some(output) = prior.get(1) {
                assert!(state.apply(if *output {
                    OutputDrainSucceeded
                } else {
                    OutputDrainFailed
                }));
            }
        }
        _ => panic!("unexpected prefix {prior:?}"),
    }
    let saved = state.snapshot();
    assert!(!state.apply(DiskLifecycleEvent::DispatchRequested));
    assert!(state.observe_inner_drains(evidence([true; 3])).is_err());
    assert_eq!(state.snapshot(), saved);
}

fn replay(case: &Case) {
    let mut state = ExecutionFinalization::new().unwrap();
    for effect in guarded_effects() {
        assert!(is_disk_guarded_dispatch(&effect), "{effect:?}");
        assert!(state.apply(DiskLifecycleEvent::DispatchRequested));
    }
    assert_eq!(state.snapshot().active, 3);
    record_prior(&mut state, &case.prior);
    assert_eq!(state.inner_drains_pending(), case.prior.len() < 3);

    let mut errors = Vec::new();
    let ready = state.observe_outer_drains(evidence(case.fresh), &mut errors);
    assert!(errors.is_empty(), "{errors:?}");
    assert_eq!(ready, case.quiescent, "{case:?}");
    assert_eq!(state.safety_proven(), case.safe, "{case:?}");
    assert!(!state.inner_drains_pending());
    let saved = state.snapshot();
    assert_eq!(saved.active, case.active);
    assert_eq!(saved.dispatched, case.dispatched);
    assert_eq!(
        [saved.process_drain, saved.output_drain, saved.monitor_join],
        case.settled.map(|ok| if ok {
            DiskComponentState::Succeeded
        } else {
            DiskComponentState::Failed
        }),
        "{case:?}"
    );
    assert_eq!(
        state.apply(DiskLifecycleEvent::DispatchRequested),
        case.admitted,
        "{case:?}"
    );
    assert_eq!(state.snapshot(), saved);
}

#[test]
fn replay_shell_drain_evidence_and_admission() {
    let mut seen = std::collections::BTreeSet::new();
    for line in include_str!("../../../../../formal/HoiminOracle/corpus/shell-drain.jsonl").lines()
    {
        let case: Case = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 1);
        replay(&case);
        assert!(seen.insert((case.prior, case.fresh)));
    }
    assert_eq!(seen.len(), 120);
}
