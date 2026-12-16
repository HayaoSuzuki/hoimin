//! Replay the shell admission check across inner drain and outer recovery.
use super::*;
use serde::Deserialize;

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
