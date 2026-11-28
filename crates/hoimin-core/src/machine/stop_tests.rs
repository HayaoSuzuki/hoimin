use std::cell::Cell;
use std::time::Duration;

use super::{
    OrderedCandidatePhase, RunPhase, RunSelection, RunState, StoppedCandidate, WorkerState, quint,
    transition,
};
use crate::{
    ByteSpan, CandidateLoaded, CandidateReadTarget, CandidateSpoolRef, CommandArg,
    MutationCandidate, OutputEvent, RawRunConfig, ResourceControl, ResourceMode, RunConfig,
    RunEffect, RunEvent, VerificationSelection,
};

#[derive(Clone, Copy, Debug, Default)]
struct RankWork {
    // Request-order iterator visits, excluding hashing/comparisons inside HashMap.
    requested_id_visits: usize,
    // Stable-sort key invocations, each performing at most one rank lookup.
    rank_queries: usize,
}

thread_local! {
    static RANK_WORK: Cell<RankWork> = Cell::default();
}

pub(super) fn record_requested_id_visit() {
    RANK_WORK.update(|work| RankWork {
        requested_id_visits: work.requested_id_visits + 1,
        ..work
    });
}

pub(super) fn record_rank_query() {
    RANK_WORK.update(|work| RankWork {
        rank_queries: work.rank_queries + 1,
        ..work
    });
}

fn candidate(id: String, sequence: u64) -> MutationCandidate {
    MutationCandidate {
        id,
        sequence,
        path: "src/calc.py".into(),
        span: ByteSpan {
            start: 1,
            length: 1,
        },
        original: "+".into(),
        replacement: "-".into(),
        operator: "binary_add_sub".into(),
        line: 1,
        column: 1,
        symbol: None,
        file_hash: "hash".into(),
    }
}

fn ready_state(ids: Vec<String>, remaining: Vec<MutationCandidate>, jobs: usize) -> RunState {
    let selected = ids.len();
    let selection = RunSelection::ordered(
        ids,
        VerificationSelection::top(
            selected,
            selected,
            crate::VerificationTopPolicy::Strict,
            false,
        )
        .unwrap(),
    )
    .unwrap();
    let config = RunConfig::try_from(RawRunConfig {
        root: ".".into(),
        sources: vec!["src".into()],
        test_argv: vec![CommandArg::Unix(b"python".to_vec())],
        limits: crate::RawRunLimits {
            jobs,
            max_mutants: selected.max(1),
            ..crate::RawRunLimits::default()
        },
        ..RawRunConfig::default()
    })
    .unwrap()
    .with_environment(crate::EnvironmentSnapshot::Untracked)
    .unwrap();
    let mut state = RunState::with_selection(
        "stop-rank",
        config,
        selection,
        ResourceControl {
            mode: ResourceMode::Hard,
            mechanism: "test".into(),
        },
    );
    state.phase = RunPhase::Mutants;
    state.flags.report.report_started = true;
    state.candidate_spool = Some(CandidateSpoolRef {
        token: "stop-fixture".into(),
        records: u64::try_from(selected).unwrap(),
    });
    state.copy_grant = Some(
        crate::reserve_workspace_copy(
            &mut state.budgets,
            &crate::PreflightCompleted {
                id: crate::EffectId(0),
                per_worker_logical_bytes: 1,
                requested_workers: u32::try_from(jobs).unwrap(),
                aggregate_logical_bytes: u64::try_from(jobs).unwrap(),
                fingerprint: None,
            },
        )
        .unwrap(),
    );
    state.selection.ordered_state_mut().unwrap().phase = OrderedCandidatePhase::Ready {
        remaining: remaining
            .into_iter()
            .map(|candidate| candidate.id)
            .collect(),
    };
    state
}

