#![cfg_attr(coverage_nightly, feature(coverage_attribute, stmt_expr_attributes))]
use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use hoimin_core::{
    AnalysisDiagnostic, AnalysisFinished, ByteSpan, CandidateLoaded, CandidateReadTarget,
    CandidateSpoolRef, CleanupFinished, CommandArg, DiskFailure, DiskObservation,
    DiskStopRequested, EffectFailed, EffectFailure, EffectId, FILESYSTEM_RESERVE_REACHED,
    IntegrityCheckpoint, MachineError, MutationApplied, MutationCandidate, MutationProfile,
    MutationStatus, MutationSummary, OriginalsVerified, OutputConfig, OutputEmitted, OutputEvent,
    PreflightCompleted, ProcessFinished, ProcessOutputState, ProcessTermination, RawRunConfig,
    RawRunLimits, ReadCandidate, RemainingBudgetObserved, ReportSequence, ReservationId,
    ResourceMode, ResultPersisted, RunConfig, RunEffect, RunEvent, RunFingerprint, RunPhase,
    RunSelection, RunState, SessionFinished, SessionLoadOutcome, SessionLoaded, SessionResumeRef,
    SessionStarted, StartRequested, StoredResult, StoredResultLoaded, TargetSlice, TargetsResolved,
    VerificationSelection, WorkerCreated, WorkerReset, transition,
};
use proptest::prelude::*;

#[path = "machine/lean_budget.rs"]
mod lean_budget;
#[path = "machine/lean_dispatch.rs"]
mod lean_dispatch;
#[path = "support/quint.rs"]
#[allow(dead_code)] // These public transition adapters read records and lists.
mod quint;
#[path = "machine/quint_admission.rs"]
mod quint_admission;
#[path = "machine/quint_analysis.rs"]
mod quint_analysis;
#[path = "machine/quint_baseline.rs"]
mod quint_baseline;
#[path = "machine/quint_copy_preflight.rs"]
mod quint_copy_preflight;
#[path = "machine/quint_explicit.rs"]
mod quint_explicit;
#[path = "machine/quint_finish_ack.rs"]
mod quint_finish_ack;
#[path = "machine/quint_integrity.rs"]
mod quint_integrity;
#[path = "machine/quint_ordered.rs"]
mod quint_ordered;
#[path = "machine/quint_ordered_drain.rs"]
mod quint_ordered_drain;
#[path = "machine/quint_process_result.rs"]
mod quint_process_result;
#[path = "machine/quint_resume.rs"]
mod quint_resume;
#[path = "machine/quint_session_startup.rs"]
mod quint_session_startup;
#[path = "machine/quint_spool.rs"]
mod quint_spool;
#[path = "machine/quint_verify_budget.rs"]
mod quint_verify_budget;
#[path = "machine/quint_worker_failure.rs"]
mod quint_worker_failure;
#[path = "machine/quint_worker_grant.rs"]
mod quint_worker_grant;
#[path = "support/top_budget.rs"]
mod top_budget;

#[test]
fn baseline_success_requires_owned_restoration_before_dispatch() {
    // Arrange.
    let (state, effects) = waiting_for_baseline();
    let baseline_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunBaseline(_))
    }));
    // Act.
    let (_, effects) = transition(
        state,
        RunEvent::BaselineFinished(process_finished(baseline_id, ProcessTermination::Exit(0))),
    )
    .unwrap();
    // Assert.
    assert!(
        effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::ResetWorker(reset) if reset.worker == 0))
    );
    assert!(!effects.iter().any(|effect| matches!(
        effect,
        RunEffect::AnalyzeFile(_)
            | RunEffect::ObserveRemainingBudget(_)
            | RunEffect::ApplyMutation(_)
            | RunEffect::RunMutant(_)
    )));
}

#[rstest::rstest]
#[case::processtermination_exit_0(ProcessTermination::Exit(0), RunPhase::BaselineRestoration)]
#[case::processtermination_exit_1(ProcessTermination::Exit(1), RunPhase::Finalize)]
fn baseline_output_ack_does_not_restart_followup_work(
    #[case] termination: ProcessTermination,
    #[case] expected_phase: RunPhase,
) {
    let (state, effects) = waiting_for_baseline();
    let baseline_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunBaseline(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::BaselineFinished(process_finished(baseline_id, termination)),
    )
    .unwrap();
    let id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(_))
    }));

    let (state, effects) =
        transition(state, RunEvent::OutputEmitted(OutputEmitted { id })).unwrap();

    assert_eq!(effects, Vec::new());
    assert_eq!(state.phase(), expected_phase);
}

#[rstest::rstest]
#[case::deadline_1(0)]
#[case::cancelled_2(1)]
#[case::disk_3(2)]
fn stop_while_run_start_is_pending_waits_for_replacement_ack(#[case] scenario_index: usize) {
    let (stop, _) = stop_cases().into_iter().nth(scenario_index).unwrap();

    let (state, effects) = waiting_for_preflight_with(fixture_config());
    let old_id = effects[0].id();

    let (state, effects) = transition(state, stop).unwrap();
    let replacement_id = effects[0].id();
    let late = transition(
        state.clone(),
        RunEvent::OutputEmitted(OutputEmitted { id: old_id }),
    );
    let (state, following) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: replacement_id }),
    )
    .unwrap();

    assert!(
        matches!(&effects[..], [RunEffect::EmitOutput(output)] if matches!(output.event, OutputEvent::RunStarted(_)))
    );
    assert!(matches!(late, Err(MachineError::RetiredEffect(id)) if id == old_id));
    let (state, following) = complete_disk_stop_diagnostic(state, following);
    assert_eq!(state.phase(), RunPhase::Finalize);
    assert!(matches!(&following[..], [RunEffect::VerifyOriginals(_)]));
}

#[rstest::rstest]
#[case::effectfailure_other_code_diagnostic_failed_into_message_fixture_i_1(0)]
#[case::effectfailure_reportio_operation_write_into_message_fixture_into_2(1)]
fn failed_diagnostic_continues_to_cleanup_without_another_diagnostic(
    #[case] scenario_index: usize,
) {
    let failure = [
        EffectFailure::Other {
            code: "diagnostic.failed".into(),
            message: "fixture".into(),
        },
        EffectFailure::ReportIo {
            operation: "write".into(),
            message: "fixture".into(),
        },
    ]
    .into_iter()
    .nth(scenario_index)
    .unwrap();

    let (state, effects) = waiting_for_analysis();
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(
            analysis_id,
            "analyzer.failed",
            "fixture",
        )),
    )
    .unwrap();
    let id = effects[0].id();

    let (state, effects) =
        transition(state, RunEvent::EffectFailed(EffectFailed { id, failure })).unwrap();

    assert_eq!(state.phase(), RunPhase::Cleaning);
    assert!(matches!(&effects[..], [RunEffect::Cleanup(_)]));
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(128))]

    #[test]
    fn final_output_completes_once_across_generated_stops_and_failure(
        stops_before in prop::collection::vec(0usize..3, 0..32),
        stops_after in prop::collection::vec(0usize..3, 0..32),
        failure in any::<bool>(),
    ) {
        let (mut state, effects) = waiting_for_final_report();
        let id = effects[0].id();
        let completion = [RunEvent::OutputEmitted(OutputEmitted { id }),
            RunEvent::EffectFailed(EffectFailed { id, failure: EffectFailure::ReportIo { operation: "write".into(), message: "fixture".into() } })][usize::from(failure)].clone();

        let mut produced = Vec::new();
        for index in stops_before {
            let (next, effects) = transition(state, stop_cases()[index].0.clone()).unwrap();
            state = next;
            produced.extend(effects);
        }
        let (mut state, effects) = transition(state, completion.clone()).unwrap();
        produced.extend(effects);
        for index in stops_after {
            let (next, effects) = transition(state, stop_cases()[index].0.clone()).unwrap();
            state = next;
            produced.extend(effects);
        }
        let duplicate = transition(state.clone(), completion);

        prop_assert!(produced.is_empty());
        prop_assert_eq!(state.phase(), RunPhase::Finished);
        prop_assert!(matches!(duplicate, Err(MachineError::DuplicateEffect(duplicate_id)) if duplicate_id == id));
    }
}

#[test]
fn all_workers_are_verified_once_before_baseline() {
    let mut raw = fixture_raw_config();
    raw.limits.jobs = 2;
    raw.limits.max_processes = 1;
    let (state, effects) = waiting_for_materialization_verification_with(
        RunConfig::try_from(raw)
            .unwrap()
            .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
            .unwrap(),
    );

    assert_eq!(state.phase(), RunPhase::MaterializationVerification);
    let [RunEffect::VerifyOriginals(verify)] = effects.as_slice() else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("expected one original verification, got {effects:?}") })(
                )
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("expected one original verification, got {effects:?}")
            }
        }
    };
    assert_eq!(verify.checkpoint, IntegrityCheckpoint::PostMaterialization);
    let verify_id = verify.id;

    let (state, effects) = transition(
        state,
        RunEvent::OriginalsVerified(OriginalsVerified {
            id: verify_id,
            checkpoint: IntegrityCheckpoint::PostMaterialization,
        }),
    )
    .unwrap();

    assert_eq!(state.phase(), RunPhase::Baseline);
    let [RunEffect::RunBaseline(baseline)] = effects.as_slice() else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("expected one baseline, got {effects:?}") })()
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("expected one baseline, got {effects:?}")
            }
        }
    };
    assert_eq!(baseline.limits.max_processes, 1);
}

#[test]
fn materialization_verification_rejects_a_mismatched_checkpoint() {
    let (state, effects) = waiting_for_materialization_verification_with(fixture_config());
    let [RunEffect::VerifyOriginals(verify)] = effects.as_slice() else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("expected one original verification, got {effects:?}") })(
                )
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("expected one original verification, got {effects:?}")
            }
        }
    };
    let verify_id = verify.id;

    let result = transition(
        state,
        RunEvent::OriginalsVerified(OriginalsVerified {
            id: verify_id,
            checkpoint: IntegrityCheckpoint::PreFinalReport,
        }),
    );

    assert!(result.is_err());
}

#[test]
fn baseline_success_requests_restoration_without_performing_io() {
    let (state, effects) = start_state();
    let resolve_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResolveTargets(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::TargetsResolved(TargetsResolved {
            id: resolve_id,
            targets: vec![TargetSlice {
                path: "src/calc.py".into(),
                lines: Vec::new(),
                symbols: Vec::new(),
            }],
        }),
    )
    .unwrap();
    let preflight_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::Preflight(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::PreflightCompleted(PreflightCompleted {
            id: preflight_id,
            per_worker_logical_bytes: 10,
            requested_workers: 1,
            aggregate_logical_bytes: 10,
            fingerprint: None,
        }),
    )
    .unwrap();
    let (state, effects) = complete_run_started(state, &effects);
    let worker_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::CreateWorker(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::WorkerCreated(WorkerCreated {
            id: worker_id,
            worker: 0,
            reservation_id: reservation_id(find_effect(&effects, |effect| {
                matches!(effect, RunEffect::CreateWorker(_))
            })),
        }),
    )
    .unwrap();
    let (state, effects) = complete_materialization_verification(state, &effects);
    let baseline_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunBaseline(_))
    }));
    let (next, effects) = transition(
        state,
        RunEvent::BaselineFinished(process_finished(baseline_id, ProcessTermination::Exit(0))),
    )
    .unwrap();

    assert_eq!(next.phase(), RunPhase::BaselineRestoration);
    assert!(
        effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::ResetWorker(_)))
    );
}

#[test]
fn top_verification_observes_budget_after_baseline_restoration() {
    let initial_state = RunState::with_selection(
        "run-1",
        fixture_config(),
        ordered_selection((1..=30).map(|id| format!("m{id}")).collect()),
        test_resource_control(),
    );
    let (state, effects) = waiting_for_baseline_from(initial_state);
    let baseline_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunBaseline(_))
    }));
    let mut baseline = process_finished(baseline_id, ProcessTermination::Exit(0));
    baseline.elapsed = Duration::from_secs(17);

    let (state, effects) = transition(state, RunEvent::BaselineFinished(baseline)).unwrap();

    assert_eq!(state.phase(), RunPhase::BaselineRestoration);
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::ObserveRemainingBudget(_)))
    );
    let (_, effects) = complete_baseline_restoration(state, &effects);

    assert_eq!(
        effects
            .iter()
            .filter(|effect| matches!(effect, RunEffect::ObserveRemainingBudget(_)))
            .count(),
        1
    );
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::AnalyzeFile(_)))
    );
}

#[test]
fn explicit_verification_skips_budget_observation() {
    let initial_state = RunState::with_selection(
        "run-1",
        fixture_config(),
        explicit_selection((1..=30).map(|id| format!("m{id}"))),
        test_resource_control(),
    );
    let (state, effects) = waiting_for_baseline_from(initial_state);
    let baseline_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunBaseline(_))
    }));

    let (state, effects) = transition(
        state,
        RunEvent::BaselineFinished(process_finished(baseline_id, ProcessTermination::Exit(0))),
    )
    .unwrap();
    let (_, effects) = complete_baseline_restoration(state, &effects);

    assert!(
        effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::AnalyzeFile(_)))
    );
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::ObserveRemainingBudget(_)))
    );
}

#[test]
fn ordinary_run_skips_budget_observation() {
    let (state, effects) = waiting_for_baseline();
    let baseline_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunBaseline(_))
    }));

    let (state, effects) = transition(
        state,
        RunEvent::BaselineFinished(process_finished(baseline_id, ProcessTermination::Exit(0))),
    )
    .unwrap();
    let (_, effects) = complete_baseline_restoration(state, &effects);

    assert!(
        effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::AnalyzeFile(_)))
    );
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::ObserveRemainingBudget(_)))
    );
}

#[test]
fn top_budget_shortfall_warns_before_requesting_analysis() {
    let (state, effects) = waiting_for_top_budget_observation();
    let observation_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ObserveRemainingBudget(_))
    }));
    let previous_exit = state.exit_code();

    let (state, effects) = transition(
        state,
        RunEvent::RemainingBudgetObserved(RemainingBudgetObserved {
            id: observation_id,
            remaining: Duration::from_secs(281),
        }),
    )
    .unwrap();

    let RunEffect::EmitOutput(output) = effects.first().unwrap() else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("shortfall must emit a diagnostic first") })()
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("shortfall must emit a diagnostic first")
            }
        }
    };
    let OutputEvent::Diagnostic(diagnostic) = &output.event else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("shortfall output must be diagnostic") })()
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("shortfall output must be diagnostic")
            }
        }
    };

    assert_eq!(diagnostic.code, "budget.projected_shortfall");
    for expected in [
        "selected=30",
        "jobs=1",
        "planned_total_timeout=300s",
        "baseline=17s",
        "effective_mutant_timeout=35s",
        "remaining=281s",
        "projected_capacity=1050s",
        "not a guaranteed failure",
        "create a new plan with increased --jobs and/or --total-timeout",
    ] {
        assert!(
            diagnostic.message.contains(expected),
            "missing {expected:?} from {:?}",
            diagnostic.message
        );
    }
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::AnalyzeFile(_)))
    );
    assert_eq!(state.exit_code(), previous_exit);

    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: output.id }),
    )
    .unwrap();
    assert!(
        effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::AnalyzeFile(_)))
    );
    assert_eq!(state.phase(), RunPhase::Analyze);
    assert_eq!(state.exit_code(), previous_exit);
}

#[test]
fn sufficient_top_budget_proceeds_directly_to_analysis() {
    let (state, effects) = waiting_for_top_budget_observation();
    let observation_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ObserveRemainingBudget(_))
    }));
    let previous_exit = state.exit_code();

    let (state, effects) = transition(
        state,
        RunEvent::RemainingBudgetObserved(RemainingBudgetObserved {
            id: observation_id,
            remaining: Duration::from_secs(1_050),
        }),
    )
    .unwrap();

    assert!(matches!(effects.as_slice(), [RunEffect::AnalyzeFile(_)]));
    assert_eq!(state.phase(), RunPhase::Analyze);
    assert_eq!(state.exit_code(), previous_exit);
}

#[test]
fn run_started_emits_normalized_focused_profile() {
    let state = RunState::new("run-1", focused_config(), test_resource_control());
    let (state, effects) = transition(state, RunEvent::StartRequested(StartRequested)).unwrap();
    let resolve_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResolveTargets(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::TargetsResolved(TargetsResolved {
            id: resolve_id,
            targets: vec![TargetSlice {
                path: "src/calc.py".into(),
                lines: Vec::new(),
                symbols: Vec::new(),
            }],
        }),
    )
    .unwrap();
    let preflight_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::Preflight(_))
    }));
    let (_, effects) = transition(
        state,
        RunEvent::PreflightCompleted(PreflightCompleted {
            id: preflight_id,
            per_worker_logical_bytes: 10,
            requested_workers: 1,
            aggregate_logical_bytes: 10,
            fingerprint: None,
        }),
    )
    .unwrap();

    let RunEffect::EmitOutput(output) = effects.first().unwrap() else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let OutputEvent::RunStarted(run_started) = &output.event else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };

    assert_eq!(
        run_started.normalized_config.as_ref().unwrap().profile,
        MutationProfile::Focused
    );
}

#[test]
fn baseline_failure_runs_no_mutants_and_selects_exit_three() {
    let (state, effects) = waiting_for_baseline();
    let baseline_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunBaseline(_))
    }));
    let (next, effects) = transition(
        state,
        RunEvent::BaselineFinished(process_finished(baseline_id, ProcessTermination::Exit(1))),
    )
    .unwrap();

    assert_eq!(next.phase(), RunPhase::Finalize);
    assert_eq!(next.exit_code(), 3);
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::RunMutant(_) | RunEffect::ResetWorker(_)))
    );
}

#[test]
fn empty_candidate_spool_finishes_with_null_score() {
    let (state, effects) = waiting_for_analysis();
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (next, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "empty".to_owned(),
                records: 0,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();

    assert_eq!(next.phase(), RunPhase::Finalize);
    assert_eq!(next.summary(), &MutationSummary::default());
    assert_eq!(next.exit_code(), 0);
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::RunMutant(_)))
    );
}

#[test]
#[expect(
    clippy::too_many_lines,
    reason = "stable/nightly failure-only fallbacks keep coverage exclusions local to assertions"
)]
fn analyzer_diagnostic_is_emitted_before_incomplete_finalization() {
    let (state, effects) = waiting_for_analysis();
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));

    let (state, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "empty".to_owned(),
                records: 0,
            }),
            truncated: false,
            diagnostics: vec![
                AnalysisDiagnostic {
                    code: "analyzer.invalid_syntax".to_owned(),
                    message: "pkg/broken.py: source could not be parsed".to_owned(),
                },
                AnalysisDiagnostic {
                    code: "analyzer.unsupported_syntax".to_owned(),
                    message: "pkg/future.py: syntax is not supported".to_owned(),
                },
            ],
        }),
    )
    .unwrap();

    assert_eq!(effects.len(), 1);
    let RunEffect::EmitOutput(output) = &effects[0] else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("analyzer warning must be emitted before finalization") })(
                )
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("analyzer warning must be emitted before finalization")
            }
        }
    };
    let OutputEvent::Diagnostic(diagnostic) = &output.event else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("analyzer warning must use diagnostic output") })()
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("analyzer warning must use diagnostic output")
            }
        }
    };
    assert_eq!(diagnostic.level, "warning");
    assert_eq!(diagnostic.code, "analyzer.invalid_syntax");
    assert_eq!(
        diagnostic.message,
        "pkg/broken.py: source could not be parsed"
    );
    assert_eq!(state.phase(), RunPhase::Analyze);
    assert_eq!(state.exit_code(), 4);

    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: output.id }),
    )
    .unwrap();

    assert_eq!(effects.len(), 1);
    let RunEffect::EmitOutput(output) = &effects[0] else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("the next analyzer warning must precede finalization") })(
                )
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("the next analyzer warning must precede finalization")
            }
        }
    };
    let OutputEvent::Diagnostic(diagnostic) = &output.event else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("the next analyzer warning must use diagnostic output") })(
                )
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("the next analyzer warning must use diagnostic output")
            }
        }
    };
    assert_eq!(diagnostic.level, "warning");
    assert_eq!(diagnostic.code, "analyzer.unsupported_syntax");
    assert_eq!(diagnostic.message, "pkg/future.py: syntax is not supported");
    assert_eq!(state.phase(), RunPhase::Analyze);
    assert_eq!(state.exit_code(), 4);

    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: output.id }),
    )
    .unwrap();

    assert_eq!(state.phase(), RunPhase::Finalize);
    assert_eq!(state.exit_code(), 4);
    assert!(
        effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::VerifyOriginals(_)))
    );
}

#[test]
fn pending_effects_reject_unknown_duplicate_and_wrong_completion_kind() {
    let (state, effects) = start_state();
    let resolve_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResolveTargets(_))
    }));
    let unknown = transition(
        state.clone(),
        RunEvent::OutputEmitted(OutputEmitted { id: EffectId(999) }),
    )
    .unwrap_err();

    assert_eq!(unknown.code(), "machine.effect.unknown");

    let wrong = transition(
        state.clone(),
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: resolve_id,
            spool: None,
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap_err();
    assert_eq!(wrong.code(), "machine.effect.wrong_completion");

    let completed = TargetsResolved {
        id: resolve_id,
        targets: Vec::new(),
    };
    let (state, _) = transition(state, RunEvent::TargetsResolved(completed.clone())).unwrap();
    let duplicate = transition(state, RunEvent::TargetsResolved(completed)).unwrap_err();
    assert_eq!(duplicate.code(), "machine.effect.duplicate");
}

#[test]
fn retired_late_completion_is_distinct_from_a_true_duplicate() {
    let (state, effects) = waiting_for_candidate();
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let completed = CandidateLoaded {
        id: read_id,
        worker: 0,
        candidate: Some(fixture_candidate(1)),
    };
    let (state, effects) = transition(state, RunEvent::CandidateLoaded(completed.clone())).unwrap();
    let duplicate = transition(state.clone(), RunEvent::CandidateLoaded(completed)).unwrap_err();

    assert_eq!(duplicate.code(), "machine.effect.duplicate");

    let apply_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }));
    let (stopped, _) = transition(state, RunEvent::CancellationRequested).unwrap();
    assert!(stopped.is_effect_retired(apply_id));
    let retired = transition(
        stopped,
        RunEvent::MutationApplied(MutationApplied {
            id: apply_id,
            worker: 0,
        }),
    )
    .unwrap_err();
    assert_eq!(retired.code(), "machine.effect.retired");
}

fn stop_cases() -> [(RunEvent, i32); 3] {
    [
        (RunEvent::DeadlineReached, 4),
        (RunEvent::CancellationRequested, 130),
        (disk_stop(1024), 2),
    ]
}

fn disk_stop(available_bytes: u64) -> RunEvent {
    RunEvent::DiskStopRequested(DiskStopRequested {
        failure: DiskFailure {
            reason: hoimin_core::DiskFailureReason::FilesystemReserveReached(DiskObservation {
                owned_bytes: 4096,
                available_bytes,
                measured_in: Duration::from_millis(7),
            }),
            secondary: Vec::new(),
        },
    })
}

fn complete_disk_stop_diagnostic(
    state: RunState,
    effects: Vec<RunEffect>,
) -> (RunState, Vec<RunEffect>) {
    if let [RunEffect::EmitOutput(output)] = effects.as_slice()
        && matches!(&output.event, OutputEvent::Diagnostic(diagnostic) if diagnostic.code == FILESYSTEM_RESERVE_REACHED)
    {
        let id = output.id;
        transition(state, RunEvent::OutputEmitted(OutputEmitted { id })).unwrap()
    } else {
        (state, effects)
    }
}

#[rstest::rstest]
#[case::before_preflight_1(0)]
#[case::creating_workers_2(1)]
#[case::baseline_3(2)]
#[case::baseline_restoration_4(3)]
#[case::running_mutant_5(4)]
#[case::persisting_result_6(5)]
#[case::delivering_result_7(6)]
fn stop_causes_preserve_exit_policy_at_each_work_boundary(
    #[case] scenario_index: usize,
    #[values(0, 1, 2)] nested_scenario_index: usize,
) {
    type PendingBoundary = fn(&RunEffect) -> bool;
    let boundaries: [(&str, PendingBoundary); 7] = [
        ("before preflight", |effect| {
            matches!(effect, RunEffect::ResolveTargets(_))
        }),
        ("creating workers", |effect| {
            matches!(effect, RunEffect::CreateWorker(_))
        }),
        ("baseline", |effect| {
            matches!(effect, RunEffect::RunBaseline(_))
        }),
        ("baseline restoration", |effect| {
            matches!(effect, RunEffect::ResetWorker(_))
        }),
        ("running mutant", |effect| {
            matches!(effect, RunEffect::RunMutant(_))
        }),
        ("persisting result", |effect| {
            matches!(effect, RunEffect::PersistResult(_))
        }),
        ("delivering result", |effect| {
            matches!(effect,
            RunEffect::EmitOutput(output) if matches!(output.event, OutputEvent::MutantFinished(_)))
        }),
    ];

    let (boundary, pending) = boundaries.into_iter().nth(scenario_index).unwrap();

    let (stop, expected_exit) = stop_cases().into_iter().nth(nested_scenario_index).unwrap();

    // Arrange: use real transitions to reach each acknowledgement boundary.
    let mut harness = ScheduleHarness::new(3, 2, ScheduleFilter::All, true, vec![0]);
    harness.complete_until(pending);
    let applied_before_stop = harness.apply_mutation_count;

    // Act: drain all remaining completions after the stop.
    harness.stop(stop);
    let finished = harness.finish(&[]);

    // Assert: cause-specific policy survives the common shutdown routing.
    assert_eq!(finished.state.exit_code(), expected_exit, "{boundary}");
    assert_eq!(
        finished.apply_mutation_count, applied_before_stop,
        "{boundary}"
    );
}

