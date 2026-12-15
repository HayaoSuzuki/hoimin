//! Replay independent baseline output and restoration acknowledgements.
use super::{
    baseline_restoration_for, explicit_selection, ordered_selection, quint,
    waiting_for_baseline_restoration_with_jobs,
};
use hoimin_core::{
    CompletionKind, EffectFailed, EffectId, IntegrityCheckpoint, MachineError, OutputEmitted,
    OutputEvent, RunEffect, RunEvent, RunPhase, RunSelection, RunState, VerificationSampling,
    VerificationSelection, WorkerReset, transition,
};
use serde_json::Value;

fn check(
    state: &RunState,
    reset: EffectId,
    output: EffectId,
    expected: &Value,
    phase_field: &str,
    releases: u64,
) {
    let mut pending = 0;
    for (id, slot) in [(reset, &expected["reset"]), (output, &expected["output"])] {
        assert_eq!(state.is_effect_pending(id), slot["tag"] == "Pending");
        assert_eq!(state.is_effect_retired(id), slot["tag"] == "Retired");
        pending += usize::from(state.is_effect_pending(id));
    }
    assert_eq!(releases, quint::number(&expected["releases"]));
    let phase = match expected[phase_field]["tag"].as_str().unwrap() {
        "Restoring" => RunPhase::BaselineRestoration,
        "Observing" => RunPhase::BudgetCheck,
        "Analyzing" => RunPhase::Analyze,
        "Verifying" | "ReportingFailure" => RunPhase::Finalize,
        other => panic!("unknown baseline phase {other}"),
    };
    pending += usize::from(phase != RunPhase::BaselineRestoration);
    assert_eq!(state.pending_count(), pending);
    assert_eq!(state.phase(), phase);
    assert_eq!(
        u64::try_from(state.exit_code()).unwrap(),
        quint::number(&expected["exit"])
    );
}

fn failure(id: EffectId) -> RunEvent {
    RunEvent::EffectFailed(EffectFailed::other(
        id,
        "fixture.baseline.failed",
        "fixture baseline failure",
    ))
}

fn check_followup(command: &str, phase: RunPhase, effects: &[RunEffect]) {
    match (command, effects) {
        ("Reset", [RunEffect::AnalyzeFile(request)]) => {
            assert_eq!(phase, RunPhase::Analyze);
            assert!(request.final_target);
        }
        ("Reset", [RunEffect::ObserveRemainingBudget(_)]) => {
            assert_eq!(phase, RunPhase::BudgetCheck);
        }
        ("Output", []) => {}
        ("Cancel" | "Deadline", [RunEffect::VerifyOriginals(request)]) => {
            assert_eq!(request.checkpoint, IntegrityCheckpoint::PreFinalReport);
        }
        ("FailReset" | "FailOutput", [RunEffect::EmitOutput(request)]) => {
            let OutputEvent::Diagnostic(diagnostic) = &request.event else {
                panic!("expected baseline failure diagnostic: {request:?}");
            };
            assert_eq!(diagnostic.level, "error");
            assert_eq!(diagnostic.code, "fixture.baseline.failed");
            assert_eq!(diagnostic.message, "fixture baseline failure");
        }
        _ => panic!("unexpected {command} effects: {effects:?}"),
    }
}