fn assert_rank_work(candidate_count: usize, repeated: bool) {
    // Arrange: discovery sequence opposes request rank; one worker owns rank zero.
    let candidates: Vec<_> = (0..candidate_count)
        .map(|rank| {
            candidate(
                format!("{rank:064x}"),
                u64::try_from(candidate_count - rank).unwrap(),
            )
        })
        .collect();
    let mut state = ready_state(
        candidates
            .iter()
            .map(|candidate| candidate.id.clone())
            .collect(),
        candidates[1..].to_vec(),
        1,
    );
    state
        .workers
        .insert(0, WorkerState::Ready(candidates[0].clone()));
    if repeated {
        (state, _) = transition(state, RunEvent::CancellationRequested).unwrap();
        assert_eq!(state.stopped_candidates.len(), candidate_count - 1);
        assert!(matches!(
            &state.selection.ordered_state().unwrap().phase,
            OrderedCandidatePhase::Ready { remaining } if remaining.is_empty()
        ));
    } else {
        assert!(state.stopped_candidates.is_empty());
    }
    RANK_WORK.set(RankWork::default());

    // Act: execute the real production stop transition, including preparation/sort.
    let (state, effects) = transition(state, RunEvent::CancellationRequested).unwrap();
    let work = RANK_WORK.get();

    // Assert: sorted input must not scan the request prefix on every sort query.
    eprintln!("N={candidate_count}, repeated={repeated}: {work:?}");
    assert_eq!(work.requested_id_visits, candidate_count);
    assert!(work.rank_queries <= 4 * candidate_count);
    let RunEffect::EmitOutput(output) = &effects[0] else {
        {
            // Test failure reporting only; a passing scenario cannot execute this expression.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("expected started output") })()
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("expected started output")
            }
        }
    };
    assert!(
        matches!(&output.event, OutputEvent::MutantStarted(started) if started.mutant_id == "0".repeat(64))
    );
    assert_eq!(state.stopped_candidates.len(), candidate_count - 1);
    for (rank, stopped) in state.stopped_candidates.iter().enumerate() {
        let StoppedCandidate::Unloaded(id) = stopped else {
            {
                // Test failure reporting only; a passing scenario cannot execute this expression.
                #[cfg(coverage_nightly)]
                {
                    (#[coverage(off)]
                    || -> ! { panic!("expected queued candidate ID") })()
                }
                #[cfg(not(coverage_nightly))]
                {
                    panic!("expected queued candidate ID")
                }
            }
        };
        assert_eq!(*id, format!("{:064x}", rank + 1));
    }
}

macro_rules! rank_work_case {
    ($name:ident, $size:literal, $repeated:literal) => {
        #[test]
        fn $name() {
            assert_rank_work($size, $repeated);
        }
    };
}

rank_work_case!(ordered_stop_rank_work_initial_2000, 2000, false);
rank_work_case!(ordered_stop_rank_work_initial_4000, 4000, false);
rank_work_case!(ordered_stop_rank_work_repeated_2000, 2000, true);
rank_work_case!(ordered_stop_rank_work_repeated_4000, 4000, true);