#[test]
fn repeated_disk_stop_preserves_the_first_observation() {
    let (state, _) = waiting_for_baseline();
    let (state, _) = transition(state, disk_stop(1024)).unwrap();
    let first = state.disk_summary().stop.clone();

    assert_eq!(
        first
            .as_ref()
            .expect("first disk stop recorded")
            .available_bytes,
        Some(1024)
    );

    let (stopped, _) = transition(state, disk_stop(512)).unwrap();

    // the second stop does not replace the original evidence.
    assert_eq!(stopped.disk_summary().stop, first);
}

#[rstest::rstest]
#[case::runevent_deadlinereached(RunEvent::DeadlineReached, 4)]
#[case::runevent_cancellationrequested(RunEvent::CancellationRequested, 130)]
fn deadline_and_cancellation_stop_scheduling_new_mutants(
    #[case] event: RunEvent,
    #[case] exit_code: i32,
) {
    let (state, _) = waiting_for_baseline();
    let (next, effects) = transition(state, event).unwrap();

    assert_eq!(next.phase(), RunPhase::Finalize);
    assert_eq!(next.exit_code(), exit_code);
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::RunMutant(_)))
    );
}

#[test]
fn disk_stop_is_a_global_infrastructure_stop_before_new_mutant_dispatch() {
    let (state, _) = waiting_for_baseline();
    let failure = DiskFailure {
        reason: hoimin_core::DiskFailureReason::FilesystemReserveReached(DiskObservation {
            owned_bytes: 4096,
            available_bytes: 1024,
            measured_in: Duration::from_millis(7),
        }),
        secondary: Vec::new(),
    };

    let (next, effects) = transition(
        state,
        RunEvent::DiskStopRequested(DiskStopRequested { failure }),
    )
    .unwrap();

    let (next, effects) = complete_disk_stop_diagnostic(next, effects);
    assert_eq!(next.phase(), RunPhase::Finalize);
    assert_eq!(next.exit_code(), 2);
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::RunMutant(_)))
    );

    let followup = effect_id(effects.first().expect("post-stop reporting effect"));
    let (next, effects) = transition(
        next,
        RunEvent::EffectFailed(EffectFailed::other(
            followup,
            "process.resource.close",
            "close failed after disk stop",
        )),
    )
    .unwrap();
    let second_followup = effect_id(effects.first().expect("second post-stop effect"));
    let (next, _) = transition(
        next,
        RunEvent::EffectFailed(EffectFailed::other(
            second_followup,
            "process.resource.close",
            "second close failed after disk stop",
        )),
    )
    .unwrap();
    let stop = next
        .disk_summary()
        .stop
        .as_ref()
        .expect("disk primary stop");
    assert_eq!(stop.code, FILESYSTEM_RESERVE_REACHED);
    assert!(stop.secondary.iter().any(|secondary| {
        secondary.code() == "process.resource.close"
            && matches!(
                secondary,
                hoimin_core::DiskSecondary::Error { message, .. }
                    if message == "close failed after disk stop"
            )
    }));
    assert!(stop.secondary.iter().any(|secondary| {
        secondary.code() == "process.resource.close"
            && matches!(
                secondary,
                hoimin_core::DiskSecondary::Error { message, .. }
                    if message == "second close failed after disk stop"
            )
    }));
}

#[test]
fn lean_oracle_regression_cleanup_is_emitted_once() {
    let (state, _) = start_state();
    let (state, effects) = transition(state, RunEvent::CancellationRequested).unwrap();
    let started_id = effect_id(find_effect(&effects, |effect| {
        matches!(
            effect,
            RunEffect::EmitOutput(value) if matches!(&value.event, OutputEvent::RunStarted(_))
        )
    }));
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: started_id }),
    )
    .unwrap();
    let cleanup_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::Cleanup(_))
    }));

    let (state, effects) = transition(state, RunEvent::DeadlineReached).unwrap();

    // pins: lean oracle cleanup_is_emitted_once
    assert_eq!(effects, Vec::new());
    assert_eq!(state.phase(), RunPhase::Cleaning);
    assert!(state.is_effect_pending(cleanup_id));
    assert!(!state.is_effect_retired(cleanup_id));
}

#[rstest::rstest]
#[case::deadline(RunEvent::DeadlineReached, 0, None)]
#[case::cancelled(RunEvent::CancellationRequested, 0, None)]
#[case::measured_disk(disk_stop(1024), 2, Some(FILESYSTEM_RESERVE_REACHED))]
fn stop_signals_preserve_cleanup_and_report_measured_disk_stops(
    #[case] stop: RunEvent,
    #[case] expected_exit: i32,
    #[case] expected_disk_code: Option<&str>,
) {
    let (state, cleanup) = waiting_for_successful_cleanup();

    assert_eq!(state.phase(), RunPhase::Cleaning);
    assert_eq!(state.exit_code(), 0);

    let (state, effects) = transition(state, stop).unwrap();

    assert_eq!(effects, Vec::new());
    assert_eq!(state.phase(), RunPhase::Cleaning);
    assert_eq!(state.exit_code(), expected_exit);
    assert!(state.is_effect_pending(cleanup.id));
    assert!(!state.is_effect_retired(cleanup.id));

    let (state, effects) = transition(
        state,
        RunEvent::CleanupFinished(CleanupFinished {
            id: cleanup.id,
            released_reservations: cleanup.reservations,
        }),
    )
    .unwrap();
    assert_eq!(state.phase(), RunPhase::Finalize);
    assert!(effects.iter().any(|effect| {
        matches!(
            effect,
            RunEffect::EmitOutput(value)
                if matches!(
                    &value.event,
                    OutputEvent::RunFinished(summary)
                        if summary.exit_code == expected_exit
                            && summary.complete == (expected_exit == 0)
                            && summary.disk.stop.as_ref().map(|stop| stop.code.as_str())
                                == expected_disk_code
                )
        )
    }));
}

#[rstest::rstest]
#[case::deadline_1(0)]
#[case::cancelled_2(1)]
#[case::disk_3(2)]
fn stop_signals_do_not_reopen_a_pending_final_report(#[case] scenario_index: usize) {
    let (stop, _) = stop_cases().into_iter().nth(scenario_index).unwrap();

    let (state, effects) = waiting_for_final_report();
    let finished_id = effect_id(find_effect(&effects, |effect| {
        matches!(
            effect,
            RunEffect::EmitOutput(value)
                if matches!(&value.event, OutputEvent::RunFinished(_))
        )
    }));
    let original_exit = state.exit_code();

    let (state, effects) = transition(state, stop).unwrap();

    assert_eq!(effects, Vec::new());
    assert_eq!(state.phase(), RunPhase::Finalize);
    assert_eq!(state.exit_code(), original_exit);
    assert!(!state.is_effect_retired(finished_id));

    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: finished_id }),
    )
    .unwrap();
    assert_eq!(effects, Vec::new());
    assert_eq!(state.phase(), RunPhase::Finished);
    assert_eq!(state.exit_code(), original_exit);
}

#[rstest::rstest]
#[case::deadline_1(0)]
#[case::cancelled_2(1)]
#[case::disk_3(2)]
fn stop_signals_do_not_reopen_a_finished_run(#[case] scenario_index: usize) {
    let (stop, _) = stop_cases().into_iter().nth(scenario_index).unwrap();

    let (state, effects) = waiting_for_final_report();
    let finished_id = effect_id(find_effect(&effects, |effect| {
        matches!(
            effect,
            RunEffect::EmitOutput(value)
                if matches!(&value.event, OutputEvent::RunFinished(_))
        )
    }));
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: finished_id }),
    )
    .unwrap();

    assert_eq!(effects, Vec::new());
    assert_eq!(state.phase(), RunPhase::Finished);
    let original_exit = state.exit_code();

    let (state, effects) = transition(state, stop).unwrap();

    assert_eq!(effects, Vec::new());
    assert_eq!(state.phase(), RunPhase::Finished);
    assert_eq!(state.exit_code(), original_exit);
}

#[rstest::rstest]
#[case::disabled_1(0)]
#[case::fresh_2(1)]
#[case::resume_3(2)]
fn deadline_before_preflight_still_emits_a_complete_report_before_cleanup(
    #[case] scenario_index: usize,
) {
    let (case, config) = [
        ("disabled", fixture_config()),
        ("fresh", fixture_session_config(false)),
        ("resume", fixture_session_config(true)),
    ]
    .into_iter()
    .nth(scenario_index)
    .unwrap();

    // Arrange: stop before preflight can supply fingerprint evidence.
    let (state, mut all_effects) = transition(
        RunState::new("run-1", config, test_resource_control()),
        RunEvent::StartRequested(StartRequested),
    )
    .unwrap();
    // Act: request the deadline stop and acknowledge the reporting and cleanup effects.
    let (state, effects) = transition(state, RunEvent::DeadlineReached).unwrap();
    all_effects.extend(effects.clone());
    let started_id = effect_id(find_effect(
        &effects,
        |effect| matches!(effect, RunEffect::EmitOutput(value) if matches!(&value.event, OutputEvent::RunStarted(_))),
    ));
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: started_id }),
    )
    .unwrap();
    all_effects.extend(effects.clone());
    let cleanup = find_effect(&effects, |effect| matches!(effect, RunEffect::Cleanup(_)));
    let RunEffect::Cleanup(cleanup) = cleanup else {
        unreachable!()
    };
    let (state, effects) = transition(
        state,
        RunEvent::CleanupFinished(CleanupFinished {
            id: cleanup.id,
            released_reservations: cleanup.reservations.clone(),
        }),
    )
    .unwrap();

    all_effects.extend(effects.clone());

    // Assert: the complete stop report never begins or loads a session.
    assert_eq!(state.exit_code(), 4, "{case}");
    assert!(effects.iter().any(|effect| matches!(
        effect,
        RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::RunFinished(_))
    )));
    assert!(
        !all_effects.iter().any(|effect| matches!(
            effect,
            RunEffect::CreateWorker(_) | RunEffect::BeginSession(_) | RunEffect::LoadSession(_)
        )),
        "{case}"
    );
}

#[test]
fn cancellation_flushes_active_and_remaining_candidates_as_not_run() {
    let (state, effects) = waiting_for_analysis();
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "cancel-drain".to_owned(),
                records: 3,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (state, _) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(fixture_candidate(1)),
        }),
    )
    .unwrap();
    let (mut state, mut effects) = transition(state, RunEvent::CancellationRequested).unwrap();

    (state, effects) = finish_not_run_candidate(state, &effects, 1);

    for sequence in 2..=3 {
        let read = find_effect(&effects, |effect| {
            matches!(effect, RunEffect::ReadCandidate(_))
        });

        assert!(matches!(
            read,
            RunEffect::ReadCandidate(ReadCandidate {
                target: CandidateReadTarget::Next,
                ..
            })
        ));
        let read_id = effect_id(read);
        (state, effects) = transition(
            state,
            RunEvent::CandidateLoaded(CandidateLoaded {
                id: read_id,
                worker: 0,
                candidate: Some(fixture_candidate(sequence)),
            }),
        )
        .unwrap();
        (state, effects) = finish_not_run_candidate(state, &effects, sequence);
    }

    let read = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    });
    assert!(matches!(
        read,
        RunEffect::ReadCandidate(ReadCandidate {
            target: CandidateReadTarget::Next,
            ..
        })
    ));
    let read_id = effect_id(read);
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: None,
        }),
    )
    .unwrap();
    assert_eq!(state.phase(), RunPhase::Finalize);
    assert_eq!(state.exit_code(), 130);
    assert!(
        effects
            .iter()
            .any(|effect| { matches!(effect, RunEffect::VerifyOriginals(_)) })
    );
}

#[test]
fn one_active_candidate_is_applied_classified_and_reported() {
    let (state, effects) = waiting_for_candidate();

    assert!(matches!(
        find_effect(&effects, |effect| matches!(
            effect,
            RunEffect::ReadCandidate(_)
        )),
        RunEffect::ReadCandidate(ReadCandidate {
            target: CandidateReadTarget::Next,
            ..
        })
    ));
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let candidate = fixture_candidate(1);
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(candidate.clone()),
        }),
    )
    .unwrap();
    let apply_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutationApplied(MutationApplied {
            id: apply_id,
            worker: 0,
        }),
    )
    .unwrap();
    let (state, effects) = complete_mutant_started(state, &effects);
    let mutant_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunMutant(_))
    }));
    let (next, effects) = transition(
        state,
        RunEvent::MutantFinished(process_finished(mutant_id, ProcessTermination::Exit(1))),
    )
    .unwrap();

    assert_eq!(next.summary().killed, 1);
    assert!(effects.iter().any(|effect| matches!(
        effect,
        RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::MutantFinished(value)
                if value.outcome.status() == MutationStatus::Killed && value.candidate == candidate)
    )));
}

#[test]
#[allow(
    clippy::too_many_lines,
    reason = "the filtered candidate lifecycle verifies each ordered state-machine transition"
)]
fn candidate_filter_skips_unrequested_candidates() {
    let first = fixture_candidate(1);
    let second = fixture_candidate(2);
    let (state, effects) = waiting_for_filtered_analysis(BTreeSet::from([second.id.clone()]));
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "filtered".to_owned(),
                records: 2,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();
    let first_read = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));

    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: first_read,
            worker: 0,
            candidate: Some(first),
        }),
    )
    .unwrap();

    assert!(
        effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::ReadCandidate(_)))
    );
    assert!(!effects.iter().any(|effect| matches!(
        effect,
        RunEffect::ApplyMutation(_) | RunEffect::RunMutant(_) | RunEffect::EmitOutput(_)
    )));

    let second_read = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: second_read,
            worker: 0,
            candidate: Some(second.clone()),
        }),
    )
    .unwrap();

    assert!(
        effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::ApplyMutation(_)))
    );

    let apply_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutationApplied(MutationApplied {
            id: apply_id,
            worker: 0,
        }),
    )
    .unwrap();
    let started = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::MutantStarted(event) if event.mutant_id == second.id))
    });
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted {
            id: effect_id(started),
        }),
    )
    .unwrap();
    let mutant_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunMutant(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutantFinished(process_finished(mutant_id, ProcessTermination::Exit(1))),
    )
    .unwrap();
    let finished = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::MutantFinished(event) if event.candidate.id == second.id))
    });
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted {
            id: effect_id(finished),
        }),
    )
    .unwrap();
    let reset_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResetWorker(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::WorkerReset(WorkerReset {
            id: reset_id,
            worker: 0,
        }),
    )
    .unwrap();
    let final_read = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (state, _) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: final_read,
            worker: 0,
            candidate: None,
        }),
    )
    .unwrap();
    assert_eq!(state.summary().killed, 1);
    assert_eq!(state.summary().not_run, 0);
}

#[test]
fn explicit_candidate_filter_rejects_an_empty_spool() {
    let missing = fixture_candidate(1);
    let (state, effects) = waiting_for_filtered_analysis(BTreeSet::from([missing.id.clone()]));
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));

    let error = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "empty-explicit".to_owned(),
                records: 0,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap_err();

    assert_eq!(error, MachineError::SelectedCandidateMissing(missing.id));
}

#[test]
fn ordered_candidate_filter_rejects_an_empty_spool() {
    let requested = fixture_candidate(1);
    let requested_id = requested.id.clone();
    let (state, effects) = waiting_for_ordered_analysis(vec![requested.id]);
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));

    let error = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "empty-ordered".to_owned(),
                records: 0,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap_err();

    assert_eq!(error, MachineError::SelectedCandidateMissing(requested_id));
}

#[test]
fn ordered_candidate_filter_rejects_missing_after_partial_match() {
    let first = fixture_candidate(1);
    let second = fixture_candidate(2);
    let (state, effects) = waiting_for_ordered_analysis(vec![first.id.clone(), second.id.clone()]);
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "partial-ordered".to_owned(),
                records: 1,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();
    let RunEffect::ReadCandidate(read) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read.id,
            worker: read.worker,
            candidate: Some(first),
        }),
    )
    .unwrap();
    let RunEffect::ReadCandidate(eof) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };

    let error = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: eof.id,
            worker: eof.worker,
            candidate: None,
        }),
    )
    .unwrap_err();

    assert_eq!(error, MachineError::SelectedCandidateMissing(second.id));
}

#[test]
fn ordered_candidate_filter_marks_truncated_analysis_incomplete_but_replays() {
    let requested = fixture_candidate(1);
    let (state, effects) = waiting_for_ordered_analysis(vec![requested.id]);
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));

    let (state, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "truncated-ordered".to_owned(),
                records: 1,
            }),
            truncated: true,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();

    assert_eq!(state.phase(), RunPhase::Mutants);
    assert!(
        effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::ReadCandidate(_)))
    );
    assert_eq!(state.exit_code(), 4);
}

#[test]
fn explicit_candidate_filter_rejects_missing_selected_candidate() {
    let first = fixture_candidate(1);
    let second = fixture_candidate(2);
    let (state, effects) = waiting_for_filtered_analysis(BTreeSet::from([second.id.clone()]));
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "missing-explicit".to_owned(),
                records: 1,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(first),
        }),
    )
    .unwrap();
    let eof_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));

    let error = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: eof_id,
            worker: 0,
            candidate: None,
        }),
    )
    .unwrap_err();

    assert_eq!(error, MachineError::SelectedCandidateMissing(second.id));
}

#[test]
fn explicit_candidate_filter_rejects_missing_after_partial_match() {
    let first = fixture_candidate(1);
    let second = fixture_candidate(2);
    let (state, effects) =
        waiting_for_filtered_analysis(BTreeSet::from([first.id.clone(), second.id.clone()]));
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "partial-explicit".to_owned(),
                records: 1,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(first.clone()),
        }),
    )
    .unwrap();
    let (state, effects) = complete_killed_candidate(state, &effects, &first.id);

    assert_eq!(state.summary().killed, 1);
    assert_eq!(state.summary().not_run, 0);
    let eof_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));

    let error = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: eof_id,
            worker: 0,
            candidate: None,
        }),
    )
    .unwrap_err();

    assert_eq!(error, MachineError::SelectedCandidateMissing(second.id));
}

#[test]
fn ordered_candidate_filter_defers_and_preserves_requested_order() {
    let first = fixture_candidate(1);
    let second = fixture_candidate(2);
    let third = fixture_candidate(3);
    let (state, effects) = waiting_for_ordered_analysis(vec![third.id.clone(), first.id.clone()]);
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (mut state, mut effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "ordered".to_owned(),
                records: 3,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();

    for candidate in [first.clone(), second, third.clone()] {
        let read_id = effect_id(find_effect(&effects, |effect| {
            matches!(effect, RunEffect::ReadCandidate(_))
        }));
        (state, effects) = transition(
            state,
            RunEvent::CandidateLoaded(CandidateLoaded {
                id: read_id,
                worker: 0,
                candidate: Some(candidate),
            }),
        )
        .unwrap();

        assert!(!effects.iter().any(|effect| {
            matches!(
                effect,
                RunEffect::ApplyMutation(_) | RunEffect::RunMutant(_) | RunEffect::EmitOutput(_)
            )
        }));
    }

    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: None,
        }),
    )
    .unwrap();
    let (state, effects) = complete_indexed_candidate(state, &effects, &third);
    let apply_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }));
    let (_, effects) = transition(
        state,
        RunEvent::MutationApplied(MutationApplied {
            id: apply_id,
            worker: 0,
        }),
    )
    .unwrap();
    assert!(effects.iter().any(|effect| {
        matches!(
            effect,
            RunEffect::EmitOutput(value)
                if matches!(
                    &value.event,
                    OutputEvent::MutantStarted(started) if started.mutant_id == third.id
                )
        )
    }));
}

#[test]
fn ordered_candidate_cancellation_drains_remaining_candidates_in_requested_order() {
    let first = fixture_candidate(1);
    let second = fixture_candidate(2);
    let third = fixture_candidate(3);
    let (state, effects) = waiting_for_ordered_analysis(vec![third.id.clone(), first.id.clone()]);
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (mut state, mut effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "ordered-cancel".to_owned(),
                records: 3,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();
    for candidate in [first.clone(), second, third.clone()] {
        let read_id = effect_id(find_effect(&effects, |effect| {
            matches!(effect, RunEffect::ReadCandidate(_))
        }));
        (state, effects) = transition(
            state,
            RunEvent::CandidateLoaded(CandidateLoaded {
                id: read_id,
                worker: 0,
                candidate: Some(candidate),
            }),
        )
        .unwrap();
    }
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    (state, _) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: None,
        }),
    )
    .unwrap();

    (state, effects) = transition(state, RunEvent::CancellationRequested).unwrap();
    (state, effects) = complete_indexed_candidate(state, &effects, &third);
    assert_mutant_started_id(&effects, &third.id);
    (state, effects) = complete_mutant_started(state, &effects);
    let finished_id = effect_id(find_effect(&effects, |effect| {
        matches!(
            effect,
            RunEffect::EmitOutput(value)
                if matches!(
                    &value.event,
                    OutputEvent::MutantFinished(finished)
                        if finished.candidate.id == third.id
                )
        )
    }));
    (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: finished_id }),
    )
    .unwrap();
    (_, effects) = complete_indexed_candidate(state, &effects, &first);
    assert_mutant_started_id(&effects, &first.id);
}

#[test]
fn ordered_candidate_cancellation_mid_collection_drains_discovered_selection_without_resuming_reads()
 {
    assert_ordered_mid_collection_stop(RunEvent::CancellationRequested, 130);
}

#[test]
fn ordered_candidate_deadline_mid_collection_drains_discovered_selection_without_resuming_reads() {
    assert_ordered_mid_collection_stop(RunEvent::DeadlineReached, 4);
}

#[allow(
    clippy::too_many_lines,
    reason = "the driver verifies the complete interrupted ordered-report lifecycle"
)]
fn assert_ordered_mid_collection_stop(stop: RunEvent, expected_exit_code: i32) {
    let first = fixture_candidate(1);
    let second = fixture_candidate(2);
    let third = fixture_candidate(3);
    let fourth = fixture_candidate(4);
    let requested = vec![
        third.id.clone(),
        first.id.clone(),
        third.id.clone(),
        fourth.id.clone(),
        first.id.clone(),
    ];
    let (state, effects) = waiting_for_ordered_analysis_with_jobs(requested, 3);
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (mut state, mut effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "ordered-mid-collection-stop".to_owned(),
                records: 4,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();

    for candidate in [first.clone(), second, third.clone()] {
        let RunEffect::ReadCandidate(read) = find_effect(&effects, |effect| {
            matches!(effect, RunEffect::ReadCandidate(_))
        }) else {
            {
                // Test failure reporting only; a passing scenario cannot execute this expression.
                #[cfg(coverage_nightly)]
                {
                    (#[coverage(off)]
                    || -> ! { unreachable!() })()
                }
                #[cfg(not(coverage_nightly))]
                {
                    unreachable!()
                }
            }
        };
        (state, effects) = transition(
            state,
            RunEvent::CandidateLoaded(CandidateLoaded {
                id: read.id,
                worker: read.worker,
                candidate: Some(candidate),
            }),
        )
        .unwrap();
    }
    let RunEffect::ReadCandidate(in_flight_read) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let in_flight_read = in_flight_read.clone();

    (state, effects) = transition(state, stop).unwrap();
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::ReadCandidate(read)
                if read.target == CandidateReadTarget::Next))
    );

    let retired = transition(
        state.clone(),
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: in_flight_read.id,
            worker: in_flight_read.worker,
            candidate: Some(fourth.clone()),
        }),
    )
    .unwrap_err();
    assert_eq!(retired, MachineError::RetiredEffect(in_flight_read.id));

    let mut reported = Vec::new();
    for expected in [&third, &first] {
        (state, effects) = complete_indexed_candidate(state, &effects, expected);
        assert_mutant_started_id(&effects, &expected.id);
        (state, effects) = complete_mutant_started(state, &effects);
        let RunEffect::EmitOutput(finished) = find_effect(&effects, |effect| {
            matches!(effect, RunEffect::EmitOutput(value)
                if matches!(&value.event, OutputEvent::MutantFinished(event)
                    if event.outcome.status() == MutationStatus::NotRun))
        }) else {
            {
                // Test failure reporting only; a passing scenario cannot execute this expression.
                #[cfg(coverage_nightly)]
                {
                    (#[coverage(off)]
                    || -> ! { unreachable!() })()
                }
                #[cfg(not(coverage_nightly))]
                {
                    unreachable!()
                }
            }
        };
        let OutputEvent::MutantFinished(result) = &finished.event else {
            {
                // Test failure reporting only; a passing scenario cannot execute this expression.
                #[cfg(coverage_nightly)]
                {
                    (#[coverage(off)]
                    || -> ! { unreachable!() })()
                }
                #[cfg(not(coverage_nightly))]
                {
                    unreachable!()
                }
            }
        };
        assert_eq!(result.candidate.id, expected.id);
        reported.push(result.candidate.id.clone());
        (state, effects) = transition(
            state,
            RunEvent::OutputEmitted(OutputEmitted { id: finished.id }),
        )
        .unwrap();
        assert!(
            !effects
                .iter()
                .any(|effect| matches!(effect, RunEffect::ReadCandidate(read)
                    if read.target == CandidateReadTarget::Next))
        );
    }
    assert_eq!(reported, vec![third.id, first.id]);
    assert!(!reported.contains(&fourth.id));

    let RunEffect::VerifyOriginals(verify) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::VerifyOriginals(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let (state, effects) = transition(
        state,
        RunEvent::OriginalsVerified(OriginalsVerified {
            id: verify.id,
            checkpoint: verify.checkpoint,
        }),
    )
    .unwrap();
    let RunEffect::Cleanup(cleanup) =
        find_effect(&effects, |effect| matches!(effect, RunEffect::Cleanup(_)))
    else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let (state, effects) = transition(
        state,
        RunEvent::CleanupFinished(CleanupFinished {
            id: cleanup.id,
            released_reservations: cleanup.reservations.clone(),
        }),
    )
    .unwrap();
    let reports: Vec<_> = effects.iter().filter_map(run_finished_effect).collect();
    assert_eq!(reports.len(), 1);
    let (report_id, summary) = reports[0];
    assert!(!summary.complete);
    assert_eq!(summary.exit_code, expected_exit_code);
    assert_eq!(summary.counts.not_run, 2);
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: report_id }),
    )
    .unwrap();
    assert_eq!(effects, Vec::new());
    assert_eq!(state.phase(), RunPhase::Finished);
}