fn replay(history: &[Value], (mut state, requests): (RunState, Vec<RunEffect>), phase_field: &str) {
    let mut releases = 0;
    let [
        RunEffect::EmitOutput(report),
        RunEffect::ResetWorker(restoration),
    ] = requests.as_slice()
    else {
        panic!("expected baseline output and reset: {requests:?}");
    };
    assert!(matches!(report.event, OutputEvent::BaselineFinished(_)));
    assert_eq!(restoration.worker, 0);
    let (reset, output) = (restoration.id, report.id);
    check(
        &state,
        reset,
        output,
        &history[0]["s"],
        phase_field,
        releases,
    );

    for row in &history[1..] {
        let command = row["dispatch"]["tag"].as_str().unwrap();
        let event = match command {
            "Reset" | "WrongWorker" => RunEvent::WorkerReset(WorkerReset {
                id: reset,
                worker: u32::from(command == "WrongWorker"),
            }),
            "Output" => RunEvent::OutputEmitted(OutputEmitted { id: output }),
            "WrongKind" => RunEvent::OutputEmitted(OutputEmitted { id: reset }),
            "Cancel" => RunEvent::CancellationRequested,
            "Deadline" => RunEvent::DeadlineReached,
            "FailReset" => failure(reset),
            "FailOutput" => failure(output),
            other => panic!("unknown baseline input {other}"),
        };
        let expected = &row["s"];
        let id = if command == "Output" { output } else { reset };
        let outcome = transition(state.clone(), event);
        match expected["result"]["tag"].as_str().unwrap() {
            "Accepted" => {
                let (updated, effects) = outcome.unwrap();
                check_followup(command, updated.phase(), &effects);
                for effect in effects {
                    assert!(updated.is_effect_pending(effect.id()));
                    releases += u64::from(matches!(
                        effect,
                        RunEffect::AnalyzeFile(_) | RunEffect::ObserveRemainingBudget(_)
                    ));
                }
                state = updated;
            }
            "Duplicate" => assert_eq!(outcome.unwrap_err(), MachineError::DuplicateEffect(id)),
            "Late" => assert_eq!(outcome.unwrap_err(), MachineError::RetiredEffect(id)),
            "WorkerMismatch" => assert_eq!(outcome.unwrap_err(), MachineError::UnknownWorker(1)),
            "KindMismatch" => assert_eq!(
                outcome.unwrap_err(),
                MachineError::WrongCompletion {
                    id: reset,
                    expected: CompletionKind::WorkerReset,
                    received: CompletionKind::OutputEmitted,
                }
            ),
            other => panic!("unknown baseline result {other}"),
        }
        check(&state, reset, output, expected, phase_field, releases);
    }
}

#[rstest::rstest]
#[case::random_0(include_str!("../../../../formal/quint/traces/baseline_restoration_0.itf.json"))]
#[case::random_1(include_str!("../../../../formal/quint/traces/baseline_restoration_1.itf.json"))]
#[case::random_2(include_str!("../../../../formal/quint/traces/baseline_restoration_2.itf.json"))]
#[case::random_3(include_str!("../../../../formal/quint/traces/baseline_restoration_3.itf.json"))]
#[case::output_first(include_str!("../../../../formal/quint/traces/baseline_restoration_outputFirstStep_0.itf.json"))]
#[case::reset_first(include_str!("../../../../formal/quint/traces/baseline_restoration_resetFirstStep_0.itf.json"))]
#[case::rejections(include_str!("../../../../formal/quint/traces/baseline_restoration_rejectionsStep_0.itf.json"))]
#[case::failure(include_str!("../../../../formal/quint/traces/baseline_restoration_failureStep_0.itf.json"))]
#[case::stop(include_str!("../../../../formal/quint/traces/baseline_restoration_stopStep_0.itf.json"))]
#[case::deadline(include_str!("../../../../formal/quint/traces/baseline_restoration_deadlineStep_0.itf.json"))]
#[case::fail_output(include_str!("../../../../formal/quint/traces/baseline_restoration_failOutputStep_0.itf.json"))]
#[case::output_failure(include_str!("../../../../formal/quint/traces/baseline_restoration_outputFailureStep_0.itf.json"))]
#[case::output_stop(include_str!("../../../../formal/quint/traces/baseline_restoration_outputStopStep_0.itf.json"))]
#[case::output_deadline(include_str!("../../../../formal/quint/traces/baseline_restoration_outputDeadlineStep_0.itf.json"))]
fn restoration_history_matches_public_transition(#[case] trace: &str) {
    let history = quint::states(trace);
    assert!(history.len() > 1);
    let ids = vec!["m2".to_owned(), "m1".to_owned()];
    let sample = RunSelection::ordered(
        ids.clone(),
        VerificationSelection::sample(2, VerificationSampling::new(100, 42, ids.clone()).unwrap())
            .unwrap(),
    )
    .unwrap();
    replay(
        &history,
        waiting_for_baseline_restoration_with_jobs(2),
        "phase",
    );
    replay(
        &history,
        baseline_restoration_for(explicit_selection(ids.clone())),
        "phase",
    );
    replay(
        &history,
        baseline_restoration_for(ordered_selection(ids)),
        "orderedPhase",
    );
    replay(&history, baseline_restoration_for(sample), "orderedPhase");
}