fn disk_stop() -> RunEvent {
    RunEvent::DiskStopRequested(crate::DiskStopRequested {
        failure: crate::DiskFailure {
            reason: crate::DiskFailureReason::FilesystemReserveReached(crate::DiskObservation {
                owned_bytes: 4096,
                available_bytes: 1024,
                measured_in: Duration::ZERO,
            }),
            secondary: Vec::new(),
        },
    })
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/cleanup_measurement_evidence_recoversStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/cleanup_measurement_evidence_errorOnlyStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/cleanup_measurement_evidence_existingErrorStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/cleanup_measurement_evidence_projectedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/cleanup_measurement_evidence_twoMeasurementsStep_0.itf.json"))]
fn quint_cleanup_observation_retains_primary_and_secondary_evidence(#[case] trace: &str) {
    use crate::{DiskFailure, DiskFailureReason, DiskObservation, DiskStopRequested};

    let history = quint::states(trace);
    let expected = &history.last().unwrap()["s"];
    let reason = |value: &serde_json::Value| {
        let observation = |owned_bytes, available_bytes| DiskObservation {
            owned_bytes,
            available_bytes,
            measured_in: Duration::from_millis(1),
        };
        Some(match value["tag"].as_str().unwrap() {
            "ReadError" => DiskFailureReason::MeasurementFailed("temporary sample error".into()),
            "ProjectedRefusal" => {
                DiskFailureReason::OwnedAdmissionRefused("earlier projection".into())
            }
            "SizeSample" => DiskFailureReason::WorkspaceSizeExceeded(observation(4096, 10_000)),
            "ReserveSample" => DiskFailureReason::FilesystemReserveReached(observation(1200, 1)),
            "Absent" => return None,
            label => panic!("unexpected evidence label {label}"),
        })
    };
    let input = &expected["input"];
    let failure = DiskFailure {
        reason: reason(&input["first"]).unwrap(),
        secondary: reason(&input["later"])
            .map(|reason| reason.to_secondary())
            .into_iter()
            .collect(),
    };
    let mut normalized = failure.clone();
    normalized.prefer_observed_limit();
    assert_eq!(normalized.reason, reason(&expected["normalized"]).unwrap());
    let secondary: Vec<_> = quint::set(&expected["batchSecondary"])
        .iter()
        .map(|value| reason(value).unwrap().to_secondary())
        .collect();
    assert_eq!(normalized.secondary, secondary);

    let mut state = ready_state(vec!["a".into()], Vec::new(), 1);
    if let Some(recorded) = reason(&input["recorded"]) {
        state.record_disk_stop(DiskFailure {
            reason: recorded,
            secondary: Vec::new(),
        });
    }
    let cleanup = state.cleanup_effects().unwrap();
    state.register(&cleanup).unwrap();
    let (state, produced) = transition(
        state,
        RunEvent::DiskStopRequested(DiskStopRequested { failure }),
    )
    .unwrap();
    assert_eq!(produced, []);
    let outputs = drain_outputs(state, cleanup, &[]);
    let Some(OutputEvent::RunFinished(summary)) = outputs.last() else {
        panic!("cleanup must finish with a run report");
    };
    assert_eq!(
        u64::try_from(summary.exit_code).unwrap(),
        quint::number(&expected["exitCode"])
    );
    let expected_stop: Option<crate::DiskStopReport> = reason(&expected["primary"]).map(|reason| {
        let secondary = if input["recorded"]["tag"] == "Absent" {
            secondary
        } else {
            Vec::new()
        };
        DiskFailure { reason, secondary }.into()
    });
    assert_eq!(summary.disk.stop, expected_stop);
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/cleanup_disk_stop_onTimeStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/cleanup_disk_stop_existingPrimaryStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/cleanup_disk_stop_afterReportStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/cleanup_disk_stop_samplingFailedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/cleanup_disk_stop_healthyStep_0.itf.json"))]
fn quint_cleanup_disk_stop_affects_the_report_and_preserves_pending_cleanup(#[case] trace: &str) {
    let history = quint::states(trace);
    let expected = &history.last().unwrap()["s"];
    let input = &expected["input"];
    let mut state = ready_state(vec!["a".into()], Vec::new(), 1);
    if input["earlier"]["tag"] == "OwnedProjection" {
        state.record_disk_stop(crate::DiskFailure {
            reason: crate::DiskFailureReason::OwnedAdmissionRefused("earlier projection".into()),
            secondary: Vec::new(),
        });
    }
    let effects = state.cleanup_effects().unwrap();
    state.register(&effects).unwrap();
    let [RunEffect::Cleanup(cleanup)] = effects.as_slice() else {
        panic!("expected exactly one cleanup effect");
    };
    let sample = match input["duringCleanup"]["tag"].as_str().unwrap() {
        "ThresholdReached" => Some(disk_stop()),
        "ReadFailed" => Some(RunEvent::DiskStopRequested(crate::DiskStopRequested {
            failure: crate::DiskFailure {
                reason: crate::DiskFailureReason::MeasurementFailed("cannot sample disk".into()),
                secondary: Vec::new(),
            },
        })),
        "NoSample" => None,
        kind => panic!("unexpected sample {kind}"),
    };
    if let Some(sample) = sample {
        let (next, produced) = transition(state, sample).unwrap();
        assert!(
            produced.is_empty(),
            "cleanup must keep its original effect id"
        );
        state = next;
    }
    let completed = RunEvent::CleanupFinished(crate::CleanupFinished {
        id: cleanup.id,
        released_reservations: cleanup.reservations.clone(),
    });
    let (mut state, report) = transition(state, completed).unwrap();
    assert!(state.copy_grant.is_none());
    if input["afterReport"] == true {
        let (next, produced) = transition(state, disk_stop()).unwrap();
        assert!(
            produced.is_empty(),
            "the issued report retains its original effect id"
        );
        state = next;
    }

    let outputs = drain_outputs(state, report, &[]);
    let Some(OutputEvent::RunFinished(summary)) = outputs.last() else {
        panic!("cleanup must produce a run summary");
    };
    assert_eq!(
        u64::try_from(summary.exit_code).unwrap(),
        quint::number(&expected["exitCode"])
    );
    match expected["stop"]["tag"].as_str().unwrap() {
        "MeasuredReserve" => {
            assert!(!summary.complete);
            let stop = summary.disk.stop.as_ref().unwrap();
            assert_eq!(stop.code, crate::FILESYSTEM_RESERVE_REACHED);
            assert_eq!(stop.owned_bytes, Some(4096));
            assert_eq!(stop.available_bytes, Some(1024));
        }
        "OwnedProjection" => {
            let stop = summary.disk.stop.as_ref().unwrap();
            assert_eq!(stop.code, crate::WORKSPACE_SIZE_EXCEEDED);
            assert_eq!(stop.message.as_deref(), Some("earlier projection"));
        }
        "NoStop" => assert!(summary.disk.stop.is_none()),
        reason => panic!("unexpected reason {reason}"),
    }
}

fn projected_disk_fixture_failure(kind: &str) -> crate::EffectFailure {
    let (code, message) = match kind {
        "OwnedProjection" => (
            crate::WORKSPACE_SIZE_EXCEEDED,
            "planned ownership exceeds capacity",
        ),
        "ReserveProjection" => (
            crate::FILESYSTEM_RESERVE_REACHED,
            "planned write reaches reserve",
        ),
        "OtherFailure" => ("analyzer.source.read", "source read failed"),
        _ => panic!("unexpected effect failure {kind}"),
    };
    crate::EffectFailure::Io {
        code: code.into(),
        operation: "fixture write".into(),
        path: None,
        message: message.into(),
    }
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/projected_disk_stop_ownedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/projected_disk_stop_reserveStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/projected_disk_stop_sampledPrimaryStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/projected_disk_stop_projectionPrimaryStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/projected_disk_stop_ordinaryStep_0.itf.json"))]
fn quint_disk_stop_report_retains_projected_failures_without_synthetic_samples(
    #[case] trace: &str,
) {
    let history = quint::states(trace);
    let expected = &history.last().unwrap()["s"];
    let tag = |field: &str| expected[field]["tag"].as_str().unwrap();
    let mut state = ready_state(vec!["a".into()], Vec::new(), 1);
    state.phase = RunPhase::Analyze;
    let first = if tag("first") == "Observation" {
        disk_stop()
    } else {
        let id = state.allocate_id().unwrap();
        state
            .register(&[RunEffect::AnalyzeFile(crate::AnalyzeFile {
                id,
                target: crate::TargetSlice {
                    path: "subject.py".into(),
                    lines: Vec::new(),
                    symbols: Vec::new(),
                },
                final_target: true,
            })])
            .unwrap();
        RunEvent::EffectFailed(crate::EffectFailed {
            id,
            failure: projected_disk_fixture_failure(tag("first")),
        })
    };
    let (mut state, effects) = transition(state, first).unwrap();
    let following_failure = projected_disk_fixture_failure(tag("later"));
    state.record_effect_failure_for_disk(&following_failure);
    state.record_effect_failure_for_disk(&following_failure);

    let outputs = drain_outputs(state, effects, &[]);
    let Some(OutputEvent::RunFinished(summary)) = outputs.last() else {
        panic!("stop must emit final summary");
    };
    assert_eq!(summary.exit_code, 2);
    assert_eq!(
        outputs
            .iter()
            .filter(|event| matches!(event, OutputEvent::Diagnostic(_)))
            .count(),
        1
    );
    if tag("primary") == "None" {
        assert!(summary.disk.stop.is_none());
        return;
    }
    let stop = summary.disk.stop.as_ref().unwrap();
    if expected["measured"] == true {
        assert_eq!(stop.code, crate::FILESYSTEM_RESERVE_REACHED);
        assert_eq!(stop.owned_bytes, Some(quint::number(&expected["owned"])));
        assert_eq!(
            stop.available_bytes,
            Some(quint::number(&expected["available"]))
        );
        assert_eq!(stop.message, None);
    } else {
        let primary = projected_disk_fixture_failure(tag("primary"));
        assert_eq!(stop.code, primary.code());
        assert_eq!(stop.message, Some(primary.message()));
        assert_eq!((stop.owned_bytes, stop.available_bytes), (None, None));
    }
    let secondary: Vec<_> = quint::set(&expected["secondary"])
        .iter()
        .map(|entry| {
            let failure = projected_disk_fixture_failure(entry["tag"].as_str().unwrap());
            crate::DiskSecondary::Error {
                code: failure.code().to_owned(),
                message: failure.message(),
            }
        })
        .collect();
    assert_eq!(stop.secondary, secondary);
}

#[rstest::rstest]
#[case::preflight(RunPhase::Preflight)]
#[case::baseline(RunPhase::Baseline)]
#[case::analysis(RunPhase::Analyze)]
#[case::mutants(RunPhase::Mutants)]
#[case::finalize(RunPhase::Finalize)]
fn disk_stop_reports_its_reason_before_draining_or_cleanup(#[case] phase: RunPhase) {
    // Arrange
    let mut state = ready_state(vec!["a".into()], vec![candidate("a".into(), 1)], 1);
    state.phase = phase;
    let event = RunEvent::DiskStopRequested(crate::DiskStopRequested {
        failure: crate::DiskFailure {
            reason: crate::DiskFailureReason::MeasurementFailed("synthetic scan failure".into()),
            secondary: Vec::new(),
        },
    });

    // Act
    let (_, effects) = transition(state, event).unwrap();

    // Assert
    assert!(matches!(effects.as_slice(), [RunEffect::EmitOutput(output)]
        if matches!(&output.event, OutputEvent::Diagnostic(diagnostic)
            if diagnostic.code == "disk.measurement.failed"
                && diagnostic.message == "synthetic scan failure")));
}

#[test]
fn disk_stop_before_reporting_emits_start_then_reason_then_finalizes() {
    // Arrange
    let mut state = ready_state(vec!["a".into()], Vec::new(), 1);
    state.phase = RunPhase::Preflight;
    state.flags.report.report_started = false;

    // Act
    let (state, effects) = transition(state, disk_stop()).unwrap();
    let outputs = drain_outputs(state, effects, &[]);

    // Assert
    assert!(matches!(outputs.first(), Some(OutputEvent::RunStarted(_))));
    assert!(
        matches!(outputs.get(1), Some(OutputEvent::Diagnostic(diagnostic))
        if diagnostic.code == crate::disk::FILESYSTEM_RESERVE_REACHED
            && diagnostic.message.contains("4096")
            && diagnostic.message.contains("1024"))
    );
    assert!(
        matches!(outputs.last(), Some(OutputEvent::RunFinished(summary))
        if summary.exit_code == 2 && !summary.complete)
    );
}

#[test]
fn disk_stop_preserves_a_failure_already_waiting_for_run_started() {
    // Arrange: an earlier preparation failure is waiting for its reporting prefix.
    let mut state = ready_state(vec!["a".into()], Vec::new(), 1);
    state.phase = RunPhase::Preflight;
    state.flags.report.report_started = false;
    state.pending_failure = Some(crate::EffectFailed::other(
        crate::EffectId(0),
        "synthetic.preparation.failed",
        "earlier preparation failure",
    ));

    // Act
    let (state, effects) = transition(state, disk_stop()).unwrap();
    let outputs = drain_outputs(state, effects, &[]);
    let diagnostics: Vec<_> = outputs
        .iter()
        .filter_map(|event| match event {
            OutputEvent::Diagnostic(value) => Some(value.code.as_str()),
            _ => None,
        })
        .collect();

    // Assert
    assert_eq!(
        diagnostics,
        [
            crate::disk::FILESYSTEM_RESERVE_REACHED,
            "synthetic.preparation.failed"
        ]
    );
    assert!(
        matches!(outputs.last(), Some(OutputEvent::RunFinished(summary)) if summary.exit_code == 2)
    );
}

proptest::proptest! {
    #[test]
    fn repeated_stops_preserve_the_first_disk_diagnostic(
        stops in proptest::collection::vec(0_u8..3, 0..16),
        before_start in proptest::bool::ANY,
    ) {
        // Arrange
        let state = ready_state(vec!["a".into()], vec![candidate("a".into(), 1)], 1);
        let mut state = state;
        state.workers.insert(0, WorkerState::Idle);
        if before_start {
            state.phase = RunPhase::Preflight;
            state.flags.report.report_started = false;
        }
        let (mut state, effects) = transition(state, disk_stop()).unwrap();
        let diagnostic_id = effects[0].id();
        let expected_exit = if stops.contains(&1) { 130 } else { 2 };

        // Act
        for stop in stops {
            let event = match stop {
                0 => disk_stop(),
                1 => RunEvent::CancellationRequested,
                _ => RunEvent::DeadlineReached,
            };
            let (next, produced) = transition(state, event).unwrap();
            proptest::prop_assert!(produced.is_empty());
            state = next;
        }
        let still_pending = state.is_effect_pending(diagnostic_id);
        let outputs = drain_outputs(state, effects, &[candidate("a".into(), 1)]);

        // Assert
        proptest::prop_assert!(still_pending);
        proptest::prop_assert_eq!(outputs.iter().filter(|event| matches!(event, OutputEvent::Diagnostic(_))).count(), 1);
        proptest::prop_assert!(matches!(outputs.last(), Some(OutputEvent::RunFinished(summary)) if summary.exit_code == expected_exit && summary.disk.stop.is_some()));
    }
}

#[rstest::rstest]
#[case::io(crate::EffectFailure::ReportIo { operation: "write".into(), message: "synthetic writer failure".into() })]
#[case::serialization(crate::EffectFailure::ReportSerialization { message: "synthetic serialization failure".into() })]
#[case::state(crate::EffectFailure::ReportState { message: "synthetic report state failure".into() })]
fn failed_disk_stop_output_cleans_up_without_retrying_delivery(
    #[case] failure: crate::EffectFailure,
    #[values(false, true)] before_start: bool,
) {
    // Arrange
    let mut state = ready_state(vec!["a".into()], Vec::new(), 1);
    state.phase = RunPhase::Preflight;
    state.flags.report.report_started = !before_start;
    let (state, effects) = transition(state, disk_stop()).unwrap();
    let primary = state.disk_summary.stop.clone().unwrap();
    let failure_code = failure.code().to_owned();

    // Act
    let (state, effects) = transition(
        state,
        RunEvent::EffectFailed(crate::EffectFailed {
            id: effects[0].id(),
            failure,
        }),
    )
    .unwrap();
    let [RunEffect::Cleanup(cleanup)] = effects.as_slice() else {
        panic!("failed disk-stop output must request cleanup, got {effects:?}");
    };
    let (state, effects) = transition(
        state,
        RunEvent::CleanupFinished(crate::CleanupFinished {
            id: cleanup.id,
            released_reservations: cleanup.reservations.clone(),
        }),
    )
    .unwrap();

    // Assert
    assert_eq!(state.phase(), RunPhase::Finished);
    assert_eq!(effects, []);
    assert_eq!(state.disk_summary.stop.as_ref().unwrap().code, primary.code);
    assert!(
        state
            .disk_summary
            .stop
            .as_ref()
            .unwrap()
            .secondary
            .iter()
            .any(|secondary| secondary.code() == failure_code)
    );
}

fn drain_outputs(
    mut state: RunState,
    mut effects: Vec<RunEffect>,
    candidates: &[MutationCandidate],
) -> Vec<OutputEvent> {
    let mut outputs = Vec::new();
    for _ in 0..64 {
        if state.phase == RunPhase::Finished {
            return outputs;
        }
        assert_eq!(effects.len(), 1);
        let event = match effects.pop().unwrap() {
            RunEffect::ReadCandidate(read) => {
                let CandidateReadTarget::Id(id) = read.target else {
                    {
                        // Test failure reporting only; a passing scenario cannot execute this expression.
                        #[cfg(coverage_nightly)]
                        {
                            (#[coverage(off)]
                            || -> ! { panic!("stopped ordered drain must not resume discovery") })(
                            )
                        }
                        #[cfg(not(coverage_nightly))]
                        {
                            panic!("stopped ordered drain must not resume discovery")
                        }
                    }
                };
                RunEvent::CandidateLoaded(CandidateLoaded {
                    id: read.id,
                    worker: read.worker,
                    candidate: Some(
                        candidates
                            .iter()
                            .find(|candidate| candidate.id == id)
                            .unwrap()
                            .clone(),
                    ),
                })
            }
            RunEffect::EmitOutput(output) => {
                outputs.push(output.event);
                RunEvent::OutputEmitted(crate::OutputEmitted { id: output.id })
            }
            RunEffect::VerifyOriginals(verify) => {
                RunEvent::OriginalsVerified(crate::OriginalsVerified {
                    id: verify.id,
                    checkpoint: verify.checkpoint,
                })
            }
            RunEffect::Cleanup(cleanup) => RunEvent::CleanupFinished(crate::CleanupFinished {
                id: cleanup.id,
                released_reservations: cleanup.reservations,
            }),
            effect => {
                // Test failure reporting only; a passing scenario cannot execute this expression.
                #[cfg(coverage_nightly)]
                {
                    (#[coverage(off)]
                    || -> ! { panic!("unexpected stopped effect: {effect:?}") })(
                    )
                }
                #[cfg(not(coverage_nightly))]
                {
                    panic!("unexpected stopped effect: {effect:?}")
                }
            }
        };
        (state, effects) = transition(state, event).unwrap();
    }
    {
        // Test failure reporting only; a passing scenario cannot execute this expression.
        #[cfg(coverage_nightly)]
        {
            (#[coverage(off)]
            || -> ! { panic!("stopped drain did not finish") })()
        }
        #[cfg(not(coverage_nightly))]
        {
            panic!("stopped drain did not finish")
        }
    }
}

fn assert_disordered_stop(event: RunEvent, exit: i32, repeated: bool) {
    // Arrange: the worker map visits b then d; discovery is a,b,c,d; request is d,b,a,c.
    let mut state = ready_state(
        ["d", "b", "a", "c"].map(String::from).into(),
        vec![candidate("a".into(), 1), candidate("c".into(), 3)],
        2,
    );
    state
        .workers
        .insert(0, WorkerState::Ready(candidate("b".into(), 2)));
    state
        .workers
        .insert(1, WorkerState::Ready(candidate("d".into(), 4)));
    let retired = if repeated {
        let (mut next, mut effects) = transition(state, event.clone()).unwrap();
        if matches!(&effects[0], RunEffect::EmitOutput(output)
            if matches!(&output.event, OutputEvent::Diagnostic(_)))
        {
            (next, effects) = transition(
                next,
                RunEvent::OutputEmitted(crate::OutputEmitted {
                    id: effects[0].id(),
                }),
            )
            .unwrap();
        }
        state = next;
        assert_eq!(state.stopped_candidates.len(), 3);
        assert!(matches!(
            &state.selection.ordered_state().unwrap().phase,
            OrderedCandidatePhase::Ready { remaining } if remaining.is_empty()
        ));
        Some(effects[0].id())
    } else {
        assert!(state.stopped_candidates.is_empty());
        None
    };

    // Act: initial worker+queued merge or repeated worker+stopped merge, never all three.
    let (state, effects) = transition(state, event).unwrap();
    if let Some(id) = retired {
        assert!(matches!(
            transition(state.clone(), RunEvent::OutputEmitted(crate::OutputEmitted { id })),
            Err(super::MachineError::RetiredEffect(retired)) if retired == id
        ));
    }
    let candidates = [
        candidate("a".into(), 1),
        candidate("b".into(), 2),
        candidate("c".into(), 3),
        candidate("d".into(), 4),
    ];
    let outputs = drain_outputs(state, effects, &candidates);

    // Assert: literal requested order, unchanged NotRun outcomes and exactly one summary.
    let started: Vec<_> = outputs
        .iter()
        .filter_map(|event| match event {
            OutputEvent::MutantStarted(started) => Some(started.mutant_id.as_str()),
            _ => None,
        })
        .collect();
    let finished: Vec<_> = outputs
        .iter()
        .filter_map(|event| match event {
            OutputEvent::MutantFinished(finished) => {
                Some((finished.candidate.id.as_str(), finished.outcome.status()))
            }
            _ => None,
        })
        .collect();
    assert_eq!(started, ["d", "b", "a", "c"]);
    assert_eq!(
        finished,
        [
            ("d", crate::MutationStatus::NotRun),
            ("b", crate::MutationStatus::NotRun),
            ("a", crate::MutationStatus::NotRun),
            ("c", crate::MutationStatus::NotRun),
        ]
    );
    let summaries: Vec<_> = outputs
        .iter()
        .filter_map(|event| match event {
            OutputEvent::RunFinished(summary) => Some(summary),
            _ => None,
        })
        .collect();
    assert_eq!(summaries.len(), 1);
    assert_eq!(summaries[0].counts.not_run, 4);
    assert_eq!(summaries[0].counts.killed, 0);
    assert!(!summaries[0].complete);
    assert_eq!(summaries[0].exit_code, exit);
}

macro_rules! disordered_stop_case {
    ($name:ident, $event:expr, $exit:literal, $repeated:literal) => {
        #[test]
        fn $name() {
            assert_disordered_stop($event, $exit, $repeated);
        }
    };
}

disordered_stop_case!(
    ordered_initial_cancel_merges_workers_and_queue,
    RunEvent::CancellationRequested,
    130,
    false
);
disordered_stop_case!(
    ordered_initial_deadline_merges_workers_and_queue,
    RunEvent::DeadlineReached,
    4,
    false
);
disordered_stop_case!(
    ordered_initial_disk_stop_merges_workers_and_queue,
    disk_stop(),
    2,
    false
);
disordered_stop_case!(
    ordered_repeated_cancel_merges_worker_and_stopped,
    RunEvent::CancellationRequested,
    130,
    true
);
disordered_stop_case!(
    ordered_repeated_deadline_merges_worker_and_stopped,
    RunEvent::DeadlineReached,
    4,
    true
);
disordered_stop_case!(
    ordered_repeated_disk_stop_merges_worker_and_stopped,
    disk_stop(),
    2,
    true
);

#[test]
fn unordered_stop_uses_sequence_and_preserves_equal_key_order() {
    // existing stopped c and worker b share sequence two, after worker a.
    let mut state = ready_state(vec!["unused".into()], Vec::new(), 2);
    state.selection = RunSelection::all();
    state.flags.scheduling.candidate_exhausted = true;
    state
        .stopped_candidates
        .push_back(StoppedCandidate::NotStarted(candidate("c".into(), 2)));
    state
        .workers
        .insert(0, WorkerState::Ready(candidate("b".into(), 2)));
    state
        .workers
        .insert(1, WorkerState::Ready(candidate("a".into(), 1)));

    let (state, effects) = transition(state, RunEvent::CancellationRequested).unwrap();
    let outputs = drain_outputs(state, effects, &[]);

    // stable sequence fallback keeps c ahead of b at equal keys.
    let started: Vec<_> = outputs
        .iter()
        .filter_map(|event| match event {
            OutputEvent::MutantStarted(started) => Some(started.mutant_id.as_str()),
            _ => None,
        })
        .collect();

    assert_eq!(started, ["a", "c", "b"]);
}