#[test]
fn ordered_candidate_filter_stably_deduplicates_requested_ids() {
    let first = fixture_candidate(1);
    let second = fixture_candidate(2);
    let (state, effects) =
        waiting_for_ordered_analysis(vec![second.id.clone(), first.id.clone(), second.id.clone()]);
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (mut state, mut effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "ordered-duplicates".to_owned(),
                records: 2,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();

    for candidate in [first.clone(), second.clone()] {
        let read_id = effect_id(find_effect(&effects, |effect| {
            matches!(effect, RunEffect::ReadCandidate(_))
        }));
        (state, effects) = transition(
            state,
            RunEvent::CandidateLoaded(CandidateLoaded {
                id: read_id,
                worker: 0,
                candidate: Some(candidate),
            }),
        )
        .unwrap();
    }

    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: None,
        }),
    )
    .unwrap();

    let (state, effects) = complete_indexed_candidate(state, &effects, &second);
    let (state, effects) = complete_killed_candidate(state, &effects, &second.id);
    let (state, effects) = complete_indexed_candidate(state, &effects, &first);
    let (state, effects) = complete_killed_candidate(state, &effects, &first.id);

    assert_eq!(state.summary().killed, 2);
    assert_eq!(state.summary().not_run, 0);
    assert!(
        effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::VerifyOriginals(_)))
    );
}

#[test]
fn ordered_duplicate_discovery_dispatches_once_with_the_indexed_body() {
    // the last occurrence has a different body and sequence for the selected ID.
    let first = fixture_candidate(1);
    let mut latest = first.clone();
    latest.sequence = 3;
    latest.replacement = "*".into();
    let (state, effects) = waiting_for_ordered_analysis(vec![first.id.clone()]);
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (mut state, mut effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "duplicate-selected-id".into(),
                records: 3,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();
    for candidate in [first, fixture_candidate(2), latest.clone()] {
        let RunEffect::ReadCandidate(read) = find_effect(&effects, |effect| {
            matches!(effect, RunEffect::ReadCandidate(_))
        }) else {
            {
                // Test failure reporting only; a passing scenario cannot execute this expression.
                #[cfg(coverage_nightly)]
                {
                    (#[coverage(off)]
                    || -> ! { unreachable!() })()
                }
                #[cfg(not(coverage_nightly))]
                {
                    unreachable!()
                }
            }
        };

        assert_eq!(read.target, CandidateReadTarget::Next);
        (state, effects) = transition(
            state,
            RunEvent::CandidateLoaded(CandidateLoaded {
                id: read.id,
                worker: read.worker,
                candidate: Some(candidate),
            }),
        )
        .unwrap();
        assert!(effects.iter().all(|effect| {
            matches!(effect, RunEffect::ReadCandidate(read)
                if read.target == CandidateReadTarget::Next)
        }));
    }
    let RunEffect::ReadCandidate(read) = &effects[0] else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read.id,
            worker: read.worker,
            candidate: None,
        }),
    )
    .unwrap();

    // I/O returns the last indexed occurrence after the complete discovery scan.
    let (state, effects) = complete_indexed_candidate(state, &effects, &latest);

    // core uses the fetched body once instead of a body retained during discovery.
    let RunEffect::ApplyMutation(apply) = &effects[0] else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("expected the selected indexed body to be applied") })(
                )
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("expected the selected indexed body to be applied")
            }
        }
    };
    assert_eq!(apply.candidate, latest);
    let (state, effects) = complete_killed_candidate(state, &effects, "m1");
    assert_eq!(state.summary().killed, 1);
    assert_eq!(state.summary().not_run, 0);
    assert!(
        effects
            .iter()
            .all(|effect| matches!(effect, RunEffect::VerifyOriginals(_)))
    );
}

fn assert_mutant_started_id(effects: &[RunEffect], expected: &str) {
    assert!(effects.iter().any(|effect| {
        matches!(
            effect,
            RunEffect::EmitOutput(value)
                if matches!(
                    &value.event,
                    OutputEvent::MutantStarted(started) if started.mutant_id == expected
                )
        )
    }));
}

fn complete_indexed_candidate(
    state: RunState,
    effects: &[RunEffect],
    candidate: &MutationCandidate,
) -> (RunState, Vec<RunEffect>) {
    let RunEffect::ReadCandidate(read) = find_effect(effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    assert_eq!(read.target, CandidateReadTarget::Id(candidate.id.clone()));
    transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read.id,
            worker: read.worker,
            candidate: Some(candidate.clone()),
        }),
    )
    .unwrap()
}

fn four_parallel_jobs_after_analysis() -> (RunState, Vec<RunEffect>) {
    let mut raw = fixture_raw_config();
    raw.limits.jobs = 4;
    raw.limits.max_processes = 1;
    let (state, effects) = waiting_for_analysis_with(
        RunConfig::try_from(raw)
            .unwrap()
            .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
            .unwrap(),
    );
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "parallel".to_owned(),
                records: 4,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();
    (state, effects)
}

#[rstest::rstest]
#[case::workers_0_1_2_3([0, 1, 2, 3])]
#[case::workers_0_1_3_2([0, 1, 3, 2])]
#[case::workers_0_2_1_3([0, 2, 1, 3])]
#[case::workers_0_2_3_1([0, 2, 3, 1])]
#[case::workers_0_3_1_2([0, 3, 1, 2])]
#[case::workers_0_3_2_1([0, 3, 2, 1])]
#[case::workers_1_0_2_3([1, 0, 2, 3])]
#[case::workers_1_0_3_2([1, 0, 3, 2])]
#[case::workers_1_2_0_3([1, 2, 0, 3])]
#[case::workers_1_2_3_0([1, 2, 3, 0])]
#[case::workers_1_3_0_2([1, 3, 0, 2])]
#[case::workers_1_3_2_0([1, 3, 2, 0])]
#[case::workers_2_0_1_3([2, 0, 1, 3])]
#[case::workers_2_0_3_1([2, 0, 3, 1])]
#[case::workers_2_1_0_3([2, 1, 0, 3])]
#[case::workers_2_1_3_0([2, 1, 3, 0])]
#[case::workers_2_3_0_1([2, 3, 0, 1])]
#[case::workers_2_3_1_0([2, 3, 1, 0])]
#[case::workers_3_0_1_2([3, 0, 1, 2])]
#[case::workers_3_0_2_1([3, 0, 2, 1])]
#[case::workers_3_1_0_2([3, 1, 0, 2])]
#[case::workers_3_1_2_0([3, 1, 2, 0])]
#[case::workers_3_2_0_1([3, 2, 0, 1])]
#[case::workers_3_2_1_0([3, 2, 1, 0])]
fn four_jobs_fill_four_independent_worker_chains_in_every_completion_order(
    #[case] order: [u32; 4],
) {
    let (mut state, mut effects) = four_parallel_jobs_after_analysis();
    let mut running_workers = BTreeSet::new();
    let mut running_ids = BTreeMap::new();
    for sequence in 1..=4 {
        let read = find_effect(&effects, |effect| {
            matches!(effect, RunEffect::ReadCandidate(_))
        });
        let (read_id, worker) = match read {
            RunEffect::ReadCandidate(value) => (value.id, value.worker),
            _ => unreachable!(),
        };
        let (next, produced) = transition(
            state,
            RunEvent::CandidateLoaded(CandidateLoaded {
                id: read_id,
                worker,
                candidate: Some(fixture_candidate(sequence)),
            }),
        )
        .unwrap();
        state = next;
        let apply = find_effect(&produced, |effect| {
            matches!(effect, RunEffect::ApplyMutation(_))
        });
        let apply_id = apply.id();
        let (next, started) = transition(
            state,
            RunEvent::MutationApplied(MutationApplied {
                id: apply_id,
                worker,
            }),
        )
        .unwrap();
        state = next;
        let (next, running) = complete_mutant_started(state, &started);
        state = next;
        let process = find_effect(&running, |effect| matches!(effect, RunEffect::RunMutant(_)));
        let RunEffect::RunMutant(process) = process else {
            unreachable!()
        };

        assert_eq!(process.context.worker, worker);
        assert_eq!(process.limits.max_processes, 1);
        running_workers.insert(worker);
        running_ids.insert(worker, process.id);
        effects = produced;
    }
    assert_eq!(running_workers, BTreeSet::from([0, 1, 2, 3]));
    assert_eq!(state.pending_count(), 4);

    let base_state = state;
    let expected_candidates = vec![
        ("m1".to_owned(), MutationStatus::Killed),
        ("m2".to_owned(), MutationStatus::Killed),
        ("m3".to_owned(), MutationStatus::Killed),
        ("m4".to_owned(), MutationStatus::Killed),
    ];
    let mut state = base_state;
    let mut completion_sequences = Vec::new();
    let mut finished_candidates = Vec::new();
    for worker in order {
        let mut finished = process_finished(running_ids[&worker], ProcessTermination::Exit(1));
        finished.worker = Some(worker);
        let (next, produced) = transition(state, RunEvent::MutantFinished(finished)).unwrap();
        state = next;

        let output = find_effect(
            &produced,
            |effect| matches!(effect, RunEffect::EmitOutput(value) if matches!(&value.event, OutputEvent::MutantFinished(_))),
        );
        let RunEffect::EmitOutput(output) = output else {
            unreachable!()
        };
        let OutputEvent::MutantFinished(finished) = &output.event else {
            unreachable!()
        };

        assert_eq!(finished.candidate.sequence, u64::from(worker) + 1);
        assert_eq!(finished.candidate.id, format!("m{}", worker + 1));
        completion_sequences.push(finished.sequence);
        finished_candidates.push((finished.candidate.id.clone(), finished.outcome.status()));
    }
    assert!(
        completion_sequences
            .windows(2)
            .all(|pair| pair[0] < pair[1]),
        "non-monotonic output sequence for completion order {order:?}"
    );
    finished_candidates.sort_by(|left, right| left.0.cmp(&right.0));
    assert_eq!(finished_candidates, expected_candidates);
    assert_eq!(state.summary().killed, 4);
}

#[test]
fn analyzer_failure_is_fatal_and_stops_mutant_scheduling() {
    let (state, effects) = waiting_for_analysis();
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (next, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(
            analysis_id,
            "analyzer.failed",
            "fixture",
        )),
    )
    .unwrap();

    assert_eq!(next.phase(), RunPhase::Finalize);
    assert_eq!(next.exit_code(), 2);
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::RunMutant(_)))
    );
}

#[test]
fn cleanup_failure_terminates_without_reemitting_cleanup() {
    let (state, effects) = waiting_for_analysis();
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(
            analysis_id,
            "analyzer.failed",
            "fixture",
        )),
    )
    .unwrap();
    let diagnostic_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::Diagnostic(_)))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: diagnostic_id }),
    )
    .unwrap();
    let cleanup_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::Cleanup(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(
            cleanup_id,
            "workspace.cleanup",
            "fixture",
        )),
    )
    .unwrap();

    let cleanup_diagnostic_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::Diagnostic(value)
                if value.code == "workspace.cleanup"))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted {
            id: cleanup_diagnostic_id,
        }),
    )
    .unwrap();
    let report = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::RunFinished(_)))
    });
    let RunEffect::EmitOutput(report) = report else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let OutputEvent::RunFinished(summary) = &report.event else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };

    assert_eq!(summary.exit_code, 2);
    assert!(!summary.complete);
    assert_eq!(state.phase(), RunPhase::Finalize);
    assert_eq!(state.exit_code(), 2);
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::Cleanup(_)))
    );
}

#[rstest::rstest]
#[case::vec_new_1(0)]
#[case::vec_reservation_reservation_2(1)]
#[case::vec_reservation_reservationid_reservation_0_100_3(2)]
fn cleanup_rejects_mismatched_reservations_without_consuming_the_pending_effect(
    #[case] scenario_index: usize,
) {
    let (state, cleanup) = waiting_for_cleanup();
    let expected = cleanup.reservations.clone();
    let reservation = expected[0];
    let mismatches = [
        Vec::new(),
        vec![reservation, reservation],
        vec![reservation, ReservationId(reservation.0 + 100)],
    ];

    let received = mismatches.into_iter().nth(scenario_index).unwrap();

    let error = transition(
        state.clone(),
        RunEvent::CleanupFinished(CleanupFinished {
            id: cleanup.id,
            released_reservations: received.clone(),
        }),
    )
    .unwrap_err();

    assert_eq!(error.code(), "machine.cleanup.reservation_mismatch");
    assert!(matches!(
        error,
        MachineError::CleanupReservationMismatch {
            id,
            expected: ref actual_expected,
            received: ref actual_received,
        } if id == cleanup.id
            && actual_expected == &expected
            && actual_received == &received
    ));

    let (retried, effects) = transition(
        state.clone(),
        RunEvent::CleanupFinished(CleanupFinished {
            id: cleanup.id,
            released_reservations: expected.clone(),
        }),
    )
    .unwrap();
    assert_ne!(retried.phase(), RunPhase::Cleaning);
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::Cleanup(_)))
    );
}

#[test]
fn cleanup_failure_reports_before_attempting_incomplete_session_finalization() {
    let mut raw = fixture_raw_config();
    raw.session = Some(hoimin_core::SessionConfig {
        path: "session.sqlite3".into(),
    });
    let (state, effects) = waiting_for_analysis_with(
        RunConfig::try_from(raw)
            .unwrap()
            .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
            .unwrap(),
    );
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(
            analysis_id,
            "analyzer.failed",
            "fixture",
        )),
    )
    .unwrap();
    let diagnostic_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: diagnostic_id }),
    )
    .unwrap();
    let cleanup_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::Cleanup(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(
            cleanup_id,
            "workspace.cleanup",
            "fixture",
        )),
    )
    .unwrap();
    let diagnostic_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: diagnostic_id }),
    )
    .unwrap();
    assert_failed_cleanup_delivery_order(state, &effects);
}

#[test]
fn environment_cleanup_failure_preserves_workspace_release_and_fails_the_run() {
    let (state, cleanup) = waiting_for_cleanup();
    let event = |released_reservations| RunEvent::EnvironmentCleanupFailed {
        cleanup: CleanupFinished {
            id: cleanup.id,
            released_reservations,
        },
        message: "unreleased database".into(),
    };
    let error = transition(state.clone(), event(Vec::new())).unwrap_err();
    assert_eq!(error.code(), "machine.cleanup.reservation_mismatch");
    let (state, effects) = transition(state, event(cleanup.reservations)).unwrap();
    let id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::Diagnostic(d) if d.code == "environment.destroy"))
    }));
    let (_, effects) = transition(state, RunEvent::OutputEmitted(OutputEmitted { id })).unwrap();
    let (_, summary) = effects.iter().find_map(run_finished_effect).unwrap();
    assert!(!summary.complete);
    assert_eq!(summary.exit_code, 2);
    assert_eq!(summary.disk.cleanup.len(), 1);
    assert_eq!(
        summary.disk.cleanup[0].status,
        hoimin_core::DiskCleanupStatus::Clean
    );
}

#[test]
fn deferred_cleanup_failure_is_reported_as_deferred() {
    let (state, cleanup) = waiting_for_cleanup();
    let (state, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(
            cleanup.id,
            hoimin_core::WORKSPACE_CLEANUP_DEFERRED,
            "process/output quiescence was not proven",
        )),
    )
    .unwrap();
    let diagnostic_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::Diagnostic(_)))
    }));
    let (_state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: diagnostic_id }),
    )
    .unwrap();
    let report = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::RunFinished(_)))
    });
    let RunEffect::EmitOutput(report) = report else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let OutputEvent::RunFinished(summary) = &report.event else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };

    assert_eq!(summary.disk.cleanup.len(), 1);
    assert_eq!(
        summary.disk.cleanup[0].status,
        hoimin_core::DiskCleanupStatus::Deferred
    );
}

fn assert_failed_cleanup_delivery_order(state: RunState, effects: &[RunEffect]) {
    let output = effects.iter().find_map(run_finished_effect);
    assert!(
        output.is_some(),
        "cleanup must be followed by RunFinished output"
    );
    let (output_id, summary) = output.unwrap();
    assert!(!summary.complete);
    assert_eq!(summary.disk.cleanup.len(), 1);
    assert_eq!(
        summary.disk.cleanup[0].status,
        hoimin_core::DiskCleanupStatus::Failed
    );
    let (report_failed, failed_effects) = transition(
        state.clone(),
        RunEvent::EffectFailed(EffectFailed {
            id: output_id,
            failure: EffectFailure::ReportIo {
                operation: "write RunFinished".into(),
                message: "disk full".into(),
            },
        }),
    )
    .unwrap();
    assert_eq!(report_failed.phase(), RunPhase::Finished);
    assert_eq!(failed_effects, Vec::new());
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::FinishSession(_)))
    );

    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: output_id }),
    )
    .unwrap();
    assert!(effects.iter().any(|effect| matches!(
        effect,
        RunEffect::FinishSession(value) if !value.complete && value.run_id == "session-run"
    )));
    let finish = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::FinishSession(_))
    });
    let (finish_failed, failed_effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(
            finish.id(),
            "session.commit",
            "commit failed",
        )),
    )
    .unwrap();
    assert_eq!(finish_failed.phase(), RunPhase::Finished);
    assert_eq!(failed_effects, Vec::new());
}

#[test]
fn copy_failure_is_fatal_and_never_schedules_a_process() {
    let (state, effects) = start_state();
    let resolve_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResolveTargets(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::TargetsResolved(TargetsResolved {
            id: resolve_id,
            targets: vec![TargetSlice {
                path: "src/calc.py".into(),
                lines: Vec::new(),
                symbols: Vec::new(),
            }],
        }),
    )
    .unwrap();
    let preflight_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::Preflight(_))
    }));
    let (next, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(
            preflight_id,
            "workspace.copy.limit",
            "fixture",
        )),
    )
    .unwrap();

    assert_eq!(next.exit_code(), 2);
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::RunBaseline(_) | RunEffect::RunMutant(_)))
    );
}

#[test]
fn pre_start_failure_emits_run_started_then_one_machine_readable_diagnostic() {
    let (state, effects) = start_state();
    let resolve_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResolveTargets(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(resolve_id, "target.resolve", "fixture")),
    )
    .unwrap();
    let started_id = effect_id(find_effect(
        &effects,
        |effect| matches!(effect, RunEffect::EmitOutput(value) if matches!(&value.event, OutputEvent::RunStarted(_))),
    ));
    let (_, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: started_id }),
    )
    .unwrap();

    assert!(effects.iter().any(|effect| matches!(
        effect,
        RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::Diagnostic(value)
                if value.code == "target.resolve")
    )));
    assert!(!effects.iter().any(|effect| matches!(
        effect,
        RunEffect::CreateWorker(_) | RunEffect::RunBaseline(_)
    )));
}

#[test]
fn resumed_session_id_becomes_the_report_run_id_before_worker_creation() {
    let mut raw = fixture_raw_config();
    raw.session = Some(hoimin_core::SessionConfig {
        path: "session.sqlite3".into(),
    });
    raw.resume = true;
    let (state, _) = waiting_for_baseline_with(
        RunConfig::try_from(raw)
            .unwrap()
            .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
            .unwrap(),
    );

    assert_eq!(state.run_id(), "session-run");
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    #[test]
    fn fresh_session_uses_preflight_fingerprint(bytes in any::<[u8; 32]>()) {
        // Arrange: supply arbitrary fingerprint evidence only in preflight completion.
        let (state, mut preflight) = pending_preflight_with(fixture_session_config(false));
        let expected = RunFingerprint::from_bytes(bytes);
        preflight.fingerprint = Some(expected);

        // Act: finish preflight for a fresh session.
        let (_, effects) = transition(state, RunEvent::PreflightCompleted(preflight)).unwrap();

        // Assert: the persisted run request carries the supplied evidence exactly.
        prop_assert!(matches!(&effects[..], [RunEffect::BeginSession(begin)]
            if begin.fingerprint == expected));
    }


}

macro_rules! resume_fresh_fallback_preserves_preflight_fingerprint_case {
    ($name:ident, $index:expr) => {
        proptest! {
            #![proptest_config(ProptestConfig::with_cases(64))]
            #[test]
            fn $name(bytes in any::<[u8; 32]>()) {
        use hoimin_core::ResumeFreshReason;
        let reasons = [
            ("no prior run", ResumeFreshReason::NoPriorRun),
            ("matching run complete", ResumeFreshReason::MatchingRunComplete),
            ("budget decreased", ResumeFreshReason::BudgetDecreased),
            ("fingerprint mismatch", ResumeFreshReason::FingerprintMismatch),
            ("no incomplete run", ResumeFreshReason::NoIncompleteRun),
            ("candidate changed", ResumeFreshReason::CandidateChanged),
        ];

        let (case, reason) = reasons.into_iter().nth($index).unwrap();

        // Arrange: preflight evidence must survive both session requests.
        let (state, mut preflight) = pending_preflight_with(fixture_session_config(true));
        let expected = RunFingerprint::from_bytes(bytes);
        preflight.fingerprint = Some(expected);

        // Act: load the saved session, then fall back to a fresh run.
        let (state, load_effects) =
            transition(state, RunEvent::PreflightCompleted(preflight)).unwrap();
        let load_id = effect_id(find_effect(&load_effects, |effect| {
            matches!(effect, RunEffect::LoadSession(_))
        }));
        let (_, begin_effects) = transition(state, RunEvent::SessionLoaded(SessionLoaded {
            id: load_id,
            outcome: SessionLoadOutcome::Fresh(reason),
        })).unwrap();

        // Assert: both requests carry the same original preflight evidence.
        prop_assert!(matches!(&load_effects[..], [RunEffect::LoadSession(load)]
            if load.fingerprint == expected), "load: {case}");
        prop_assert!(matches!(&begin_effects[..], [RunEffect::BeginSession(begin)]
            if begin.fingerprint == expected), "begin: {case}");

            }
        }
    };
}

resume_fresh_fallback_preserves_preflight_fingerprint_case!(
    resume_fresh_fallback_preserves_preflight_fingerprint_no_prior_run,
    0
);
resume_fresh_fallback_preserves_preflight_fingerprint_case!(
    resume_fresh_fallback_preserves_preflight_fingerprint_matching_complete,
    1
);
resume_fresh_fallback_preserves_preflight_fingerprint_case!(
    resume_fresh_fallback_preserves_preflight_fingerprint_budget_decreased,
    2
);
resume_fresh_fallback_preserves_preflight_fingerprint_case!(
    resume_fresh_fallback_preserves_preflight_fingerprint_fingerprint_mismatch,
    3
);
resume_fresh_fallback_preserves_preflight_fingerprint_case!(
    resume_fresh_fallback_preserves_preflight_fingerprint_no_incomplete_run,
    4
);
resume_fresh_fallback_preserves_preflight_fingerprint_case!(
    resume_fresh_fallback_preserves_preflight_fingerprint_candidate_changed,
    5
);

#[rstest::rstest]
#[case::fresh("fresh", false)]
#[case::resume("resume", true)]
fn enabled_session_requires_preflight_fingerprint(#[case] case: &str, #[case] resume: bool) {
    // Arrange: enabled sessions receive no preflight fingerprint.
    let (state, mut preflight) = pending_preflight_with(fixture_session_config(resume));
    preflight.fingerprint = None;

    // Act: finish preflight without required session evidence.
    let result = transition(state, RunEvent::PreflightCompleted(preflight));

    // Assert: neither mode silently starts or loads an unidentified run.
    assert!(
        matches!(result, Err(MachineError::MissingFingerprint)),
        "{case}"
    );
}

#[test]
fn disabled_session_progresses_without_preflight_fingerprint() {
    // Arrange: disabled sessions do not need preflight fingerprint evidence.
    let (state, mut preflight) = pending_preflight_with(fixture_config());
    preflight.fingerprint = None;

    // Act: finish preflight and acknowledge normal run output with the session disabled.
    let (state, effects) = transition(state, RunEvent::PreflightCompleted(preflight)).unwrap();
    let started_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(output)
            if matches!(output.event, OutputEvent::RunStarted(_)))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: started_id }),
    )
    .unwrap();

    // Assert: worker materialization proceeds without accessing a session.
    assert_eq!(state.phase(), RunPhase::Copy);
    assert_ne!(effects, Vec::new());
    assert!(
        effects
            .iter()
            .all(|effect| matches!(effect, RunEffect::CreateWorker(_)))
    );
}

fn waiting_for_session_load() -> (RunState, EffectId) {
    let mut raw = fixture_raw_config();
    raw.session = Some(hoimin_core::SessionConfig {
        path: "session.sqlite3".into(),
    });
    raw.resume = true;
    let config = RunConfig::try_from(raw)
        .unwrap()
        .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
        .unwrap();
    let (state, effects) = waiting_for_preflight_with(config);
    let id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::LoadSession(_))
    }));
    (state, id)
}

#[test]
fn session_load_rejects_unknown_effect_ids() {
    let (state, _) = waiting_for_session_load();
    let completion = SessionLoaded {
        id: EffectId(999),
        outcome: SessionLoadOutcome::Fresh(hoimin_core::ResumeFreshReason::NoPriorRun),
    };

    let error = transition(state, RunEvent::SessionLoaded(completion)).unwrap_err();

    assert_eq!(error.code(), "machine.effect.unknown");
}

#[test]
fn session_load_rejects_wrong_completion_kinds() {
    let (state, id) = waiting_for_session_load();

    let error = transition(state, RunEvent::OutputEmitted(OutputEmitted { id })).unwrap_err();

    assert_eq!(error.code(), "machine.effect.wrong_completion");
}

#[rstest::rstest]
#[case::no_prior_run(hoimin_core::ResumeFreshReason::NoPriorRun)]
#[case::matching_run_complete(hoimin_core::ResumeFreshReason::MatchingRunComplete)]
#[case::budget_decreased(hoimin_core::ResumeFreshReason::BudgetDecreased)]
#[case::fingerprint_mismatch(hoimin_core::ResumeFreshReason::FingerprintMismatch)]
#[case::no_incomplete_run(hoimin_core::ResumeFreshReason::NoIncompleteRun)]
#[case::candidate_changed(hoimin_core::ResumeFreshReason::CandidateChanged)]
fn fresh_session_load_preserves_reason_and_completion_identity(
    #[case] reason: hoimin_core::ResumeFreshReason,
) {
    let (state, id) = waiting_for_session_load();
    let completion = SessionLoaded {
        id,
        outcome: SessionLoadOutcome::Fresh(reason),
    };

    let (state, effects) = transition(state, RunEvent::SessionLoaded(completion.clone())).unwrap();
    let duplicate = transition(state.clone(), RunEvent::SessionLoaded(completion)).unwrap_err();
    let RunEffect::BeginSession(begin) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::BeginSession(_))
    }) else {
        panic!("expected fresh session request")
    };
    let (state, started_effects) = transition(
        state.clone(),
        RunEvent::SessionStarted(SessionStarted {
            id: begin.id,
            run_id: begin.run_id.clone(),
        }),
    )
    .unwrap();
    let RunEffect::EmitOutput(output) = find_effect(&started_effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(_))
    }) else {
        panic!("expected run started output")
    };
    let OutputEvent::RunStarted(started) = &output.event else {
        panic!("expected run started header")
    };

    assert_eq!(duplicate.code(), "machine.effect.duplicate");
    assert_eq!(state.run_id(), "run-1");
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::EmitOutput(_)))
    );
    assert_eq!(begin.run_id, "run-1");
    assert_eq!(started.run_id, state.run_id());
    assert_eq!(
        started.resume,
        Some(hoimin_core::ResumeOutcome::Fresh { reason })
    );
}

#[test]
fn resumed_session_load_preserves_run_id_and_completion_identity() {
    let (state, id) = waiting_for_session_load();
    let completion = SessionLoaded {
        id,
        outcome: SessionLoadOutcome::Resumed(SessionResumeRef {
            run_id: "saved-run".into(),
        }),
    };

    let (state, effects) = transition(state, RunEvent::SessionLoaded(completion.clone())).unwrap();
    let duplicate = transition(state.clone(), RunEvent::SessionLoaded(completion)).unwrap_err();
    let RunEffect::EmitOutput(output) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("expected run started output") })()
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("expected run started output")
            }
        }
    };
    let OutputEvent::RunStarted(started) = &output.event else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("expected run started header") })()
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("expected run started header")
            }
        }
    };

    assert_eq!(duplicate.code(), "machine.effect.duplicate");
    assert_eq!(state.run_id(), "saved-run");
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::BeginSession(_)))
    );
    assert_eq!(started.run_id, state.run_id());
    assert_eq!(started.resume, Some(hoimin_core::ResumeOutcome::Resumed));
}

#[test]
fn reset_failure_is_fatal_and_never_schedules_the_next_mutant() {
    let (state, effects) = waiting_for_reset(ProcessTermination::Exit(1));
    let reset_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResetWorker(_))
    }));
    let (next, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(
            reset_id,
            "workspace.restore",
            "fixture",
        )),
    )
    .unwrap();

    assert_eq!(next.exit_code(), 2);
    assert!(!effects.iter().any(|effect| matches!(
        effect,
        RunEffect::ReadCandidate(_) | RunEffect::RunMutant(_)
    )));
}

#[test]
fn original_modification_is_fatal_before_the_final_report() {
    let (state, effects) = waiting_for_analysis();
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "empty".to_owned(),
                records: 0,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();
    let verify_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::VerifyOriginals(_))
    }));
    let (next, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(
            verify_id,
            "workspace.original.changed",
            "fixture",
        )),
    )
    .unwrap();

    assert_eq!(next.exit_code(), 2);
    assert!(
        effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::EmitOutput(_)))
    );
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::RunMutant(_)))
    );
}

#[test]
#[expect(
    clippy::too_many_lines,
    reason = "stable/nightly failure-only fallbacks keep coverage exclusions local to assertions"
)]
fn session_result_is_persisted_before_finished_output_and_reset() {
    let (state, effects) = waiting_for_session_candidate(false);
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(fixture_candidate(1)),
        }),
    )
    .unwrap();
    let lookup_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::LookupStoredResult(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::StoredResultLoaded(StoredResultLoaded {
            id: lookup_id,
            worker: 0,
            result: None,
        }),
    )
    .unwrap();
    let apply_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutationApplied(MutationApplied {
            id: apply_id,
            worker: 0,
        }),
    )
    .unwrap();
    let (state, effects) = complete_mutant_started(state, &effects);
    let mutant_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunMutant(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutantFinished(process_finished(mutant_id, ProcessTermination::Exit(1))),
    )
    .unwrap();

    assert_eq!(state.summary().killed, 0);
    assert!(
        effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::PersistResult(_)))
    );
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::EmitOutput(_) | RunEffect::ResetWorker(_)))
    );
    let persisted_result = match find_effect(&effects, |effect| {
        matches!(effect, RunEffect::PersistResult(_))
    }) {
        RunEffect::PersistResult(value) => &value.result,
        _ => {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    assert!(matches!(
        persisted_result.outcome,
        hoimin_core::MutationOutcome::Executed {
            termination: ProcessTermination::Exit(1),
            ..
        }
    ));
    let persist_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::PersistResult(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::ResultPersisted(ResultPersisted {
            id: persist_id,
            worker: 0,
            run_id: "session-run".to_owned(),
            mutant_id: fixture_candidate(1).id,
        }),
    )
    .unwrap();
    assert_eq!(state.summary().killed, 1);
    let finished = match find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(_))
    }) {
        RunEffect::EmitOutput(value) => match &value.event {
            OutputEvent::MutantFinished(value) => value,
            _ => {
                // Test failure reporting only; a passing scenario cannot execute this expression.
                #[cfg(coverage_nightly)]
                {
                    (#[coverage(off)]
                    || -> ! { unreachable!() })()
                }
                #[cfg(not(coverage_nightly))]
                {
                    unreachable!()
                }
            }
        },
        _ => {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    assert!(matches!(
        finished.outcome,
        hoimin_core::MutationOutcome::Executed {
            termination: ProcessTermination::Exit(1),
            ..
        }
    ));
}

#[test]
fn cancellation_during_result_persistence_reports_the_classified_result() {
    assert_persisting_stop_preserves_result(RunEvent::CancellationRequested, 130);
}

fn assert_close_timeout_public_result(effects: &[RunEffect]) {
    let public_result = match find_effect(effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::MutantFinished(_)))
    }) {
        RunEffect::EmitOutput(value) => serde_json::to_value(&value.event).unwrap(),
        _ => {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    assert_eq!(
        public_result["outcome"]["executed"]["output_state"],
        "close_timed_out"
    );
    assert_eq!(
        public_result["diagnostics"][0]["code"],
        "process.output.close.timeout"
    );
}

#[test]
#[expect(
    clippy::too_many_lines,
    reason = "stable/nightly failure-only fallbacks keep coverage exclusions local to assertions"
)]
fn output_close_timeout_becomes_an_error_and_the_worker_continues() {
    let (state, effects) = waiting_for_session_candidate(false);
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let candidate = fixture_candidate(1);
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(candidate.clone()),
        }),
    )
    .unwrap();
    let lookup_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::LookupStoredResult(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::StoredResultLoaded(StoredResultLoaded {
            id: lookup_id,
            worker: 0,
            result: None,
        }),
    )
    .unwrap();
    let apply_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutationApplied(MutationApplied {
            id: apply_id,
            worker: 0,
        }),
    )
    .unwrap();
    let (state, effects) = complete_mutant_started(state, &effects);
    let mutant_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunMutant(_))
    }));
    let mut finished = process_finished(mutant_id, ProcessTermination::Timeout);
    finished.output_state = ProcessOutputState::CloseTimedOut;

    let (state, effects) = transition(state, RunEvent::MutantFinished(finished)).unwrap();
    let RunEffect::PersistResult(persist) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::PersistResult(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };

    let result = &persist.result;

    assert_eq!(result.candidate, candidate);
    assert_eq!(result.outcome.status(), MutationStatus::Error);
    assert!(matches!(
        result.outcome,
        hoimin_core::MutationOutcome::Executed {
            termination: ProcessTermination::Timeout,
            ..
        }
    ));
    assert_eq!(result.diagnostics.len(), 1);
    assert_eq!(result.diagnostics[0].code, "process.output.close.timeout");

    let (state, effects) = transition(
        state,
        RunEvent::ResultPersisted(ResultPersisted {
            id: persist.id,
            worker: 0,
            run_id: result.run_id.clone(),
            mutant_id: result.candidate.id.clone(),
        }),
    )
    .unwrap();
    let output_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::MutantFinished(_)))
    }));
    assert_close_timeout_public_result(&effects);
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: output_id }),
    )
    .unwrap();
    assert_eq!(state.summary().error, 1);
    let reset_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResetWorker(_))
    }));
    let (_, effects) = transition(
        state,
        RunEvent::WorkerReset(WorkerReset {
            id: reset_id,
            worker: 0,
        }),
    )
    .unwrap();
    assert!(
        effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::ReadCandidate(_)))
    );
}

#[test]
fn deadline_during_result_persistence_reports_the_classified_result() {
    assert_persisting_stop_preserves_result(RunEvent::DeadlineReached, 4);
}

#[test]
fn cancellation_during_mutant_execution_still_reports_not_run() {
    let (state, effects) = waiting_for_candidate();
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let candidate = fixture_candidate(1);
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(candidate.clone()),
        }),
    )
    .unwrap();
    let apply_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutationApplied(MutationApplied {
            id: apply_id,
            worker: 0,
        }),
    )
    .unwrap();
    let (state, effects) = complete_mutant_started(state, &effects);
    let run_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunMutant(_))
    }));

    let (state, effects) = transition(state, RunEvent::CancellationRequested).unwrap();
    let late = transition(
        state.clone(),
        RunEvent::MutantFinished(process_finished(run_id, ProcessTermination::Exit(1))),
    )
    .unwrap_err();

    assert_eq!(late, MachineError::RetiredEffect(run_id));
    let RunEffect::EmitOutput(finished) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::MutantFinished(_)))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let OutputEvent::MutantFinished(result) = &finished.event else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    assert_eq!(result.candidate, candidate);
    assert_eq!(result.outcome.status(), MutationStatus::NotRun);
    assert!(matches!(
        result.outcome,
        hoimin_core::MutationOutcome::NotRun
    ));
    assert_eq!(result.outcome.elapsed().as_millis(), 0);
    assert_eq!(result.outcome.output(), None);
}

#[allow(
    clippy::too_many_lines,
    reason = "the driver verifies the complete interrupted persistence lifecycle"
)]
fn assert_persisting_stop_preserves_result(stop: RunEvent, expected_exit_code: i32) {
    let (state, effects) = waiting_for_session_candidate(false);
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let candidate = fixture_candidate(1);
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(candidate.clone()),
        }),
    )
    .unwrap();
    let lookup_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::LookupStoredResult(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::StoredResultLoaded(StoredResultLoaded {
            id: lookup_id,
            worker: 0,
            result: None,
        }),
    )
    .unwrap();
    let apply_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutationApplied(MutationApplied {
            id: apply_id,
            worker: 0,
        }),
    )
    .unwrap();
    let (state, effects) = complete_mutant_started(state, &effects);
    let mutant_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunMutant(_))
    }));
    let process = process_finished(mutant_id, ProcessTermination::Exit(1));
    let expected_output = process.output.clone();
    let expected_elapsed = process.elapsed;
    let expected_resource_mode = process.resource_mode;
    let (state, effects) = transition(state, RunEvent::MutantFinished(process)).unwrap();
    let RunEffect::PersistResult(persist) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::PersistResult(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let persist = persist.clone();

    let (state, effects) = transition(state, stop).unwrap();
    let late = transition(
        state.clone(),
        RunEvent::ResultPersisted(ResultPersisted {
            id: persist.id,
            worker: persist.worker,
            run_id: persist.result.run_id.clone(),
            mutant_id: persist.result.candidate.id.clone(),
        }),
    )
    .unwrap_err();
    assert_eq!(late, MachineError::RetiredEffect(persist.id));

    let RunEffect::EmitOutput(finished) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::MutantFinished(_)))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let OutputEvent::MutantFinished(result) = &finished.event else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    assert_eq!(result.candidate, candidate);
    assert_eq!(result.outcome.status(), MutationStatus::Killed);
    assert!(matches!(
        result.outcome,
        hoimin_core::MutationOutcome::Executed {
            termination: ProcessTermination::Exit(1),
            ..
        }
    ));
    assert_eq!(
        result.outcome.elapsed().as_millis(),
        expected_elapsed.as_millis()
    );
    assert_eq!(result.resource_mode, expected_resource_mode);
    assert_eq!(result.outcome.output(), Some(&expected_output));

    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: finished.id }),
    )
    .unwrap();
    assert_eq!(state.summary().killed, 1);
    assert_eq!(state.summary().not_run, 0);
    let RunEffect::ReadCandidate(read) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read.id,
            worker: read.worker,
            candidate: None,
        }),
    )
    .unwrap();
    let RunEffect::VerifyOriginals(verify) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::VerifyOriginals(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let (state, effects) = transition(
        state,
        RunEvent::OriginalsVerified(OriginalsVerified {
            id: verify.id,
            checkpoint: verify.checkpoint,
        }),
    )
    .unwrap();
    let RunEffect::Cleanup(cleanup) =
        find_effect(&effects, |effect| matches!(effect, RunEffect::Cleanup(_)))
    else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let (state, effects) = transition(
        state,
        RunEvent::CleanupFinished(CleanupFinished {
            id: cleanup.id,
            released_reservations: cleanup.reservations.clone(),
        }),
    )
    .unwrap();
    let RunEffect::EmitOutput(output) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::RunFinished(_)))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let OutputEvent::RunFinished(summary) = &output.event else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    assert!(!summary.complete);
    assert_eq!(summary.exit_code, expected_exit_code);
    assert_eq!(summary.counts.killed, 1);
    assert_eq!(summary.counts.not_run, 0);
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: output.id }),
    )
    .unwrap();
    let RunEffect::FinishSession(finish) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::FinishSession(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    assert!(!finish.complete);
    let (state, effects) = transition(
        state,
        RunEvent::SessionFinished(SessionFinished {
            id: finish.id,
            run_id: finish.run_id.clone(),
            complete: finish.complete,
        }),
    )
    .unwrap();
    assert_eq!(effects, Vec::new());
    assert_eq!(state.phase(), RunPhase::Finished);
}

#[test]
#[allow(
    clippy::too_many_lines,
    reason = "the complete session lifecycle verifies one timeout regression"
)]
fn timeout_marks_the_session_and_final_report_incomplete() {
    let (state, effects) = waiting_for_session_candidate(false);
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let candidate = fixture_candidate(1);
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(candidate.clone()),
        }),
    )
    .unwrap();
    let lookup_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::LookupStoredResult(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::StoredResultLoaded(StoredResultLoaded {
            id: lookup_id,
            worker: 0,
            result: None,
        }),
    )
    .unwrap();
    let apply_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutationApplied(MutationApplied {
            id: apply_id,
            worker: 0,
        }),
    )
    .unwrap();
    let (state, effects) = complete_mutant_started(state, &effects);
    let mutant_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunMutant(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutantFinished(process_finished(mutant_id, ProcessTermination::Timeout)),
    )
    .unwrap();
    let persist_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::PersistResult(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::ResultPersisted(ResultPersisted {
            id: persist_id,
            worker: 0,
            run_id: "session-run".to_owned(),
            mutant_id: candidate.id,
        }),
    )
    .unwrap();
    let finished_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::MutantFinished(_)))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: finished_id }),
    )
    .unwrap();
    let reset_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResetWorker(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::WorkerReset(WorkerReset {
            id: reset_id,
            worker: 0,
        }),
    )
    .unwrap();
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: None,
        }),
    )
    .unwrap();
    let RunEffect::VerifyOriginals(verify) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::VerifyOriginals(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let (state, effects) = transition(
        state,
        RunEvent::OriginalsVerified(OriginalsVerified {
            id: verify.id,
            checkpoint: verify.checkpoint,
        }),
    )
    .unwrap();
    let RunEffect::Cleanup(cleanup) =
        find_effect(&effects, |effect| matches!(effect, RunEffect::Cleanup(_)))
    else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let (state, effects) = transition(
        state,
        RunEvent::CleanupFinished(CleanupFinished {
            id: cleanup.id,
            released_reservations: cleanup.reservations.clone(),
        }),
    )
    .unwrap();
    let RunEffect::EmitOutput(output) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::RunFinished(_)))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let OutputEvent::RunFinished(summary) = &output.event else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };

    assert!(!summary.complete);
    assert_eq!(summary.exit_code, 4);
    assert_eq!(summary.counts.timeout, 1);
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: output.id }),
    )
    .unwrap();
    let RunEffect::FinishSession(finish) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::FinishSession(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    assert!(!finish.complete);
    let (_, effects) = transition(
        state,
        RunEvent::SessionFinished(SessionFinished {
            id: finish.id,
            run_id: finish.run_id.clone(),
            complete: finish.complete,
        }),
    )
    .unwrap();
    assert_eq!(effects, Vec::new());
}

#[test]
fn resumed_determinate_result_is_reused_without_mutant_execution() {
    let (state, effects) = waiting_for_session_candidate(true);
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let candidate = fixture_candidate(1);
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(candidate.clone()),
        }),
    )
    .unwrap();
    let lookup_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::LookupStoredResult(_))
    }));
    let (next, effects) = transition(
        state,
        RunEvent::StoredResultLoaded(StoredResultLoaded {
            id: lookup_id,
            worker: 0,
            result: Some(StoredResult {
                mutant_id: candidate.id,
                status: MutationStatus::Killed,
            }),
        }),
    )
    .unwrap();
    let (next, effects) = complete_mutant_started(next, &effects);
    let finished_id = effect_id(find_effect(
        &effects,
        |effect| matches!(effect, RunEffect::EmitOutput(value) if matches!(&value.event, OutputEvent::MutantFinished(_))),
    ));
    let (next, effects) = transition(
        next,
        RunEvent::OutputEmitted(OutputEmitted { id: finished_id }),
    )
    .unwrap();

    assert_eq!(next.summary().killed, 1);
    assert!(!effects.iter().any(|effect| matches!(
        effect,
        RunEffect::ApplyMutation(_) | RunEffect::RunMutant(_)
    )));
}

// These cases catch premature accounting, lost reuse status during drain, and replayed ACKs.
#[rstest::rstest]
#[case::mutationstatus_killed(MutationStatus::Killed, (1, 0, 0))]
#[case::mutationstatus_survived(MutationStatus::Survived, (0, 1, 0))]
#[case::mutationstatus_notrun(MutationStatus::NotRun, (0, 0, 1))]
fn synthetic_summary_is_committed_once_by_finished_ack(
    #[case] status: MutationStatus,
    #[case] expected: (u64, u64, u64),
) {
    let (state, effects) = waiting_for_synthetic_started(status);

    assert_eq!(state.summary(), &MutationSummary::default());

    let (state, effects) = complete_mutant_started(state, &effects);
    let finished = synthetic_finished(&effects);
    assert_eq!(finished.outcome.status(), status);
    assert_eq!(finished.outcome.elapsed(), Duration::ZERO);
    assert!(finished.outcome.output().is_none());
    assert_eq!(state.summary(), &MutationSummary::default());
    let id = effects[0].id();
    let (state, _) = transition(state, RunEvent::OutputEmitted(OutputEmitted { id })).unwrap();

    assert_eq!(
        (
            state.summary().killed,
            state.summary().survived,
            state.summary().not_run
        ),
        expected
    );
    assert_eq!(
        transition(state, RunEvent::OutputEmitted(OutputEmitted { id })).unwrap_err(),
        MachineError::DuplicateEffect(id)
    );
}

#[rstest::rstest]
#[case::mutationstatus_killed(MutationStatus::Killed)]
#[case::mutationstatus_survived(MutationStatus::Survived)]
fn stopped_reuse_keeps_its_outcome_until_replacement_finished_ack(
    #[case] status: MutationStatus,
    #[values(0, 1)] scenario_index: usize,
) {
    let finish_pending = [false, true].into_iter().nth(scenario_index).unwrap();

    let (mut state, mut effects) = waiting_for_synthetic_started(status);
    if finish_pending {
        (state, effects) = complete_mutant_started(state, &effects);
    }
    let retired_id = effects[0].id();

    let (state, effects) = transition(state, RunEvent::CancellationRequested).unwrap();

    assert_eq!(state.summary(), &MutationSummary::default());
    assert_eq!(
        transition(
            state.clone(),
            RunEvent::OutputEmitted(OutputEmitted { id: retired_id })
        )
        .unwrap_err(),
        MachineError::RetiredEffect(retired_id)
    );
    let (state, effects) = if finish_pending {
        (state, effects)
    } else {
        complete_mutant_started(state, &effects)
    };
    assert_eq!(synthetic_finished(&effects).outcome.status(), status);
    let (state, _) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted {
            id: effects[0].id(),
        }),
    )
    .unwrap();

    assert_eq!(
        state.summary().killed,
        u64::from(status == MutationStatus::Killed)
    );
    assert_eq!(
        state.summary().survived,
        u64::from(status == MutationStatus::Survived)
    );
    assert_eq!(state.summary().not_run, 0);
}

#[rstest::rstest]
#[case::mutationstatus_killed(MutationStatus::Killed)]
#[case::mutationstatus_survived(MutationStatus::Survived)]
#[case::mutationstatus_notrun(MutationStatus::NotRun)]
fn synthetic_output_retry_keeps_outcome_uncommitted_until_finished_ack(
    #[case] status: MutationStatus,
    #[values(0, 1)] scenario_index: usize,
) {
    let finish_pending = [false, true].into_iter().nth(scenario_index).unwrap();

    let (mut state, mut effects) = waiting_for_synthetic_started(status);
    if finish_pending {
        (state, effects) = complete_mutant_started(state, &effects);
    }
    let failed_id = effects[0].id();

    let (state, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(failed_id, "synthetic.retry", "fixture")),
    )
    .unwrap();

    assert_eq!(state.summary(), &MutationSummary::default());
    let (state, effects) = if finish_pending {
        (state, effects)
    } else {
        complete_mutant_started(state, &effects)
    };
    assert_eq!(synthetic_finished(&effects).outcome.status(), status);
    let (state, _) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted {
            id: effects[0].id(),
        }),
    )
    .unwrap();

    assert_eq!(
        state.summary().killed,
        u64::from(status == MutationStatus::Killed)
    );
    assert_eq!(
        state.summary().survived,
        u64::from(status == MutationStatus::Survived)
    );
    assert_eq!(
        state.summary().not_run,
        u64::from(status == MutationStatus::NotRun)
    );
}

fn synthetic_finished(effects: &[RunEffect]) -> &hoimin_core::MutantFinished {
    let RunEffect::EmitOutput(output) = &effects[0] else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("expected synthetic output") })()
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("expected synthetic output")
            }
        }
    };
    let OutputEvent::MutantFinished(finished) = &output.event else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("expected finished output") })()
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("expected finished output")
            }
        }
    };
    finished
}

fn waiting_for_synthetic_started(status: MutationStatus) -> (RunState, Vec<RunEffect>) {
    let (state, effects) = waiting_for_session_candidate(true);
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let candidate = fixture_candidate(1);
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(candidate.clone()),
        }),
    )
    .unwrap();
    if status == MutationStatus::NotRun {
        return transition(state, RunEvent::CancellationRequested).unwrap();
    }
    let lookup_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::LookupStoredResult(_))
    }));
    transition(
        state,
        RunEvent::StoredResultLoaded(StoredResultLoaded {
            id: lookup_id,
            worker: 0,
            result: Some(StoredResult {
                mutant_id: candidate.id,
                status,
            }),
        }),
    )
    .unwrap()
}

#[test]
fn reused_result_is_counted_only_after_finished_output_succeeds() {
    let (state, effects) = waiting_for_session_candidate(true);
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let candidate = fixture_candidate(1);
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(candidate.clone()),
        }),
    )
    .unwrap();
    let lookup_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::LookupStoredResult(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::StoredResultLoaded(StoredResultLoaded {
            id: lookup_id,
            worker: 0,
            result: Some(StoredResult {
                mutant_id: candidate.id,
                status: MutationStatus::Killed,
            }),
        }),
    )
    .unwrap();
    let (state, effects) = complete_mutant_started(state, &effects);
    let finished_id = effect_id(find_effect(
        &effects,
        |effect| matches!(effect, RunEffect::EmitOutput(value) if matches!(&value.event, OutputEvent::MutantFinished(_))),
    ));
    let (failed, produced) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed {
            id: finished_id,
            failure: EffectFailure::ReportIo {
                operation: "write mutant_finished".to_owned(),
                message: "fixture".to_owned(),
            },
        }),
    )
    .unwrap();

    assert_eq!(failed.summary().killed, 0);
    assert_eq!(failed.exit_code(), 2);
    assert!(!produced.iter().any(|effect| matches!(
        effect,
        RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::MutantStarted(_) | OutputEvent::MutantFinished(_))
    )));
    assert_eq!(
        produced
            .iter()
            .filter(|effect| matches!(effect, RunEffect::EmitOutput(value)
                if matches!(&value.event, OutputEvent::Diagnostic(_))))
            .count(),
        1
    );
}

#[test]
fn session_completion_for_another_mutant_is_rejected() {
    let (state, effects) = waiting_for_session_candidate(true);
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(fixture_candidate(1)),
        }),
    )
    .unwrap();
    let lookup_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::LookupStoredResult(_))
    }));

    let error = transition(
        state,
        RunEvent::StoredResultLoaded(StoredResultLoaded {
            id: lookup_id,
            worker: 0,
            result: Some(StoredResult {
                mutant_id: "another-mutant".to_owned(),
                status: MutationStatus::Killed,
            }),
        }),
    )
    .unwrap_err();

    assert_eq!(error.code(), "machine.session.identity_mismatch");
}

#[test]
fn session_save_failure_reports_the_classified_result_without_scheduling_another_mutant() {
    let (state, effects) = waiting_for_session_candidate(false);
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(fixture_candidate(1)),
        }),
    )
    .unwrap();
    let lookup_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::LookupStoredResult(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::StoredResultLoaded(StoredResultLoaded {
            id: lookup_id,
            worker: 0,
            result: None,
        }),
    )
    .unwrap();
    let apply_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutationApplied(MutationApplied {
            id: apply_id,
            worker: 0,
        }),
    )
    .unwrap();
    let (state, effects) = complete_mutant_started(state, &effects);
    let mutant_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunMutant(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutantFinished(process_finished(mutant_id, ProcessTermination::Exit(1))),
    )
    .unwrap();
    let persist_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::PersistResult(_))
    }));
    let (next, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(
            persist_id,
            "session.persist",
            "fixture",
        )),
    )
    .unwrap();

    assert_eq!(next.exit_code(), 2);
    assert_eq!(next.summary().killed, 1);
    assert!(effects.iter().any(|effect| matches!(
        effect,
        RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::MutantFinished(result)
                if result.outcome.status() == MutationStatus::Killed)
    )));
    assert!(!effects.iter().any(|effect| matches!(
        effect,
        RunEffect::ResetWorker(_) | RunEffect::ReadCandidate(_) | RunEffect::RunMutant(_)
    )));
}

#[test]
fn mutant_process_is_only_scheduled_after_started_output_succeeds() {
    let (state, effects) = waiting_for_candidate();
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(fixture_candidate(1)),
        }),
    )
    .unwrap();
    let apply_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutationApplied(MutationApplied {
            id: apply_id,
            worker: 0,
        }),
    )
    .unwrap();
    let output_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(_))
    }));

    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::RunMutant(_)))
    );

    let (_, produced) = transition(
        state.clone(),
        RunEvent::OutputEmitted(OutputEmitted { id: output_id }),
    )
    .unwrap();
    assert!(
        produced
            .iter()
            .any(|effect| matches!(effect, RunEffect::RunMutant(_)))
    );

    let (_next, produced) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed {
            id: output_id,
            failure: EffectFailure::ReportIo {
                operation: "write mutant_started".to_owned(),
                message: "fixture".to_owned(),
            },
        }),
    )
    .unwrap();

    assert!(
        !produced
            .iter()
            .any(|effect| matches!(effect, RunEffect::RunMutant(_)))
    );
    assert!(!produced.iter().any(|effect| matches!(
        effect,
        RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::MutantStarted(_) | OutputEvent::MutantFinished(_))
    )));
    assert_eq!(
        produced
            .iter()
            .filter(|effect| matches!(effect, RunEffect::EmitOutput(value)
                if matches!(&value.event, OutputEvent::Diagnostic(_))))
            .count(),
        1
    );
}

#[test]
fn candidate_overflow_stops_before_any_mutant_execution() {
    let (state, effects) = waiting_for_analysis();
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (next, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "overflow".to_owned(),
                records: 100,
            }),
            truncated: true,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();

    assert_eq!(next.phase(), RunPhase::Finalize);
    assert_eq!(next.exit_code(), 4);
    assert!(!effects.iter().any(|effect| matches!(
        effect,
        RunEffect::ReadCandidate(_) | RunEffect::RunMutant(_)
    )));
}

#[test]
#[allow(
    clippy::too_many_lines,
    reason = "the ordered target replay is clearer as one scenario"
)]
fn multiple_target_files_are_analyzed_in_order_before_candidate_replay() {
    let (state, effects) = start_state();
    let resolve_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResolveTargets(_))
    }));
    let targets = vec![
        TargetSlice {
            path: "src/a.py".into(),
            lines: Vec::new(),
            symbols: Vec::new(),
        },
        TargetSlice {
            path: "src/b.py".into(),
            lines: Vec::new(),
            symbols: Vec::new(),
        },
    ];
    let (state, effects) = transition(
        state,
        RunEvent::TargetsResolved(TargetsResolved {
            id: resolve_id,
            targets,
        }),
    )
    .unwrap();
    let preflight_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::Preflight(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::PreflightCompleted(PreflightCompleted {
            id: preflight_id,
            per_worker_logical_bytes: 10,
            requested_workers: 1,
            aggregate_logical_bytes: 10,
            fingerprint: None,
        }),
    )
    .unwrap();
    let (state, effects) = complete_run_started(state, &effects);
    let create = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::CreateWorker(_))
    });
    let (state, effects) = transition(
        state,
        RunEvent::WorkerCreated(WorkerCreated {
            id: effect_id(create),
            worker: 0,
            reservation_id: reservation_id(create),
        }),
    )
    .unwrap();
    let (state, effects) = complete_materialization_verification(state, &effects);
    let baseline_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunBaseline(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::BaselineFinished(process_finished(baseline_id, ProcessTermination::Exit(0))),
    )
    .unwrap();
    let (state, effects) = complete_baseline_restoration(state, &effects);
    let RunEffect::AnalyzeFile(first) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };

    assert_eq!(first.target.path, camino::Utf8PathBuf::from("src/a.py"));
    assert!(!first.final_target);
    let (state, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: first.id,
            spool: None,
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();
    let RunEffect::AnalyzeFile(second) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    assert_eq!(second.target.path, camino::Utf8PathBuf::from("src/b.py"));
    assert!(second.final_target);
    let (next, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: second.id,
            spool: Some(CandidateSpoolRef {
                token: "all".to_owned(),
                records: 2,
            }),
            truncated: true,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();
    assert_eq!(next.phase(), RunPhase::Finalize);
    assert_eq!(next.exit_code(), 4);
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::ReadCandidate(_)))
    );
}

#[test]
fn filtered_analysis_advances_across_nonfinal_targets_before_receiving_a_spool() {
    let (state, effects) = transition(
        RunState::with_selection(
            "run-1",
            fixture_config(),
            explicit_selection(BTreeSet::from(["m1_selected".to_owned()])),
            test_resource_control(),
        ),
        RunEvent::StartRequested(StartRequested),
    )
    .unwrap();
    let resolve_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResolveTargets(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::TargetsResolved(TargetsResolved {
            id: resolve_id,
            targets: vec![
                TargetSlice {
                    path: "src/a.py".into(),
                    lines: Vec::new(),
                    symbols: Vec::new(),
                },
                TargetSlice {
                    path: "src/b.py".into(),
                    lines: Vec::new(),
                    symbols: Vec::new(),
                },
            ],
        }),
    )
    .unwrap();
    let preflight_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::Preflight(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::PreflightCompleted(PreflightCompleted {
            id: preflight_id,
            per_worker_logical_bytes: 10,
            requested_workers: 1,
            aggregate_logical_bytes: 10,
            fingerprint: None,
        }),
    )
    .unwrap();
    let (state, effects) = complete_run_started(state, &effects);
    let create = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::CreateWorker(_))
    });
    let (state, effects) = transition(
        state,
        RunEvent::WorkerCreated(WorkerCreated {
            id: effect_id(create),
            worker: 0,
            reservation_id: reservation_id(create),
        }),
    )
    .unwrap();
    let (state, effects) = complete_materialization_verification(state, &effects);
    let baseline_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunBaseline(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::BaselineFinished(process_finished(baseline_id, ProcessTermination::Exit(0))),
    )
    .unwrap();
    let (state, effects) = complete_baseline_restoration(state, &effects);
    let RunEffect::AnalyzeFile(first) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };

    assert!(!first.final_target);

    let (next, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: first.id,
            spool: None,
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();

    assert_eq!(next.phase(), RunPhase::Analyze);
    assert!(effects.iter().any(|effect| matches!(
        effect,
        RunEffect::AnalyzeFile(value) if value.target.path == "src/b.py" && value.final_target
    )));
}

#[rstest::rstest]
#[case::processtermination_exit_0(ProcessTermination::Exit(0), MutationStatus::Survived)]
#[case::processtermination_exit_1(ProcessTermination::Exit(1), MutationStatus::Killed)]
#[case::processtermination_timeout(ProcessTermination::Timeout, MutationStatus::Timeout)]
#[case::processtermination_outofmemory(
    ProcessTermination::OutOfMemory,
    MutationStatus::OutOfMemory
)]
#[case::processtermination_processlimit(
    ProcessTermination::ProcessLimit,
    MutationStatus::ProcessLimit
)]
#[case::processtermination_cancelled(ProcessTermination::Cancelled, MutationStatus::NotRun)]
fn every_process_termination_is_classified_by_the_machine(
    #[case] termination: ProcessTermination,
    #[case] expected: MutationStatus,
) {
    let (state, effects) = waiting_for_candidate();
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(fixture_candidate(1)),
        }),
    )
    .unwrap();
    let apply_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutationApplied(MutationApplied {
            id: apply_id,
            worker: 0,
        }),
    )
    .unwrap();
    let (state, effects) = complete_mutant_started(state, &effects);
    let mutant_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunMutant(_))
    }));
    let (_, effects) = transition(
        state,
        RunEvent::MutantFinished(process_finished(mutant_id, termination)),
    )
    .unwrap();

    assert!(effects.iter().any(|effect| matches!(
        effect,
        RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::MutantFinished(value)
                if value.outcome.status() == expected)
    )));
}

#[test]
#[allow(
    clippy::too_many_lines,
    reason = "the bounded scheduling scenario is kept as one end-to-end test"
)]
fn max_mutants_reports_remaining_candidates_as_not_run_in_stable_order() {
    let mut raw = fixture_raw_config();
    raw.limits.max_mutants = 1;
    let (state, effects) = waiting_for_analysis_with(
        RunConfig::try_from(raw)
            .unwrap()
            .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
            .unwrap(),
    );
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "two".to_owned(),
                records: 2,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(fixture_candidate(1)),
        }),
    )
    .unwrap();
    let apply_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutationApplied(MutationApplied {
            id: apply_id,
            worker: 0,
        }),
    )
    .unwrap();
    let (state, effects) = complete_mutant_started(state, &effects);
    let mutant_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunMutant(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutantFinished(process_finished(mutant_id, ProcessTermination::Exit(1))),
    )
    .unwrap();
    let finished_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: finished_id }),
    )
    .unwrap();
    let reset_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResetWorker(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::WorkerReset(WorkerReset {
            id: reset_id,
            worker: 0,
        }),
    )
    .unwrap();
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (next, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(fixture_candidate(2)),
        }),
    )
    .unwrap();
    let (next, effects) = complete_mutant_started(next, &effects);

    assert_eq!(next.summary().killed, 1);
    assert_eq!(next.exit_code(), 4);
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::RunMutant(_)))
    );
    assert!(effects.iter().any(|effect| matches!(
        effect,
        RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::MutantFinished(value)
                if value.outcome.status() == MutationStatus::NotRun && value.candidate.sequence == 2)
    )));
    let finished_id = effect_id(find_effect(
        &effects,
        |effect| matches!(effect, RunEffect::EmitOutput(value) if matches!(&value.event, OutputEvent::MutantFinished(_))),
    ));
    let (next, _) = transition(
        next,
        RunEvent::OutputEmitted(OutputEmitted { id: finished_id }),
    )
    .unwrap();
    assert_eq!(next.summary().not_run, 1);
}

#[test]
fn completion_ledger_stays_bounded_across_ten_thousand_mutants() {
    let mut raw = fixture_raw_config();
    raw.limits.max_mutants = 10_000;
    let (state, effects) = waiting_for_analysis_with(
        RunConfig::try_from(raw)
            .unwrap()
            .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
            .unwrap(),
    );
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (mut state, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "large".to_owned(),
                records: 10_000,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();
    let mut read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    for sequence in 1..=10_000 {
        let (next, effects) = transition(
            state,
            RunEvent::CandidateLoaded(CandidateLoaded {
                id: read_id,
                worker: 0,
                candidate: Some(fixture_candidate(sequence)),
            }),
        )
        .unwrap();
        state = next;
        let apply_id = effect_id(find_effect(&effects, |effect| {
            matches!(effect, RunEffect::ApplyMutation(_))
        }));
        let (next, effects) = transition(
            state,
            RunEvent::MutationApplied(MutationApplied {
                id: apply_id,
                worker: 0,
            }),
        )
        .unwrap();
        state = next;
        let (next, effects) = complete_mutant_started(state, &effects);
        state = next;
        let mutant_id = effect_id(find_effect(&effects, |effect| {
            matches!(effect, RunEffect::RunMutant(_))
        }));
        let (next, effects) = transition(
            state,
            RunEvent::MutantFinished(process_finished(mutant_id, ProcessTermination::Exit(1))),
        )
        .unwrap();
        state = next;
        let finished_id = effect_id(find_effect(&effects, |effect| {
            matches!(effect, RunEffect::EmitOutput(_))
        }));
        let (next, effects) = transition(
            state,
            RunEvent::OutputEmitted(OutputEmitted { id: finished_id }),
        )
        .unwrap();
        state = next;
        let reset_id = effect_id(find_effect(&effects, |effect| {
            matches!(effect, RunEffect::ResetWorker(_))
        }));
        let (next, effects) = transition(
            state,
            RunEvent::WorkerReset(WorkerReset {
                id: reset_id,
                worker: 0,
            }),
        )
        .unwrap();
        state = next;

        assert!(state.completion_ledger_entries() <= state.pending_count());
        read_id = effect_id(find_effect(&effects, |effect| {
            matches!(effect, RunEffect::ReadCandidate(_))
        }));
    }
    let (state, _) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: None,
        }),
    )
    .unwrap();
    assert_eq!(state.completion_ledger_entries(), 0);
    assert_eq!(state.summary().killed, 10_000);
}

#[derive(Clone, Copy, Debug)]
enum ScheduleAction {
    DiskStop,
    Complete(usize),
    Cancel,
    Deadline,
    Fail(usize),
}

#[derive(Clone, Copy, Debug)]
enum ScheduleFilter {
    All,
    Explicit,
    Ordered,
    Sample,
}

#[derive(Debug)]
struct ScheduleHarness {
    state: RunState,
    pending: Vec<RunEffect>,
    candidates: Vec<MutationCandidate>,
    completion_classes: Vec<u8>,
    next_candidate: usize,
    effect_ids: BTreeSet<EffectId>,
    output_events: Vec<(EffectId, OutputEvent)>,
    failed_output_ids: BTreeSet<EffectId>,
    scheduled_candidates: BTreeSet<String>,
    ledger: BTreeMap<String, MutationStatus>,
    stop_requested: bool,
    jobs: usize,
    session: bool,
    effect_trace: Vec<ScheduleTrace>,
    apply_mutation_count: usize,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum ScheduleTrace {
    FailureDiagnostic,
    Cleanup,
    RunFinished,
    Other,
}

impl ScheduleHarness {
    fn new(
        candidate_count: usize,
        jobs: usize,
        filter: ScheduleFilter,
        session: bool,
        completion_classes: Vec<u8>,
    ) -> Self {
        Self::new_with_max_mutants(
            candidate_count,
            jobs,
            filter,
            session,
            completion_classes,
            None,
        )
    }

    fn new_with_max_mutants(
        candidate_count: usize,
        jobs: usize,
        filter: ScheduleFilter,
        session: bool,
        completion_classes: Vec<u8>,
        max_mutants: Option<usize>,
    ) -> Self {
        Self::new_with_resource_control(
            candidate_count,
            jobs,
            filter,
            session,
            completion_classes,
            max_mutants,
            hoimin_core::ResourceControl {
                mode: ResourceMode::Hard,
                mechanism: "test_supplied_hard".into(),
            },
        )
    }

    fn new_with_resource_control(
        candidate_count: usize,
        jobs: usize,
        filter: ScheduleFilter,
        session: bool,
        completion_classes: Vec<u8>,
        max_mutants: Option<usize>,
        resource_control: hoimin_core::ResourceControl,
    ) -> Self {
        let candidates: Vec<_> = (1..=candidate_count)
            .map(|sequence| fixture_candidate(u64::try_from(sequence).unwrap()))
            .collect();
        let mut raw = fixture_raw_config();
        raw.limits.jobs = jobs;
        if let Some(max_mutants) = max_mutants {
            raw.limits.max_mutants = max_mutants;
        }
        if session {
            raw.session = Some(hoimin_core::SessionConfig {
                path: "session.sqlite3".into(),
            });
        }
        let config = RunConfig::try_from(raw)
            .unwrap()
            .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
            .unwrap();
        let candidate_ids: Vec<_> = candidates
            .iter()
            .rev()
            .map(|candidate| candidate.id.clone())
            .collect();
        let selection = match filter {
            ScheduleFilter::All => RunSelection::all(),
            ScheduleFilter::Explicit => explicit_selection(candidate_ids),
            ScheduleFilter::Ordered => ordered_selection(candidate_ids),
            ScheduleFilter::Sample => RunSelection::ordered(
                candidate_ids.clone(),
                VerificationSelection::sample(
                    candidate_count,
                    hoimin_core::VerificationSampling::new(100, 42, candidate_ids).unwrap(),
                )
                .unwrap(),
            )
            .unwrap(),
        };
        let state = RunState::with_selection("schedule-run", config, selection, resource_control);
        let (state, effects) = transition(state, RunEvent::StartRequested(StartRequested)).unwrap();
        let mut harness = Self {
            state,
            pending: Vec::new(),
            candidates,
            completion_classes,
            next_candidate: 0,
            effect_ids: BTreeSet::new(),
            output_events: Vec::new(),
            failed_output_ids: BTreeSet::new(),
            scheduled_candidates: BTreeSet::new(),
            ledger: BTreeMap::new(),
            stop_requested: false,
            jobs,
            session,
            effect_trace: Vec::new(),
            apply_mutation_count: 0,
        };
        harness.register(effects);
        harness
    }

    fn register(&mut self, effects: Vec<RunEffect>) {
        for effect in effects {
            assert!(
                self.effect_ids.insert(effect.id()),
                "effect id {:?} was allocated more than once",
                effect.id()
            );
            if let RunEffect::EmitOutput(output) = &effect {
                if self.stop_requested
                    && let OutputEvent::MutantStarted(started) = &output.event
                {
                    self.ledger
                        .entry(started.mutant_id.clone())
                        .or_insert(MutationStatus::NotRun);
                }
                if let OutputEvent::MutantFinished(finished) = &output.event {
                    self.ledger
                        .insert(finished.candidate.id.clone(), finished.outcome.status());
                }
                self.output_events.push((output.id, output.event.clone()));
            }
            if matches!(effect, RunEffect::ApplyMutation(_)) {
                self.apply_mutation_count += 1;
            }
            self.effect_trace.push(match &effect {
                RunEffect::EmitOutput(output)
                    if matches!(&output.event, OutputEvent::Diagnostic(value)
                        if value.code == "schedule.effect") =>
                {
                    ScheduleTrace::FailureDiagnostic
                }
                RunEffect::Cleanup(_) => ScheduleTrace::Cleanup,
                RunEffect::EmitOutput(output)
                    if matches!(&output.event, OutputEvent::RunFinished(_)) =>
                {
                    ScheduleTrace::RunFinished
                }
                _ => ScheduleTrace::Other,
            });
            self.pending.push(effect);
        }
    }

    fn apply(&mut self, action: ScheduleAction) {
        if self.state.phase() == RunPhase::Finished {
            return;
        }
        match action {
            ScheduleAction::Complete(index) => self.complete(index),
            ScheduleAction::Cancel => self.stop(RunEvent::CancellationRequested),
            ScheduleAction::Deadline => self.stop(RunEvent::DeadlineReached),
            ScheduleAction::DiskStop => self.stop(disk_stop(1024)),
            ScheduleAction::Fail(index) => self.fail(index),
        }
    }

    fn complete(&mut self, index: usize) {
        assert!(
            !self.pending.is_empty(),
            "unfinished machine has no pending effect"
        );
        let index = index % self.pending.len();
        let effect = self.pending.remove(index);
        let event = self.completion_for(&effect);
        let (state, effects) = transition(self.state.clone(), event).unwrap();
        self.state = state;
        self.register(effects);
    }

    fn stop(&mut self, event: RunEvent) {
        if self.stop_requested {
            self.complete(0);
            return;
        }
        self.stop_requested = true;
        self.classify_uncompleted_as_not_run();
        let (state, effects) = transition(self.state.clone(), event).unwrap();
        self.state = state;
        self.pending
            .retain(|effect| self.state.is_effect_pending(effect.id()));
        self.register(effects);
    }

    fn fail(&mut self, index: usize) {
        assert!(
            !self.pending.is_empty(),
            "unfinished machine has no pending effect"
        );
        let fail_candidates: Vec<_> = self
            .pending
            .iter()
            .filter(|effect| match effect {
                RunEffect::EmitOutput(output) => matches!(
                    &output.event,
                    OutputEvent::MutantStarted(_) | OutputEvent::MutantFinished(_)
                ),
                _ => true,
            })
            .collect();
        if fail_candidates.is_empty() {
            self.complete(index);
            return;
        }
        let effect = fail_candidates[index % fail_candidates.len()];
        if matches!(effect, RunEffect::EmitOutput(_)) {
            self.failed_output_ids.insert(effect.id());
        }
        if let RunEffect::ReadCandidate(read) = effect
            && let CandidateReadTarget::Id(id) = &read.target
        {
            // A failed indexed body cannot be reported; other accepted IDs still must be.
            self.scheduled_candidates.remove(id);
            self.ledger.remove(id);
        }
        let failed = EffectFailed::other(effect.id(), "schedule.effect", "generated failure");
        self.stop_requested = true;
        self.classify_uncompleted_as_not_run();
        let (state, effects) =
            transition(self.state.clone(), RunEvent::EffectFailed(failed)).unwrap();
        self.state = state;
        self.pending
            .retain(|effect| self.state.is_effect_pending(effect.id()));
        self.register(effects);
    }

    fn classify_uncompleted_as_not_run(&mut self) {
        for mutant_id in &self.scheduled_candidates {
            self.ledger
                .entry(mutant_id.clone())
                .or_insert(MutationStatus::NotRun);
        }
    }

    fn complete_until(&mut self, predicate: impl Fn(&RunEffect) -> bool) {
        self.complete_until_with_limit(predicate, 128);
    }

    fn complete_until_with_limit(&mut self, predicate: impl Fn(&RunEffect) -> bool, limit: usize) {
        for _ in 0..limit {
            if self.pending.iter().any(&predicate) {
                return;
            }
            self.complete(0);
        }
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("target effect was not produced within the completion cap") })(
                )
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("target effect was not produced within the completion cap")
            }
        }
    }

    fn fail_where(&mut self, predicate: fn(&RunEffect) -> bool) {
        let eligible: Vec<_> = self
            .pending
            .iter()
            .filter(|effect| match effect {
                RunEffect::EmitOutput(output) => matches!(
                    &output.event,
                    OutputEvent::MutantStarted(_) | OutputEvent::MutantFinished(_)
                ),
                _ => true,
            })
            .collect();
        let index = eligible
            .iter()
            .position(|effect| predicate(effect))
            .expect("target effect must be pending and failure-eligible");
        self.fail(index);
    }

    fn assert_failure_diagnostic_precedes_cleanup_and_terminal(&self) {
        let diagnostics: Vec<_> = self
            .effect_trace
            .iter()
            .enumerate()
            .filter_map(|(index, trace)| {
                (*trace == ScheduleTrace::FailureDiagnostic).then_some(index)
            })
            .collect();
        assert_eq!(diagnostics.len(), 1);
        let cleanup = self
            .effect_trace
            .iter()
            .position(|trace| *trace == ScheduleTrace::Cleanup)
            .expect("failure path must clean up");
        let terminal = self
            .effect_trace
            .iter()
            .position(|trace| *trace == ScheduleTrace::RunFinished)
            .expect("failure path must emit a terminal report");
        assert!(diagnostics[0] < cleanup);
        assert!(cleanup < terminal);
    }

    #[allow(
        clippy::too_many_lines,
        reason = "the exhaustive public effect-to-completion adapter is kept together for auditability"
    )]
    fn completion_for(&mut self, effect: &RunEffect) -> RunEvent {
        match effect {
            RunEffect::ResolveTargets(resolve) => RunEvent::TargetsResolved(TargetsResolved {
                id: resolve.id,
                targets: vec![TargetSlice {
                    path: "src/calc.py".into(),
                    lines: Vec::new(),
                    symbols: Vec::new(),
                }],
            }),
            RunEffect::Preflight(preflight) => RunEvent::PreflightCompleted(PreflightCompleted {
                id: preflight.id,
                per_worker_logical_bytes: 10,
                requested_workers: u32::try_from(self.jobs).unwrap(),
                aggregate_logical_bytes: 10 * u64::try_from(self.jobs).unwrap(),
                fingerprint: self.session.then_some(RunFingerprint::from_bytes([7; 32])),
            }),
            RunEffect::CreateWorker(create) => RunEvent::WorkerCreated(WorkerCreated {
                id: create.id(),
                worker: create.worker(),
                reservation_id: create.reservation_id(),
            }),
            RunEffect::RunBaseline(process) => {
                RunEvent::BaselineFinished(schedule_process_finished(
                    process.id,
                    process.context.worker,
                    ProcessTermination::Exit(0),
                ))
            }
            RunEffect::ObserveRemainingBudget(observe) => {
                RunEvent::RemainingBudgetObserved(RemainingBudgetObserved {
                    id: observe.id,
                    remaining: Duration::from_hours(24),
                })
            }
            RunEffect::AnalyzeFile(analyze) => RunEvent::AnalysisFinished(AnalysisFinished {
                id: analyze.id,
                spool: Some(CandidateSpoolRef {
                    token: "generated-candidates".to_owned(),
                    records: u64::try_from(self.candidates.len()).unwrap(),
                }),
                truncated: false,
                diagnostics: Vec::new(),
            }),
            RunEffect::ReadCandidate(read) => {
                let candidate = match &read.target {
                    CandidateReadTarget::Next => {
                        let candidate = self.candidates.get(self.next_candidate).cloned();
                        if candidate.is_some() {
                            self.next_candidate += 1;
                        }
                        candidate
                    }
                    CandidateReadTarget::Id(id) => self.candidates[..self.next_candidate]
                        .iter()
                        .rev()
                        .find(|candidate| candidate.id == *id)
                        .cloned(),
                };
                if let Some(candidate) = &candidate {
                    self.scheduled_candidates.insert(candidate.id.clone());
                }
                RunEvent::CandidateLoaded(CandidateLoaded {
                    id: read.id,
                    worker: read.worker,
                    candidate,
                })
            }
            RunEffect::ApplyMutation(apply) => RunEvent::MutationApplied(MutationApplied {
                id: apply.id,
                worker: apply.worker,
            }),
            RunEffect::RunMutant(process) => {
                let mutant_id = &process.context.mutant_id;
                let sequence = mutant_id
                    .strip_prefix('m')
                    .unwrap()
                    .parse::<usize>()
                    .unwrap();
                let class =
                    self.completion_classes[(sequence - 1) % self.completion_classes.len()] % 7;
                let (status, termination) = match class {
                    0 => (MutationStatus::Killed, ProcessTermination::Exit(1)),
                    1 => (MutationStatus::Survived, ProcessTermination::Exit(0)),
                    2 => (MutationStatus::Timeout, ProcessTermination::Timeout),
                    3 => (MutationStatus::OutOfMemory, ProcessTermination::OutOfMemory),
                    4 => (
                        MutationStatus::ProcessLimit,
                        ProcessTermination::ProcessLimit,
                    ),
                    5 => (MutationStatus::NotRun, ProcessTermination::Cancelled),
                    _ => (MutationStatus::Error, ProcessTermination::Exit(0)),
                };
                self.ledger.insert(mutant_id.clone(), status);
                let mut finished =
                    schedule_process_finished(process.id, process.context.worker, termination);
                // Class six models incomplete output, whose error status must agree with the ledger.
                if class == 6 {
                    finished.output_state = hoimin_core::ProcessOutputState::CloseTimedOut;
                }
                RunEvent::MutantFinished(finished)
            }
            RunEffect::ResetWorker(reset) => RunEvent::WorkerReset(WorkerReset {
                id: reset.id,
                worker: reset.worker,
            }),
            RunEffect::VerifyOriginals(verify) => RunEvent::OriginalsVerified(OriginalsVerified {
                id: verify.id,
                checkpoint: verify.checkpoint,
            }),
            RunEffect::LoadSession(load) => RunEvent::SessionLoaded(SessionLoaded {
                id: load.id,
                outcome: SessionLoadOutcome::Fresh(hoimin_core::ResumeFreshReason::NoPriorRun),
            }),
            RunEffect::LookupStoredResult(lookup) => {
                RunEvent::StoredResultLoaded(StoredResultLoaded {
                    id: lookup.id,
                    worker: lookup.worker,
                    result: None,
                })
            }
            RunEffect::BeginSession(begin) => RunEvent::SessionStarted(SessionStarted {
                id: begin.id,
                run_id: begin.run_id.clone(),
            }),
            RunEffect::PersistResult(persist) => RunEvent::ResultPersisted(ResultPersisted {
                id: persist.id,
                worker: persist.worker,
                run_id: persist.result.run_id.clone(),
                mutant_id: persist.result.candidate.id.clone(),
            }),
            RunEffect::FinishSession(finish) => RunEvent::SessionFinished(SessionFinished {
                id: finish.id,
                run_id: finish.run_id.clone(),
                complete: finish.complete,
            }),
            RunEffect::EmitOutput(output) => {
                RunEvent::OutputEmitted(OutputEmitted { id: output.id })
            }
            RunEffect::Cleanup(cleanup) => RunEvent::CleanupFinished(CleanupFinished {
                id: cleanup.id,
                released_reservations: cleanup.reservations.clone(),
            }),
        }
    }

    fn finish(mut self, actions: &[ScheduleAction]) -> Self {
        for action in actions.iter().take(64).copied() {
            self.apply(action);
        }
        for _ in 0..1_024 {
            if self.state.phase() == RunPhase::Finished {
                break;
            }
            self.complete(0);
        }
        assert_eq!(self.state.phase(), RunPhase::Finished);

        let output_events: Vec<_> = self
            .output_events
            .iter()
            .filter(|(id, _)| {
                !self.state.is_effect_retired(*id) && !self.failed_output_ids.contains(id)
            })
            .map(|(_, event)| event)
            .collect();
        let summaries: Vec<_> = output_events
            .iter()
            .filter_map(|event| match event {
                OutputEvent::RunFinished(summary) => Some(summary),
                _ => None,
            })
            .collect();
        assert_eq!(
            summaries.len(),
            1,
            "RunFinished must be emitted exactly once"
        );
        let mut started = BTreeMap::new();
        let mut finished = BTreeMap::new();
        for event in &output_events {
            match event {
                OutputEvent::MutantStarted(value) => {
                    *started.entry(value.mutant_id.clone()).or_insert(0_u64) += 1;
                }
                OutputEvent::MutantFinished(value) => {
                    *finished.entry(value.candidate.id.clone()).or_insert(0_u64) += 1;
                    assert_eq!(
                        self.ledger.get(&value.candidate.id),
                        Some(&value.outcome.status()),
                        "generated completion ledger disagrees for {}",
                        value.candidate.id
                    );
                }
                _ => {}
            }
        }
        assert_eq!(started, finished);
        assert_eq!(
            started.keys().cloned().collect::<BTreeSet<_>>(),
            self.scheduled_candidates
        );
        assert!(started.values().all(|count| *count == 1));

        let mut expected = MutationSummary::default();
        for status in self.ledger.values().copied() {
            match status {
                MutationStatus::Killed => expected.killed += 1,
                MutationStatus::Survived => expected.survived += 1,
                MutationStatus::Timeout => expected.timeout += 1,
                MutationStatus::OutOfMemory => expected.out_of_memory += 1,
                MutationStatus::ProcessLimit => expected.process_limit += 1,
                MutationStatus::Error => expected.error += 1,
                MutationStatus::NotRun => expected.not_run += 1,
            }
        }
        let actual = &summaries[0].counts;
        assert_eq!(actual.killed, expected.killed);
        assert_eq!(actual.survived, expected.survived);
        assert_eq!(actual.timeout, expected.timeout);
        assert_eq!(actual.out_of_memory, expected.out_of_memory);
        assert_eq!(actual.process_limit, expected.process_limit);
        assert_eq!(actual.error, expected.error);
        assert_eq!(actual.not_run, expected.not_run);

        let mut sequence = ReportSequence::new();
        for event in output_events {
            sequence.observe(event).unwrap();
        }
        self
    }
}

fn schedule_process_finished(
    id: EffectId,
    worker: u32,
    termination: ProcessTermination,
) -> ProcessFinished {
    ProcessFinished {
        id,
        worker: Some(worker),
        termination,
        output_state: ProcessOutputState::Complete,
        output: hoimin_core::OutputSpoolRef {
            token: "generated-output".to_owned(),
            retained: 0,
            observed: 0,
        },
        elapsed: Duration::from_millis(5),
        resource_mode: ResourceMode::Hard,
    }
}

fn schedule_action_strategy() -> impl Strategy<Value = ScheduleAction> {
    prop_oneof![
        8 => any::<usize>().prop_map(ScheduleAction::Complete),
        1 => Just(ScheduleAction::Cancel),
        1 => Just(ScheduleAction::Deadline),
        1 => Just(ScheduleAction::DiskStop),
        1 => any::<usize>().prop_map(ScheduleAction::Fail),
    ]
}

#[test]
fn deadline_during_pending_session_finish_does_not_reemit_cleanup_or_run_finished() {
    let mut harness = ScheduleHarness::new(0, 2, ScheduleFilter::All, true, vec![0]);
    harness.complete_until(|effect| matches!(effect, RunEffect::FinishSession(_)));

    assert_eq!(
        harness
            .effect_trace
            .iter()
            .filter(|trace| **trace == ScheduleTrace::Cleanup)
            .count(),
        1
    );
    assert_eq!(
        harness
            .effect_trace
            .iter()
            .filter(|trace| **trace == ScheduleTrace::RunFinished)
            .count(),
        1
    );

    harness.stop(RunEvent::DeadlineReached);

    assert_eq!(
        harness
            .effect_trace
            .iter()
            .filter(|trace| **trace == ScheduleTrace::Cleanup)
            .count(),
        1
    );
    assert_eq!(
        harness
            .effect_trace
            .iter()
            .filter(|trace| **trace == ScheduleTrace::RunFinished)
            .count(),
        1
    );
    assert!(
        harness
            .pending
            .iter()
            .any(|effect| matches!(effect, RunEffect::FinishSession(_)))
    );
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(128))]

    #[test]
    fn worker_creation_barrier_waits_for_every_completion_order(
        priorities in prop::collection::vec(any::<u8>(), 1..6),
    ) {
        // each generated priority determines a real worker completion order.
        let mut raw = fixture_raw_config();
        raw.limits.jobs = priorities.len();
        let config = RunConfig::try_from(raw).unwrap()
            .with_environment(hoimin_core::EnvironmentSnapshot::Untracked).unwrap();
        let (state, effects) = waiting_for_preflight_with(config);
        let (mut state, effects) = complete_run_started(state, &effects);
        let creates: Vec<_> = effects.iter().filter_map(created_worker_request).collect();

        prop_assert_eq!(creates.len(), priorities.len());
        let mut order: Vec<_> = (0..priorities.len()).collect();
        order.sort_by_key(|index| priorities[*index]);

        // Act and assert: no prefix may open the materialization verification barrier.
        for (completed, index) in order.into_iter().enumerate() {
            let (id, worker, reservation_id) = creates[index];
            let (next, effects) = transition(state, RunEvent::WorkerCreated(WorkerCreated {
                id, worker, reservation_id,
            })).unwrap();
            state = next;
            if completed + 1 < creates.len() {
                prop_assert!(effects.is_empty());
                prop_assert_eq!(state.phase(), RunPhase::Copy);
            } else {
                prop_assert_eq!(state.phase(), RunPhase::MaterializationVerification);
                prop_assert_eq!(effects.len(), 1);
                let RunEffect::VerifyOriginals(verify) = &effects[0] else {
                    panic!("expected verification after all workers: {effects:?}");
                };
                prop_assert_eq!(verify.checkpoint, IntegrityCheckpoint::PostMaterialization);
            }
        }
    }

    #[test]
    fn adversarial_schedule_preserves_terminal_report_invariants(
        candidate_count in 0usize..7,
        jobs in 1usize..4,
        filter in 0u8..3,
        session in any::<bool>(),
        completion_classes in prop::collection::vec(0u8..7, 1..7),
        actions in prop::collection::vec(schedule_action_strategy(), 0..65),
    ) {
        let filter = [ScheduleFilter::All, ScheduleFilter::Explicit, ScheduleFilter::Ordered][usize::from(filter)];
        ScheduleHarness::new(candidate_count, jobs, filter, session, completion_classes)
            .finish(&actions);
    }

    #[test]
    fn adversarial_schedule_regression_111_ordered_cancellation(
        candidate_count in 2usize..7,
        complete_steps in 7usize..15,
    ) {
        let mut actions = vec![ScheduleAction::Complete(0); complete_steps];
        actions.push(ScheduleAction::Cancel);
        // pins: issue #111
        ScheduleHarness::new(
            candidate_count,
            3,
            ScheduleFilter::Ordered,
            false,
            vec![0, 1, 2, 3, 4, 5],
        )
        .finish(&actions);
    }

    #[test]
    fn adversarial_schedule_regression_112_empty_ordered_spool(
        jobs in 1usize..4,
        actions in prop::collection::vec(schedule_action_strategy(), 0..17),
    ) {
        // pins: issue #112
        ScheduleHarness::new(0, jobs, ScheduleFilter::Ordered, false, vec![0])
            .finish(&actions);
    }

    #[test]
    fn adversarial_schedule_regression_113_persistence_interruption(
        completion_class in 0u8..6,
    ) {
        let mut harness = ScheduleHarness::new(
            3,
            1,
            ScheduleFilter::Ordered,
            true,
            vec![completion_class],
        );
        harness.complete_until_with_limit(|effect| matches!(effect, RunEffect::PersistResult(_)), 32);

        assert!(harness.pending.iter().any(|effect| matches!(effect, RunEffect::PersistResult(_))));
        // pins: issue #113
        harness.finish(&[ScheduleAction::Cancel]);
    }
}

fn ordered_collection_with_pending_read(
    candidate_count: usize,
    discovered_count: usize,
    jobs: usize,
) -> (ScheduleHarness, RunEvent) {
    let mut harness = ScheduleHarness::new(
        candidate_count,
        jobs,
        ScheduleFilter::Ordered,
        false,
        vec![0],
    );
    harness.complete_until(|effect| matches!(effect, RunEffect::ReadCandidate(_)));
    for _ in 0..discovered_count {
        let index = harness
            .pending
            .iter()
            .position(|effect| matches!(effect, RunEffect::ReadCandidate(_)))
            .unwrap();
        harness.complete(index);
    }
    let read = harness
        .pending
        .iter()
        .find(|effect| matches!(effect, RunEffect::ReadCandidate(_)))
        .unwrap()
        .clone();
    let RunEffect::ReadCandidate(read) = read else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let late_completion = RunEvent::CandidateLoaded(CandidateLoaded {
        id: read.id,
        worker: read.worker,
        candidate: harness.candidates.get(discovered_count).cloned(),
    });
    (harness, late_completion)
}

fn reported_candidate_ids(harness: &ScheduleHarness) -> Vec<String> {
    harness
        .output_events
        .iter()
        .filter_map(|(_, event)| match event {
            OutputEvent::MutantFinished(result) => Some(result.candidate.id.clone()),
            _ => None,
        })
        .collect()
}

#[rstest::rstest]
#[case::value_0(0, &[])]
#[case::value_1(1, &["m1"])]
#[case::value_3(3, &["m3", "m2", "m1"])]
fn ordered_collection_stop_reports_discovered_boundary_prefix(
    #[case] discovered: usize,
    #[case] expected: &[&str],
) {
    let (harness, _) = ordered_collection_with_pending_read(3, discovered, 3);

    let finished = harness.finish(&[ScheduleAction::Cancel]);

    assert_eq!(reported_candidate_ids(&finished), expected);
    assert_eq!(finished.state.summary().not_run, discovered as u64);
    assert_eq!(finished.apply_mutation_count, 0);
}

#[test]
fn ordered_discovery_failure_after_all_selected_ids_prevents_dispatch() {
    // every selected ID was found, but the next spool read has not completed.
    let (mut harness, _) = ordered_collection_with_pending_read(3, 3, 2);

    assert_eq!(harness.apply_mutation_count, 0);

    // represent a corrupt trailing record through the real effect-failure boundary.
    harness.fail_where(|effect| matches!(effect, RunEffect::ReadCandidate(_)));
    let finished = harness.finish(&[]);

    // validation never committed dispatch; accepted IDs are reported in request order.
    assert_eq!(finished.apply_mutation_count, 0);
    assert_eq!(reported_candidate_ids(&finished), ["m3", "m2", "m1"]);
    assert_eq!(finished.state.summary().not_run, 3);
    assert_eq!(finished.state.exit_code(), 2);
    finished.assert_failure_diagnostic_precedes_cleanup_and_terminal();
}

fn assert_stop_during_indexed_read(stop: RunEvent, repeated: bool, expected_exit: i32) {
    // Arrange: discovery is complete and the first requested body is still in flight.
    let mut harness = ScheduleHarness::new(3, 2, ScheduleFilter::Ordered, false, vec![0]);
    harness.complete_until(|effect| {
        matches!(effect, RunEffect::ReadCandidate(read)
            if read.target == CandidateReadTarget::Id("m3".into()))
    });
    let mut retired_completions = Vec::new();
    let RunEffect::ReadCandidate(read) = find_effect(&harness.pending, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    retired_completions.push(CandidateLoaded {
        id: read.id,
        worker: read.worker,
        candidate: Some(fixture_candidate(3)),
    });

    // Act: retire the pending body fetch, optionally again while its NotRun fetch is pending.
    harness.stop(stop.clone());
    if repeated {
        harness.complete_until(|effect| matches!(effect, RunEffect::ReadCandidate(_)));
        let RunEffect::ReadCandidate(read) = find_effect(&harness.pending, |effect| {
            matches!(effect, RunEffect::ReadCandidate(_))
        }) else {
            {
                // Test failure reporting only; a passing scenario cannot execute this expression.
                #[cfg(coverage_nightly)]
                {
                    (#[coverage(off)]
                    || -> ! { unreachable!() })()
                }
                #[cfg(not(coverage_nightly))]
                {
                    unreachable!()
                }
            }
        };
        retired_completions.push(CandidateLoaded {
            id: read.id,
            worker: read.worker,
            candidate: Some(fixture_candidate(3)),
        });
        let (state, effects) = transition(harness.state.clone(), stop).unwrap();
        harness.state = state;
        harness
            .pending
            .retain(|effect| harness.state.is_effect_pending(effect.id()));
        harness.register(effects);
    }

    // Assert: no retired body is accepted and discovery never resumes during the drain.
    for completion in retired_completions {
        let id = completion.id;
        assert_eq!(
            transition(harness.state.clone(), RunEvent::CandidateLoaded(completion)).unwrap_err(),
            MachineError::RetiredEffect(id)
        );
    }
    for _ in 0..128 {
        assert!(!harness.pending.iter().any(|effect| {
            matches!(effect, RunEffect::ReadCandidate(read)
                if read.target == CandidateReadTarget::Next)
        }));
        if harness.state.phase() == RunPhase::Finished {
            break;
        }
        harness.complete(0);
    }
    let finished = harness.finish(&[]);
    assert_eq!(reported_candidate_ids(&finished), ["m3", "m2", "m1"]);
    assert_eq!(finished.state.summary().not_run, 3);
    assert_eq!(finished.apply_mutation_count, 0);
    assert_eq!(finished.state.exit_code(), expected_exit);
}

macro_rules! indexed_read_stop_case {
    ($name:ident, $event:expr, $repeated:literal, $exit:literal) => {
        #[test]
        fn $name() {
            assert_stop_during_indexed_read($event, $repeated, $exit);
        }
    };
}

indexed_read_stop_case!(
    ordered_pending_indexed_read_survives_cancellation,
    RunEvent::CancellationRequested,
    false,
    130
);
indexed_read_stop_case!(
    ordered_pending_indexed_read_survives_deadline,
    RunEvent::DeadlineReached,
    false,
    4
);
indexed_read_stop_case!(
    ordered_pending_indexed_read_survives_disk_stop,
    disk_stop(1024),
    false,
    2
);
indexed_read_stop_case!(
    ordered_stopped_indexed_read_survives_repeated_cancellation,
    RunEvent::CancellationRequested,
    true,
    130
);
indexed_read_stop_case!(
    ordered_stopped_indexed_read_survives_repeated_deadline,
    RunEvent::DeadlineReached,
    true,
    4
);
indexed_read_stop_case!(
    ordered_stopped_indexed_read_survives_repeated_disk_stop,
    disk_stop(1024),
    true,
    2
);

fn assert_indexed_read_identity_rejected(candidate: Option<MutationCandidate>) {
    // Arrange: the requested body has a known identity independently of the returned payload.
    let mut harness = ScheduleHarness::new(3, 2, ScheduleFilter::Ordered, false, vec![0]);
    harness.complete_until(|effect| {
        matches!(effect, RunEffect::ReadCandidate(read)
            if read.target == CandidateReadTarget::Id("m3".into()))
    });
    let RunEffect::ReadCandidate(read) = find_effect(&harness.pending, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let received = candidate.as_ref().map(|candidate| candidate.id.clone());

    // Act.
    let error = transition(
        harness.state.clone(),
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read.id,
            worker: read.worker,
            candidate,
        }),
    )
    .unwrap_err();

    // Assert: absence is not EOF, and another body's identity cannot satisfy this request.
    assert_eq!(
        error,
        MachineError::CandidateIdentityMismatch {
            worker: read.worker,
            expected: "m3".into(),
            received,
        }
    );
    assert_eq!(error.code(), "machine.candidate.identity_mismatch");
    assert_eq!(harness.apply_mutation_count, 0);
}

#[test]
fn ordered_indexed_read_rejects_missing_body() {
    assert_indexed_read_identity_rejected(None);
}

#[test]
fn ordered_indexed_read_rejects_other_candidate_body() {
    assert_indexed_read_identity_rejected(Some(fixture_candidate(1)));
}

#[test]
fn ordered_indexed_read_failure_drains_other_ids_without_retrying_failed_body() {
    // Arrange.
    let mut harness = ScheduleHarness::new(3, 2, ScheduleFilter::Ordered, false, vec![0]);
    harness.complete_until(|effect| {
        matches!(effect, RunEffect::ReadCandidate(read)
            if read.target == CandidateReadTarget::Id("m3".into()))
    });

    // Act.
    harness.fail_where(|effect| matches!(effect, RunEffect::ReadCandidate(_)));
    let finished = harness.finish(&[]);

    // Assert: the unreadable body is consumed once; the remaining known IDs still get reports.
    assert_eq!(reported_candidate_ids(&finished), ["m2", "m1"]);
    assert_eq!(finished.state.summary().not_run, 2);
    assert_eq!(finished.apply_mutation_count, 0);
    assert_eq!(finished.state.exit_code(), 2);
    finished.assert_failure_diagnostic_precedes_cleanup_and_terminal();
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(128))]

    #[test]
    fn ordered_collection_stop_preserves_discovered_prefix_under_scheduling(
        candidate_count in 1usize..9,
        discovered_seed in 0usize..9,
        jobs in 1usize..4,
        stop_index in 0usize..3,
        completions in prop::collection::vec(any::<usize>(), 0..20),
    ) {
        let discovered = discovered_seed % (candidate_count + 1);
        let expected: Vec<_> = (1..=discovered).rev().map(|id| format!("m{id}")).collect();
        let (mut harness, _) =
            ordered_collection_with_pending_read(candidate_count, discovered, jobs);
        let actions: Vec<_> = completions.into_iter().map(ScheduleAction::Complete).collect();
        let stop = stop_cases()[stop_index].0.clone();

        harness.stop(stop);
        let finished = harness.finish(&actions);

        prop_assert_eq!(reported_candidate_ids(&finished), expected);
        prop_assert_eq!(finished.state.summary().not_run, discovered as u64);
        prop_assert_eq!(finished.apply_mutation_count, 0);
    }

    #[test]
    fn ordered_collection_stop_rejects_late_read_completion(
        candidate_count in 1usize..9,
        discovered_seed in 0usize..9,
        jobs in 1usize..4,
        stop_index in 0usize..3,
    ) {
        let discovered = discovered_seed % (candidate_count + 1);
        let (mut harness, late_completion) =
            ordered_collection_with_pending_read(candidate_count, discovered, jobs);
        let RunEvent::CandidateLoaded(read) = &late_completion else {
            unreachable!()
        };
        let read_id = read.id;
        let stop = stop_cases()[stop_index].0.clone();

        harness.stop(stop);

        let result = transition(harness.state, late_completion);

        prop_assert_eq!(result.unwrap_err(), MachineError::RetiredEffect(read_id));
    }

    #[test]
    fn ordered_ready_queue_obeys_generated_mutant_budget(
        candidate_count in 1usize..9,
        max_mutants in 1usize..10,
        jobs in 1usize..4,
        completions in prop::collection::vec(any::<usize>(), 0..40),
    ) {
        let expected_runs = candidate_count.min(max_mutants);
        let harness = ScheduleHarness::new_with_max_mutants(
            candidate_count, jobs, ScheduleFilter::Ordered, false, vec![0], Some(max_mutants),
        );
        let actions: Vec<_> = completions.into_iter().map(ScheduleAction::Complete).collect();

        let finished = harness.finish(&actions);

        prop_assert_eq!(finished.apply_mutation_count, expected_runs);
        prop_assert_eq!(finished.state.summary().killed, expected_runs as u64);
        prop_assert_eq!(finished.state.summary().not_run, (candidate_count - expected_runs) as u64);
        prop_assert_eq!(finished.ledger.len(), candidate_count);
    }
}

#[test]
fn ordered_scheduling_stops_real_mutants_at_max_mutants() {
    let harness = ScheduleHarness::new_with_max_mutants(
        3,
        1,
        ScheduleFilter::Ordered,
        false,
        vec![0],
        Some(1),
    )
    .finish(&[]);

    assert_eq!(harness.apply_mutation_count, 1);
    assert_eq!(harness.ledger.get("m3"), Some(&MutationStatus::Killed));
    assert_eq!(harness.ledger.get("m2"), Some(&MutationStatus::NotRun));
    assert_eq!(harness.ledger.get("m1"), Some(&MutationStatus::NotRun));
    assert_eq!(harness.state.summary().killed, 1);
    assert_eq!(harness.state.summary().not_run, 2);
    assert_eq!(harness.state.exit_code(), 4);
}

#[test]
fn ordered_scheduling_at_exact_max_mutants_is_complete() {
    let harness = ScheduleHarness::new_with_max_mutants(
        1,
        1,
        ScheduleFilter::Ordered,
        false,
        vec![0],
        Some(1),
    )
    .finish(&[]);

    assert_eq!(harness.apply_mutation_count, 1);
    assert_eq!(harness.ledger.get("m1"), Some(&MutationStatus::Killed));
    assert_eq!(harness.state.summary().not_run, 0);
    assert_eq!(harness.state.exit_code(), 0);
}

#[test]
fn adversarial_schedule_retries_failed_real_mutant_started_output() {
    let mut harness = ScheduleHarness::new(1, 1, ScheduleFilter::All, false, vec![0]);
    harness.complete_until(|effect| {
        matches!(effect, RunEffect::EmitOutput(output)
            if matches!(&output.event, OutputEvent::MutantStarted(_)))
    });
    harness.fail_where(|effect| {
        matches!(effect, RunEffect::EmitOutput(output)
            if matches!(&output.event, OutputEvent::MutantStarted(_)))
    });
    harness
        .finish(&[])
        .assert_failure_diagnostic_precedes_cleanup_and_terminal();
}

#[test]
fn adversarial_schedule_retries_failed_real_mutant_finished_output() {
    let mut harness = ScheduleHarness::new(1, 1, ScheduleFilter::All, false, vec![0]);
    harness.complete_until(|effect| {
        matches!(effect, RunEffect::EmitOutput(output)
            if matches!(&output.event, OutputEvent::MutantFinished(_)))
    });
    harness.fail_where(|effect| {
        matches!(effect, RunEffect::EmitOutput(output)
            if matches!(&output.event, OutputEvent::MutantFinished(_)))
    });
    harness
        .finish(&[])
        .assert_failure_diagnostic_precedes_cleanup_and_terminal();
}

#[test]
fn adversarial_schedule_retries_failed_synthetic_mutant_started_output() {
    let mut harness = ScheduleHarness::new(1, 1, ScheduleFilter::All, false, vec![0]);
    harness.complete_until(|effect| matches!(effect, RunEffect::ApplyMutation(_)));
    harness.stop(RunEvent::CancellationRequested);
    harness.fail_where(|effect| {
        matches!(effect, RunEffect::EmitOutput(output)
            if matches!(&output.event, OutputEvent::MutantStarted(_)))
    });
    harness
        .finish(&[])
        .assert_failure_diagnostic_precedes_cleanup_and_terminal();
}

#[test]
fn adversarial_schedule_retries_failed_synthetic_mutant_finished_output() {
    let mut harness = ScheduleHarness::new(1, 1, ScheduleFilter::All, false, vec![0]);
    harness.complete_until(|effect| matches!(effect, RunEffect::RunMutant(_)));
    harness.stop(RunEvent::CancellationRequested);
    harness.fail_where(|effect| {
        matches!(effect, RunEffect::EmitOutput(output)
            if matches!(&output.event, OutputEvent::MutantFinished(_)))
    });
    harness
        .finish(&[])
        .assert_failure_diagnostic_precedes_cleanup_and_terminal();
}

fn start_state() -> (RunState, Vec<RunEffect>) {
    transition(
        RunState::new("run-1", fixture_config(), test_resource_control()),
        RunEvent::StartRequested(StartRequested),
    )
    .unwrap()
}

fn waiting_for_cleanup() -> (RunState, hoimin_core::Cleanup) {
    let (state, effects) = waiting_for_analysis();
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(
            analysis_id,
            "analyzer.failed",
            "fixture",
        )),
    )
    .unwrap();
    let diagnostic_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
            if matches!(&value.event, OutputEvent::Diagnostic(_)))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: diagnostic_id }),
    )
    .unwrap();
    let RunEffect::Cleanup(cleanup) =
        find_effect(&effects, |effect| matches!(effect, RunEffect::Cleanup(_)))
    else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    (state, cleanup.clone())
}

fn waiting_for_baseline() -> (RunState, Vec<RunEffect>) {
    waiting_for_baseline_from(RunState::new(
        "run-1",
        fixture_config(),
        test_resource_control(),
    ))
}

fn waiting_for_baseline_from(initial_state: RunState) -> (RunState, Vec<RunEffect>) {
    waiting_for_baseline_with_targets(
        initial_state,
        vec![TargetSlice {
            path: "src/calc.py".into(),
            lines: Vec::new(),
            symbols: Vec::new(),
        }],
    )
}

fn waiting_for_baseline_with_targets(
    initial_state: RunState,
    targets: Vec<TargetSlice>,
) -> (RunState, Vec<RunEffect>) {
    let (state, effects) =
        transition(initial_state, RunEvent::StartRequested(StartRequested)).unwrap();
    let resolve_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResolveTargets(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::TargetsResolved(TargetsResolved {
            id: resolve_id,
            targets,
        }),
    )
    .unwrap();
    let preflight_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::Preflight(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::PreflightCompleted(PreflightCompleted {
            id: preflight_id,
            per_worker_logical_bytes: 10,
            requested_workers: 1,
            aggregate_logical_bytes: 10,
            fingerprint: None,
        }),
    )
    .unwrap();
    let (state, effects) = complete_run_started(state, &effects);
    let create = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::CreateWorker(_))
    });
    let (state, effects) = transition(
        state,
        RunEvent::WorkerCreated(WorkerCreated {
            id: effect_id(create),
            worker: 0,
            reservation_id: reservation_id(create),
        }),
    )
    .unwrap();
    complete_materialization_verification(state, &effects)
}

fn baseline_restoration_for(selection: RunSelection) -> (RunState, Vec<RunEffect>) {
    let initial_state = RunState::with_selection(
        "run-1",
        fixture_config(),
        selection,
        test_resource_control(),
    );
    let (state, effects) = waiting_for_baseline_from(initial_state);
    let baseline_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunBaseline(_))
    }));
    let mut baseline = process_finished(baseline_id, ProcessTermination::Exit(0));
    baseline.elapsed = Duration::from_secs(17);
    transition(state, RunEvent::BaselineFinished(baseline)).unwrap()
}

fn waiting_for_top_budget_observation() -> (RunState, Vec<RunEffect>) {
    let (state, effects) = baseline_restoration_for(ordered_selection(
        (1..=30).map(|id| format!("m{id}")).collect(),
    ));
    let output_id = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(_))
    })
    .id();
    let (state, emitted) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: output_id }),
    )
    .unwrap();
    assert_eq!(emitted, Vec::new());
    complete_baseline_restoration(state, &effects)
}

fn waiting_for_analysis() -> (RunState, Vec<RunEffect>) {
    waiting_for_analysis_with(fixture_config())
}

fn waiting_for_analysis_with(config: RunConfig) -> (RunState, Vec<RunEffect>) {
    let (state, effects) = waiting_for_baseline_with(config);
    complete_analysis_baseline(state, &effects)
}

fn waiting_for_baseline_with(config: RunConfig) -> (RunState, Vec<RunEffect>) {
    let (state, effects) = waiting_for_materialization_verification_with(config);
    complete_materialization_verification(state, &effects)
}

fn waiting_for_preflight_with(config: RunConfig) -> (RunState, Vec<RunEffect>) {
    let (state, preflight) = pending_preflight_with(config);
    transition(state, RunEvent::PreflightCompleted(preflight)).unwrap()
}

fn pending_preflight_with(config: RunConfig) -> (RunState, PreflightCompleted) {
    let session_enabled = config.session.config().is_some();
    let jobs = u32::try_from(config.limits.jobs.get()).unwrap();
    let initial_state = RunState::new("run-1", config, test_resource_control());
    let (state, effects) =
        transition(initial_state, RunEvent::StartRequested(StartRequested)).unwrap();
    let resolve_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResolveTargets(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::TargetsResolved(TargetsResolved {
            id: resolve_id,
            targets: vec![TargetSlice {
                path: "src/calc.py".into(),
                lines: Vec::new(),
                symbols: Vec::new(),
            }],
        }),
    )
    .unwrap();
    let preflight_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::Preflight(_))
    }));
    (
        state,
        PreflightCompleted {
            id: preflight_id,
            per_worker_logical_bytes: 10,
            requested_workers: jobs,
            aggregate_logical_bytes: 10 * u64::from(jobs),
            fingerprint: session_enabled.then_some(RunFingerprint::from_bytes([7; 32])),
        },
    )
}

fn waiting_for_materialization_verification_with(config: RunConfig) -> (RunState, Vec<RunEffect>) {
    let session_enabled = config.session.config().is_some();
    let resume = config.session.is_resume();
    let (state, effects) = waiting_for_preflight_with(config);
    let (mut state, mut effects) = (state, effects);
    if session_enabled {
        if resume {
            let id = effect_id(find_effect(&effects, |effect| {
                matches!(effect, RunEffect::LoadSession(_))
            }));
            (state, effects) = transition(
                state,
                RunEvent::SessionLoaded(SessionLoaded {
                    id,
                    outcome: SessionLoadOutcome::Resumed(SessionResumeRef {
                        run_id: "session-run".to_owned(),
                    }),
                }),
            )
            .unwrap();
        } else {
            let id = effect_id(find_effect(&effects, |effect| {
                matches!(effect, RunEffect::BeginSession(_))
            }));
            (state, effects) = transition(
                state,
                RunEvent::SessionStarted(SessionStarted {
                    id,
                    run_id: "session-run".to_owned(),
                }),
            )
            .unwrap();
        }
    }
    (state, effects) = complete_run_started(state, &effects);
    let creates: Vec<_> = effects.iter().filter_map(created_worker_request).collect();
    let mut produced = Vec::new();
    for (id, worker, reservation_id) in creates {
        (state, produced) = transition(
            state,
            RunEvent::WorkerCreated(WorkerCreated {
                id,
                worker,
                reservation_id,
            }),
        )
        .unwrap();
    }
    (state, produced)
}

fn complete_run_started(state: RunState, effects: &[RunEffect]) -> (RunState, Vec<RunEffect>) {
    let output_id = effect_id(find_effect(
        effects,
        |effect| matches!(effect, RunEffect::EmitOutput(value) if matches!(&value.event, OutputEvent::RunStarted(_))),
    ));
    transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: output_id }),
    )
    .unwrap()
}

fn complete_materialization_verification(
    state: RunState,
    effects: &[RunEffect],
) -> (RunState, Vec<RunEffect>) {
    let RunEffect::VerifyOriginals(verify) = find_effect(effects, |effect| {
        matches!(effect, RunEffect::VerifyOriginals(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    transition(
        state,
        RunEvent::OriginalsVerified(OriginalsVerified {
            id: verify.id,
            checkpoint: verify.checkpoint,
        }),
    )
    .unwrap()
}

fn complete_mutant_started(state: RunState, effects: &[RunEffect]) -> (RunState, Vec<RunEffect>) {
    let output_id = effect_id(find_effect(
        effects,
        |effect| matches!(effect, RunEffect::EmitOutput(value) if matches!(&value.event, OutputEvent::MutantStarted(_))),
    ));
    transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: output_id }),
    )
    .unwrap()
}

fn complete_killed_candidate(
    state: RunState,
    effects: &[RunEffect],
    expected_candidate_id: &str,
) -> (RunState, Vec<RunEffect>) {
    let RunEffect::ApplyMutation(apply) = find_effect(effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    assert_eq!(apply.candidate.id, expected_candidate_id);
    let (state, effects) = transition(
        state,
        RunEvent::MutationApplied(MutationApplied {
            id: apply.id,
            worker: apply.worker,
        }),
    )
    .unwrap();
    assert_mutant_started_id(&effects, expected_candidate_id);
    let (state, effects) = complete_mutant_started(state, &effects);
    let mutant_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunMutant(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutantFinished(process_finished(mutant_id, ProcessTermination::Exit(1))),
    )
    .unwrap();
    let finished_id = effect_id(find_effect(&effects, |effect| {
        matches!(
            effect,
            RunEffect::EmitOutput(value)
                if matches!(
                    &value.event,
                    OutputEvent::MutantFinished(finished)
                        if finished.candidate.id == expected_candidate_id
                )
        )
    }));
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: finished_id }),
    )
    .unwrap();
    let reset_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResetWorker(_))
    }));
    transition(
        state,
        RunEvent::WorkerReset(WorkerReset {
            id: reset_id,
            worker: 0,
        }),
    )
    .unwrap()
}

fn waiting_for_candidate() -> (RunState, Vec<RunEffect>) {
    let (state, effects) = waiting_for_analysis();
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "candidates".to_owned(),
                records: 1,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap()
}

fn waiting_for_final_report() -> (RunState, Vec<RunEffect>) {
    let (state, cleanup) = waiting_for_successful_cleanup();
    transition(
        state,
        RunEvent::CleanupFinished(CleanupFinished {
            id: cleanup.id,
            released_reservations: cleanup.reservations,
        }),
    )
    .unwrap()
}

fn waiting_for_successful_cleanup() -> (RunState, hoimin_core::Cleanup) {
    let (state, effects) = waiting_for_analysis();
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "empty".to_owned(),
                records: 0,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();
    let RunEffect::VerifyOriginals(verify) = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::VerifyOriginals(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    let (state, effects) = transition(
        state,
        RunEvent::OriginalsVerified(OriginalsVerified {
            id: verify.id,
            checkpoint: verify.checkpoint,
        }),
    )
    .unwrap();
    let RunEffect::Cleanup(cleanup) =
        find_effect(&effects, |effect| matches!(effect, RunEffect::Cleanup(_)))
    else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    (state, cleanup.clone())
}

fn waiting_for_filtered_analysis(candidate_ids: BTreeSet<String>) -> (RunState, Vec<RunEffect>) {
    let initial_state = RunState::with_selection(
        "run-1",
        fixture_config(),
        explicit_selection(candidate_ids),
        test_resource_control(),
    );
    waiting_for_selected_analysis(initial_state, 1)
}

fn waiting_for_ordered_analysis(candidate_ids: Vec<String>) -> (RunState, Vec<RunEffect>) {
    let initial_state = RunState::with_selection(
        "run-1",
        fixture_config(),
        ordered_selection(candidate_ids),
        test_resource_control(),
    );
    waiting_for_selected_analysis(initial_state, 1)
}

fn waiting_for_ordered_analysis_with_jobs(
    candidate_ids: Vec<String>,
    jobs: u32,
) -> (RunState, Vec<RunEffect>) {
    waiting_for_selection_with_jobs(ordered_selection(candidate_ids), jobs)
}

fn waiting_for_selection_with_jobs(
    selection: RunSelection,
    jobs: u32,
) -> (RunState, Vec<RunEffect>) {
    let mut raw = fixture_raw_config();
    raw.limits.jobs = usize::try_from(jobs).unwrap();
    let initial_state = RunState::with_selection(
        "run-1",
        RunConfig::try_from(raw)
            .unwrap()
            .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
            .unwrap(),
        selection,
        test_resource_control(),
    );
    waiting_for_selected_analysis(initial_state, jobs)
}

fn waiting_for_selected_baseline(
    initial_state: RunState,
    requested_workers: u32,
) -> (RunState, Vec<RunEffect>) {
    let (state, effects) =
        transition(initial_state, RunEvent::StartRequested(StartRequested)).unwrap();
    let resolve_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ResolveTargets(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::TargetsResolved(TargetsResolved {
            id: resolve_id,
            targets: vec![TargetSlice {
                path: "src/calc.py".into(),
                lines: Vec::new(),
                symbols: Vec::new(),
            }],
        }),
    )
    .unwrap();
    let preflight_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::Preflight(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::PreflightCompleted(PreflightCompleted {
            id: preflight_id,
            per_worker_logical_bytes: 10,
            requested_workers,
            aggregate_logical_bytes: 10 * u64::from(requested_workers),
            fingerprint: None,
        }),
    )
    .unwrap();
    let (state, effects) = complete_run_started(state, &effects);
    let creates: Vec<_> = effects.iter().filter_map(created_worker_request).collect();
    let (mut state, mut effects) = (state, effects);
    for (id, worker, reservation_id) in creates {
        (state, effects) = transition(
            state,
            RunEvent::WorkerCreated(WorkerCreated {
                id,
                worker,
                reservation_id,
            }),
        )
        .unwrap();
    }
    complete_materialization_verification(state, &effects)
}

fn waiting_for_selected_analysis(
    initial_state: RunState,
    requested_workers: u32,
) -> (RunState, Vec<RunEffect>) {
    let (state, effects) = waiting_for_selected_baseline(initial_state, requested_workers);
    complete_analysis_baseline(state, &effects)
}

fn complete_analysis_baseline(
    state: RunState,
    effects: &[RunEffect],
) -> (RunState, Vec<RunEffect>) {
    let (state, effects, output_id) = successful_baseline(state, effects);
    let (state, emitted) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: output_id }),
    )
    .unwrap();
    assert_eq!(emitted, Vec::new());
    restore_for_analysis(state, &effects)
}

fn successful_baseline(
    state: RunState,
    effects: &[RunEffect],
) -> (RunState, Vec<RunEffect>, EffectId) {
    let baseline_id = effect_id(find_effect(effects, |effect| {
        matches!(effect, RunEffect::RunBaseline(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::BaselineFinished(process_finished(baseline_id, ProcessTermination::Exit(0))),
    )
    .unwrap();
    let output_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(_))
    }));
    (state, effects, output_id)
}

fn restore_for_analysis(state: RunState, effects: &[RunEffect]) -> (RunState, Vec<RunEffect>) {
    let (state, effects) = complete_baseline_restoration(state, effects);
    if let Some(RunEffect::ObserveRemainingBudget(observe)) = effects
        .iter()
        .find(|effect| matches!(effect, RunEffect::ObserveRemainingBudget(_)))
    {
        transition(
            state,
            RunEvent::RemainingBudgetObserved(RemainingBudgetObserved {
                id: observe.id,
                remaining: Duration::from_hours(24),
            }),
        )
        .unwrap()
    } else {
        (state, effects)
    }
}

fn waiting_for_session_candidate(resume: bool) -> (RunState, Vec<RunEffect>) {
    let mut raw = fixture_raw_config();
    raw.session = Some(hoimin_core::SessionConfig {
        path: "session.sqlite3".into(),
    });
    raw.resume = resume;
    let (state, effects) = waiting_for_analysis_with(
        RunConfig::try_from(raw)
            .unwrap()
            .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
            .unwrap(),
    );
    let analysis_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    }));
    transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id: analysis_id,
            spool: Some(CandidateSpoolRef {
                token: "candidates".to_owned(),
                records: 1,
            }),
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap()
}

fn waiting_for_reset(termination: ProcessTermination) -> (RunState, Vec<RunEffect>) {
    let (state, effects) = waiting_for_candidate();
    let read_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ReadCandidate(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::CandidateLoaded(CandidateLoaded {
            id: read_id,
            worker: 0,
            candidate: Some(fixture_candidate(1)),
        }),
    )
    .unwrap();
    let apply_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::ApplyMutation(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutationApplied(MutationApplied {
            id: apply_id,
            worker: 0,
        }),
    )
    .unwrap();
    let (state, effects) = complete_mutant_started(state, &effects);
    let mutant_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunMutant(_))
    }));
    let (state, effects) = transition(
        state,
        RunEvent::MutantFinished(process_finished(mutant_id, termination)),
    )
    .unwrap();
    let finished_id = effect_id(find_effect(
        &effects,
        |effect| matches!(effect, RunEffect::EmitOutput(value) if matches!(&value.event, OutputEvent::MutantFinished(_))),
    ));
    transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: finished_id }),
    )
    .unwrap()
}

fn fixture_config() -> RunConfig {
    RunConfig::try_from(fixture_raw_config())
        .unwrap()
        .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
        .unwrap()
}

fn fixture_session_config(resume: bool) -> RunConfig {
    let mut raw = fixture_raw_config();
    raw.session = Some(hoimin_core::SessionConfig {
        path: "session.sqlite3".into(),
    });
    raw.resume = resume;
    RunConfig::try_from(raw)
        .unwrap()
        .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
        .unwrap()
}

fn focused_config() -> RunConfig {
    let mut raw = fixture_raw_config();
    raw.profile = MutationProfile::Focused;
    RunConfig::try_from(raw)
        .unwrap()
        .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
        .unwrap()
}

fn fixture_raw_config() -> RawRunConfig {
    RawRunConfig {
        root: ".".into(),
        sources: vec!["src".into()],
        test_argv: vec![CommandArg::Unix(b"python".to_vec())],
        limits: RawRunLimits {
            baseline_timeout: Duration::from_secs(1),
            ..RawRunLimits::default()
        },
        output: OutputConfig::default(),
        ..RawRunConfig::default()
    }
}

fn process_finished(id: EffectId, termination: ProcessTermination) -> ProcessFinished {
    ProcessFinished {
        id,
        worker: Some(0),
        termination,
        output_state: ProcessOutputState::Complete,
        output: hoimin_core::OutputSpoolRef {
            token: "output".to_owned(),
            retained: 0,
            observed: 0,
        },
        elapsed: Duration::from_millis(5),
        resource_mode: ResourceMode::Hard,
    }
}

fn fixture_candidate(sequence: u64) -> MutationCandidate {
    MutationCandidate {
        id: format!("m{sequence}"),
        sequence,
        path: "src/calc.py".into(),
        span: ByteSpan {
            start: 1,
            length: 1,
        },
        original: "+".to_owned(),
        replacement: "-".to_owned(),
        operator: "binary_add_sub".to_owned(),
        line: 1,
        column: 1,
        symbol: None,
        file_hash: "hash".to_owned(),
    }
}

fn finish_not_run_candidate(
    state: RunState,
    effects: &[RunEffect],
    sequence: u64,
) -> (RunState, Vec<RunEffect>) {
    let (state, effects) = complete_mutant_started(state, effects);
    let finished = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::EmitOutput(value)
                if matches!(&value.event, OutputEvent::MutantFinished(value)
                    if value.outcome.status() == MutationStatus::NotRun
                        && value.candidate.sequence == sequence))
    });
    let finished_id = effect_id(finished);
    let (state, effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: finished_id }),
    )
    .unwrap();
    assert_eq!(state.summary().not_run, sequence);
    assert!(!effects.iter().any(|effect| matches!(
        effect,
        RunEffect::ApplyMutation(_) | RunEffect::RunMutant(_)
    )));
    (state, effects)
}

fn find_effect(effects: &[RunEffect], predicate: impl Fn(&RunEffect) -> bool) -> &RunEffect {
    effects.iter().find(|effect| predicate(effect)).unwrap()
}

fn effect_id(effect: &RunEffect) -> EffectId {
    effect.id()
}

fn reservation_id(effect: &RunEffect) -> ReservationId {
    match effect {
        RunEffect::CreateWorker(value) => value.reservation_id(),
        _ => {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("expected create worker") })()
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("expected create worker")
            }
        }
    }
}

type ResourcePolicyScenario = (
    &'static str,
    fn(&mut ScheduleHarness),
    usize,
    MutationStatus,
);

fn resource_policy_scenarios() -> [ResourcePolicyScenario; 4] {
    [
        ("executed", |_| {}, 0, MutationStatus::NotRun),
        (
            "reused",
            |harness| {
                let index = harness
                    .pending
                    .iter()
                    .position(|effect| matches!(effect, RunEffect::LookupStoredResult(_)))
                    .unwrap();
                let RunEffect::LookupStoredResult(lookup) = harness.pending.remove(index) else {
                    {
                        // Test failure reporting only; a passing scenario cannot execute this expression.
                        #[cfg(coverage_nightly)]
                        {
                            (#[coverage(off)]
                            || -> ! { unreachable!() })()
                        }
                        #[cfg(not(coverage_nightly))]
                        {
                            unreachable!()
                        }
                    }
                };
                let (state, effects) = transition(
                    harness.state.clone(),
                    RunEvent::StoredResultLoaded(StoredResultLoaded {
                        id: lookup.id,
                        worker: lookup.worker,
                        result: Some(StoredResult {
                            mutant_id: lookup.mutant_id,
                            status: MutationStatus::Killed,
                        }),
                    }),
                )
                .unwrap();
                harness.state = state;
                harness.register(effects);
            },
            1,
            MutationStatus::Killed,
        ),
        (
            "cancelled",
            |harness| harness.stop(RunEvent::CancellationRequested),
            2,
            MutationStatus::NotRun,
        ),
        (
            "deadline",
            |harness| harness.stop(RunEvent::DeadlineReached),
            2,
            MutationStatus::NotRun,
        ),
    ]
}

// Supplied-policy transition tests: these do not claim native OS enforcement.
#[rstest::rstest]
#[case::resourcemode_hard(ResourceMode::Hard)]
#[case::resourcemode_besteffort(ResourceMode::BestEffort)]
fn selected_resource_policy_reaches_headers_and_synthetic_transitions_for_every_selection(
    #[case] mode: ResourceMode,
    #[values(0, 1, 2)] scenario_index: usize,
    #[values(0, 1, 2, 3)] nested_scenario_index: usize,
) {
    let filter = [
        ScheduleFilter::All,
        ScheduleFilter::Explicit,
        ScheduleFilter::Ordered,
    ]
    .into_iter()
    .nth(scenario_index)
    .unwrap();

    let (scenario, apply_scenario, expected_synthetic, synthetic_status) =
        resource_policy_scenarios()
            .into_iter()
            .nth(nested_scenario_index)
            .unwrap();

    let policy = hoimin_core::ResourceControl {
        mode,
        mechanism: format!("supplied_{mode:?}"),
    };
    let mut harness = ScheduleHarness::new_with_resource_control(
        2,
        1,
        filter,
        true,
        vec![0],
        None,
        policy.clone(),
    );
    harness.complete_until(|effect| matches!(effect, RunEffect::LookupStoredResult(_)));
    apply_scenario(&mut harness);
    let harness = harness.finish(&[]);
    let headers: Vec<_> = harness
        .output_events
        .iter()
        .filter_map(|(_, event)| match event {
            OutputEvent::RunStarted(value) => Some(value),
            _ => None,
        })
        .collect();

    assert_eq!(headers.len(), 1);
    assert_eq!(headers[0].resource_control, policy);
    let mutants: Vec<_> = harness
        .output_events
        .iter()
        .filter_map(|(_, event)| match event {
            OutputEvent::MutantFinished(value) => Some(value),
            _ => None,
        })
        .collect();
    assert_eq!(mutants.len(), 2, "{scenario}");
    assert_eq!(
        mutants
            .iter()
            .filter(|v| !matches!(v.outcome, hoimin_core::MutationOutcome::Executed { .. }))
            .count(),
        expected_synthetic
    );
    for mutant in mutants.iter().filter(|mutant| {
        !matches!(
            mutant.outcome,
            hoimin_core::MutationOutcome::Executed { .. }
        )
    }) {
        assert_eq!(mutant.resource_mode, mode, "{scenario}");
        assert_eq!(mutant.outcome.elapsed().as_millis(), 0);
        assert!(mutant.outcome.output().is_none());
        assert_eq!(mutant.outcome.status(), synthetic_status);
    }
    for mutant in mutants.iter().filter(|mutant| {
        matches!(
            mutant.outcome,
            hoimin_core::MutationOutcome::Executed { .. }
        )
    }) {
        // The harness supplies Hard process observations, even for a BestEffort header.
        assert_eq!(mutant.resource_mode, ResourceMode::Hard);
    }
}

fn test_resource_control() -> hoimin_core::ResourceControl {
    hoimin_core::ResourceControl {
        mode: hoimin_core::ResourceMode::Hard,
        mechanism: "test_supplied_hard".into(),
    }
}

macro_rules! sample_stop_provenance {
    ($name:ident, $event:expr, $exit:literal) => {
        #[test]
        fn $name() {
            // Arrange: the sample is checked before StartRequested in the harness.
            let selection = VerificationSelection::sample(
                2,
                hoimin_core::VerificationSampling::new(100, 42, vec!["m2".into(), "m1".into()])
                    .unwrap(),
            )
            .unwrap();
            let mut harness = ScheduleHarness::new(2, 1, ScheduleFilter::Sample, false, vec![0]);
            harness.complete_until(|effect| matches!(effect, RunEffect::ApplyMutation(_)));

            // Act.
            harness.stop($event);
            let harness = harness.finish(&[]);

            // Assert: stopping cannot replace the original sample or omit its owned results.
            let summary = harness
                .output_events
                .iter()
                .find_map(|(_, event)| match event {
                    OutputEvent::RunFinished(summary) => Some(summary),
                    _ => None,
                })
                .unwrap();
            let started = harness
                .output_events
                .iter()
                .rev()
                .find_map(|(_, event)| match event {
                    OutputEvent::RunStarted(started) => Some(started),
                    _ => None,
                })
                .unwrap();
            assert!(!summary.complete);
            assert_eq!(summary.exit_code, $exit);
            assert_eq!(summary.counts.killed, 0);
            assert_eq!(summary.counts.not_run, 2);
            assert_eq!(started.verification_selection.as_ref(), Some(&selection));
            assert_eq!(summary.verification_selection.as_ref(), Some(&selection));
            assert!(
                harness
                    .ledger
                    .values()
                    .all(|status| *status == MutationStatus::NotRun)
            );
        }
    };
}
sample_stop_provenance!(
    sample_cancellation_preserves_provenance,
    RunEvent::CancellationRequested,
    130
);
sample_stop_provenance!(
    sample_deadline_preserves_provenance,
    RunEvent::DeadlineReached,
    4
);

fn complete_baseline_restoration(
    state: RunState,
    effects: &[RunEffect],
) -> (RunState, Vec<RunEffect>) {
    let RunEffect::ResetWorker(reset) = find_effect(effects, |effect| {
        matches!(effect, RunEffect::ResetWorker(_))
    }) else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { unreachable!() })()
            }
            #[cfg(not(coverage_nightly))]
            {
                unreachable!()
            }
        }
    };
    transition(
        state,
        RunEvent::WorkerReset(WorkerReset {
            id: reset.id,
            worker: reset.worker,
        }),
    )
    .unwrap()
}

fn waiting_for_baseline_restoration_with_jobs(jobs: usize) -> (RunState, Vec<RunEffect>) {
    let mut raw = fixture_raw_config();
    raw.limits.jobs = jobs;
    let config = RunConfig::try_from(raw)
        .unwrap()
        .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
        .unwrap();
    let (state, effects) = waiting_for_baseline_with(config);
    let id = find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunBaseline(_))
    })
    .id();
    transition(
        state,
        RunEvent::BaselineFinished(process_finished(id, ProcessTermination::Exit(0))),
    )
    .unwrap()
}

#[rstest::rstest]
#[case::value_1(1)]
#[case::value_3(3)]
fn baseline_restoration_stops_retire_reset_without_dispatch(
    #[case] jobs: usize,
    #[values(0, 1, 2)] scenario_index: usize,
) {
    let (stop, exit) = stop_cases().into_iter().nth(scenario_index).unwrap();

    // Arrange.
    let (state, pending) = waiting_for_baseline_restoration_with_jobs(jobs);
    let reset_id = find_effect(&pending, |effect| {
        matches!(effect, RunEffect::ResetWorker(_))
    })
    .id();
    // Act.
    let (state, effects) = transition(state, stop).unwrap();
    let late = transition(
        state.clone(),
        RunEvent::WorkerReset(WorkerReset {
            id: reset_id,
            worker: 0,
        }),
    );
    let (state, effects) = complete_disk_stop_diagnostic(state, effects);
    // Assert.
    assert_eq!(state.exit_code(), exit);
    assert!(matches!(
        effects.as_slice(),
        [RunEffect::VerifyOriginals(_)]
    ));
    assert!(matches!(late, Err(MachineError::RetiredEffect(id)) if id == reset_id));
}

#[test]
fn baseline_restoration_ack_releases_analysis_before_output_ack_once() {
    // Arrange.
    let (state, pending) = waiting_for_baseline_restoration_with_jobs(1);
    let output_id = find_effect(&pending, |effect| {
        matches!(effect, RunEffect::EmitOutput(_))
    })
    .id();
    let reset_id = find_effect(&pending, |effect| {
        matches!(effect, RunEffect::ResetWorker(_))
    })
    .id();
    // Act.
    let (state, effects) = complete_baseline_restoration(state, &pending);
    let duplicate = transition(
        state.clone(),
        RunEvent::WorkerReset(WorkerReset {
            id: reset_id,
            worker: 0,
        }),
    );
    let (state, output_effects) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: output_id }),
    )
    .unwrap();
    // Assert.
    assert_eq!(state.phase(), RunPhase::Analyze);
    assert!(matches!(effects.as_slice(), [RunEffect::AnalyzeFile(_)]));
    assert_eq!(output_effects, Vec::new());
    assert!(matches!(duplicate, Err(MachineError::DuplicateEffect(id)) if id == reset_id));
}

#[test]
fn baseline_restoration_wrong_worker_cannot_release_barrier() {
    // Arrange.
    let (state, pending) = waiting_for_baseline_restoration_with_jobs(3);
    let id = find_effect(&pending, |effect| {
        matches!(effect, RunEffect::ResetWorker(_))
    })
    .id();
    // Act.
    let result = transition(state, RunEvent::WorkerReset(WorkerReset { id, worker: 1 }));
    // Assert.
    assert!(matches!(result, Err(MachineError::UnknownWorker(1))));
}

#[test]
fn baseline_restoration_wrong_completion_cannot_release_barrier() {
    // Arrange.
    let (state, pending) = waiting_for_baseline_restoration_with_jobs(1);
    let id = find_effect(&pending, |effect| {
        matches!(effect, RunEffect::ResetWorker(_))
    })
    .id();
    // Act.
    let result = transition(state, RunEvent::OutputEmitted(OutputEmitted { id }));
    // Assert.
    assert_eq!(
        result.unwrap_err().code(),
        "machine.effect.wrong_completion"
    );
}

#[rstest::rstest]
#[case::enabled(true)]
#[case::disabled(false)]
fn baseline_restoration_failure_retires_sibling_completion(#[case] fail_reset: bool) {
    // Arrange.
    let (state, pending) = waiting_for_baseline_restoration_with_jobs(1);
    let reset_id = find_effect(&pending, |effect| {
        matches!(effect, RunEffect::ResetWorker(_))
    })
    .id();
    let output_id = find_effect(&pending, |effect| {
        matches!(effect, RunEffect::EmitOutput(_))
    })
    .id();
    let failed_id = if fail_reset { reset_id } else { output_id };
    // Act.
    let (state, effects) = transition(
        state,
        RunEvent::EffectFailed(EffectFailed::other(failed_id, "fixture.failed", "fixture")),
    )
    .unwrap();
    let sibling = if fail_reset {
        RunEvent::OutputEmitted(OutputEmitted { id: output_id })
    } else {
        RunEvent::WorkerReset(WorkerReset {
            id: reset_id,
            worker: 0,
        })
    };
    let late = transition(state.clone(), sibling);
    // Assert.
    assert_eq!(state.exit_code(), 2);
    assert!(matches!(effects.as_slice(), [RunEffect::EmitOutput(_)]));
    assert!(matches!(late, Err(MachineError::RetiredEffect(_))));
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]
    #[test]
    fn baseline_restoration_generated_ack_stop_order_never_dispatches_after_stop(
        jobs in 1usize..5,
        output_first in any::<bool>(),
        stop_indices in prop::collection::vec(0usize..3, 1..8),
    ) {

        let (mut state, pending) = waiting_for_baseline_restoration_with_jobs(jobs);
        let reset_id = find_effect(&pending, |effect| matches!(effect, RunEffect::ResetWorker(_))).id();
        let output_id = find_effect(&pending, |effect| matches!(effect, RunEffect::EmitOutput(_))).id();

        if output_first {
            let (next, effects) = transition(state, RunEvent::OutputEmitted(OutputEmitted { id: output_id })).unwrap();

            prop_assert!(effects.is_empty());
            state = next;
        }
        let mut emitted = Vec::new();
        for index in stop_indices {
            let (next, effects) = transition(state, stop_cases()[index].0.clone()).unwrap();
            state = next;
            emitted.extend(effects);
        }
        let late = transition(state, RunEvent::WorkerReset(WorkerReset { id: reset_id, worker: 0 }));

        prop_assert!(matches!(late, Err(MachineError::RetiredEffect(id)) if id == reset_id));
        prop_assert!(!emitted.iter().any(|effect| matches!(effect, RunEffect::AnalyzeFile(_) | RunEffect::ObserveRemainingBudget(_) | RunEffect::ApplyMutation(_) | RunEffect::RunMutant(_))));
    }
}

#[test]
fn baseline_restoration_precedes_empty_analysis_finalization() {
    let (state, pending) = waiting_for_baseline_restoration_with_jobs(2);

    assert_eq!(state.phase(), RunPhase::BaselineRestoration);

    let (state, analysis) = complete_baseline_restoration(state, &pending);
    let id = find_effect(&analysis, |effect| {
        matches!(effect, RunEffect::AnalyzeFile(_))
    })
    .id();
    let (state, effects) = transition(
        state,
        RunEvent::AnalysisFinished(AnalysisFinished {
            id,
            spool: None,
            truncated: false,
            diagnostics: Vec::new(),
        }),
    )
    .unwrap();

    assert_eq!(state.phase(), RunPhase::Finalize);
    assert!(matches!(
        effects.as_slice(),
        [RunEffect::VerifyOriginals(_)]
    ));
}

// Fixtures enter the same checked boundary as production and derive counts from
// their selected IDs; tests can no longer attach provenance after starting.
fn explicit_selection(ids: impl IntoIterator<Item = String>) -> RunSelection {
    let ids: BTreeSet<_> = ids.into_iter().collect();
    let metadata =
        VerificationSelection::candidate_ids(ids.len().max(1), ids.len(), false).unwrap();
    RunSelection::explicit(ids, metadata).unwrap()
}

fn ordered_selection(ids: Vec<String>) -> RunSelection {
    let count = ids.iter().collect::<BTreeSet<_>>().len();
    let metadata = VerificationSelection::top(
        count.max(1),
        count,
        hoimin_core::VerificationTopPolicy::Strict,
        false,
    )
    .unwrap();
    RunSelection::ordered(ids, metadata).unwrap()
}

macro_rules! completed_selection_provenance {
    ($name:ident, $filter:ident, $mode:expr, [$first:literal, $second:literal]) => {
        #[test]
        fn $name() {
            // Arrange.
            let harness = ScheduleHarness::new(2, 1, ScheduleFilter::$filter, false, vec![0]);
            // Act.
            let harness = harness.finish(&[]);
            // Assert: report provenance agrees with actual dispatch, including streaming order.
            let ids: Vec<_> = harness
                .output_events
                .iter()
                .filter_map(|(_, event)| match event {
                    OutputEvent::MutantStarted(started) => Some(started.mutant_id.as_str()),
                    _ => None,
                })
                .collect();
            assert_eq!(ids, [$first, $second]);
            let started = harness
                .output_events
                .iter()
                .rev()
                .find_map(|(_, event)| match event {
                    OutputEvent::RunStarted(started) => Some(&started.verification_selection),
                    _ => None,
                })
                .unwrap();
            let summary = harness
                .output_events
                .iter()
                .find_map(|(_, event)| match event {
                    OutputEvent::RunFinished(summary) => Some(summary),
                    _ => None,
                })
                .unwrap();
            assert_eq!(started.as_ref().map(VerificationSelection::mode), $mode);
            assert_eq!(started, &summary.verification_selection);
            assert_eq!(summary.counts.killed, 2);
            assert_eq!(summary.counts.not_run, 0);
        }
    };
}
completed_selection_provenance!(all_dispatch_matches_report, All, None, ["m1", "m2"]);
completed_selection_provenance!(
    explicit_dispatch_matches_report,
    Explicit,
    Some(hoimin_core::VerificationSelectionMode::CandidateIds),
    ["m1", "m2"]
);
completed_selection_provenance!(
    top_dispatch_matches_report,
    Ordered,
    Some(hoimin_core::VerificationSelectionMode::Top),
    ["m2", "m1"]
);
completed_selection_provenance!(
    sample_dispatch_matches_report,
    Sample,
    Some(hoimin_core::VerificationSelectionMode::Sample),
    ["m2", "m1"]
);

#[test]
fn explicit_streaming_ignores_a_repeated_discovered_id() {
    // the same spool ID appears after both unique selected candidates.
    let mut harness = ScheduleHarness::new(2, 1, ScheduleFilter::Explicit, false, vec![0]);
    harness.candidates.push(harness.candidates[0].clone());

    let harness = harness.finish(&[]);

    // matched history prevents duplicate execution and duplicate counts.
    let ids: Vec<_> = harness
        .output_events
        .iter()
        .filter_map(|(_, event)| match event {
            OutputEvent::MutantStarted(started) => Some(started.mutant_id.as_str()),
            _ => None,
        })
        .collect();

    assert_eq!(ids, ["m1", "m2"]);
    assert_eq!(harness.state.summary().killed, 2);
}

#[test]
fn sample_observes_budget_only_after_baseline_restoration() {
    // Arrange.
    let selection = RunSelection::ordered(
        vec!["m2".into(), "m1".into()],
        VerificationSelection::sample(
            2,
            hoimin_core::VerificationSampling::new(100, 42, vec!["m2".into(), "m1".into()])
                .unwrap(),
        )
        .unwrap(),
    )
    .unwrap();
    let initial = RunState::with_selection(
        "run-1",
        fixture_config(),
        selection,
        test_resource_control(),
    );
    let (state, effects) = waiting_for_baseline_from(initial);
    let baseline_id = effect_id(find_effect(&effects, |effect| {
        matches!(effect, RunEffect::RunBaseline(_))
    }));

    // Act.
    let (state, effects) = transition(
        state,
        RunEvent::BaselineFinished(process_finished(baseline_id, ProcessTermination::Exit(0))),
    )
    .unwrap();

    // Assert: no observation is issued while the baseline workspace still needs reset.
    assert_eq!(state.phase(), RunPhase::BaselineRestoration);
    assert!(
        !effects
            .iter()
            .any(|effect| matches!(effect, RunEffect::ObserveRemainingBudget(_)))
    );
    let (_, restored) = complete_baseline_restoration(state, &effects);
    assert_eq!(
        restored
            .iter()
            .filter(|effect| matches!(effect, RunEffect::ObserveRemainingBudget(_)))
            .count(),
        1
    );
    assert!(
        !restored
            .iter()
            .any(|effect| matches!(effect, RunEffect::AnalyzeFile(_)))
    );
}

#[test]
fn schedule_harness_accounts_for_incomplete_output_as_an_error() {
    let harness = ScheduleHarness::new(1, 1, ScheduleFilter::All, false, vec![6]);

    let harness = harness.finish(&[]);
    let summary = harness
        .output_events
        .iter()
        .find_map(|(_, event)| match event {
            OutputEvent::RunFinished(summary) => Some(summary),
            _ => None,
        })
        .unwrap();

    let actual = harness.ledger.get("m1");
    let actual_2 = harness.state.exit_code();

    assert_eq!(actual, Some(&MutationStatus::Error));
    assert_eq!(actual_2, 2);
    assert!(!summary.complete);
}

#[test]
fn schedule_harness_loads_a_fresh_session_when_no_prior_run_exists() {
    let mut harness = ScheduleHarness::new(0, 1, ScheduleFilter::All, true, vec![0]);
    let effect = RunEffect::LoadSession(hoimin_core::LoadSession {
        id: EffectId(123),
        fingerprint: RunFingerprint::from_bytes([7; 32]),
        max_mutants: std::num::NonZeroUsize::new(1).unwrap(),
    });

    let actual = matches!(
        harness.completion_for(&effect),
        RunEvent::SessionLoaded(SessionLoaded {
            id: EffectId(123),
            outcome: SessionLoadOutcome::Fresh(hoimin_core::ResumeFreshReason::NoPriorRun)
        })
    );

    assert!(actual);
}

fn created_worker_request(
    effect: &RunEffect,
) -> Option<(EffectId, u32, hoimin_core::ReservationId)> {
    match effect {
        RunEffect::CreateWorker(value) => {
            Some((value.id(), value.worker(), value.reservation_id()))
        }
        _ => None,
    }
}

fn run_finished_effect(effect: &RunEffect) -> Option<(EffectId, &hoimin_core::RunSummary)> {
    match effect {
        RunEffect::EmitOutput(output) => match &output.event {
            OutputEvent::RunFinished(summary) => Some((output.id, summary)),
            _ => None,
        },
        _ => None,
    }
}

#[test]
fn worker_request_projection_skips_unrelated_effects() {
    let effect = RunEffect::Preflight(hoimin_core::Preflight { id: EffectId(1) });

    let actual = created_worker_request(&effect);

    assert_eq!(actual, None);
}

#[rstest::rstest]
#[case(&RunEffect::Preflight(hoimin_core::Preflight { id: EffectId(1) }))]
#[case(&RunEffect::EmitOutput(hoimin_core::EmitOutput { id: EffectId(1), event: OutputEvent::Diagnostic(hoimin_core::Diagnostic::new("coverage", 1, "warning", "test", "test")) }))]
fn final_report_projection_skips_unrelated_effects(#[case] effect: &RunEffect) {
    let actual = run_finished_effect(effect);

    assert_eq!(actual, None);
}
