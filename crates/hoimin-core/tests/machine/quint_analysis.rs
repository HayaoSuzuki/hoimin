//! Replay the warning queue through the first post-analysis request.
use super::{
    explicit_selection, fixture_config, ordered_selection, quint, restore_for_analysis,
    successful_baseline, test_resource_control, waiting_for_analysis,
    waiting_for_baseline_with_targets,
};
use hoimin_core::{
    AnalysisDiagnostic, AnalysisFinished, CandidateReadTarget, CandidateSpoolRef, EffectFailed,
    EffectId, IntegrityCheckpoint, MachineError, OutputEmitted, OutputEvent, RunEffect, RunEvent,
    RunPhase, RunSelection, RunState, TargetSlice, VerificationSampling, VerificationSelection,
    transition,
};
use serde_json::Value;
use std::collections::BTreeSet;

fn warning(number: u64) -> AnalysisDiagnostic {
    AnalysisDiagnostic {
        code: format!("fixture.analysis.warning{number}"),
        message: format!("fixture analyzer warning {number}"),
    }
}

fn spool(records: u64) -> CandidateSpoolRef {
    CandidateSpoolRef {
        token: "fixture-analysis".to_owned(),
        records,
    }
}

fn finish(id: EffectId, input: &Value) -> RunEvent {
    let (spool, truncated) = match input["spool"]["tag"].as_str().unwrap() {
        "Absent" => (None, false),
        "Empty" => (Some(spool(0)), false),
        "Populated" => (Some(spool(2)), false),
        "Truncated" => (Some(spool(2)), true),
        other => panic!("unknown analysis spool {other}"),
    };
    let diagnostics = input["diagnostics"]
        .as_array()
        .unwrap()
        .iter()
        .map(|number| warning(quint::number(number)))
        .collect();
    RunEvent::AnalysisFinished(AnalysisFinished {
        id,
        spool,
        truncated: input["truncated"].as_bool().unwrap_or(truncated),
        diagnostics,
    })
}

#[derive(Clone, Default)]
struct Warnings {
    issued: Vec<EffectId>,
    sequence: Option<u64>,
}

impl Warnings {
    fn check_output(&mut self, effect: &RunEffect, expected: &Value) {
        let RunEffect::EmitOutput(output) = effect else {
            return;
        };
        let OutputEvent::Diagnostic(diagnostic) = &output.event else {
            panic!("expected an analysis diagnostic: {output:?}");
        };
        assert_eq!(diagnostic.run_id, "run-1");
        if let Some(previous) = self.sequence {
            assert_eq!(diagnostic.sequence, previous + 1);
        }
        self.sequence = Some(diagnostic.sequence);

        if expected["phase"]["tag"] == "Warning" {
            let number = quint::number(&expected["issued"][self.issued.len()]);
            let wanted = warning(number);
            assert_eq!(diagnostic.level, "warning");
            assert_eq!(diagnostic.code, wanted.code);
            assert_eq!(diagnostic.message, wanted.message);
            self.issued.push(output.id);
        } else {
            assert_eq!(expected["phase"]["tag"], "ReportingFailure");
            assert_eq!(diagnostic.level, "error");
            assert_eq!(diagnostic.code, "fixture.analysis.failed");
            assert_eq!(diagnostic.message, "fixture diagnostic failure");
        }
    }
}

#[derive(Clone)]
struct Replay {
    state: RunState,
    pending: RunEffect,
    analysis: EffectId,
    delayed: Option<EffectId>,
    warnings: Warnings,
    more: bool,
}

impl Replay {
    fn new((state, effects): (RunState, Vec<RunEffect>), more: bool) -> Self {
        let [pending] = <[_; 1]>::try_from(effects).expect("one pending analysis request");
        Self {
            state,
            analysis: pending.id(),
            delayed: None,
            pending,
            warnings: Warnings::default(),
            more,
        }
    }

    fn check(&self, expected: &Value) {
        let Self {
            state,
            pending,
            warnings,
            analysis,
            delayed,
            more,
        } = self;
        let phase = expected["phase"]["tag"].as_str().unwrap();
        let machine_phase = match (phase, pending) {
            ("Analyzing", RunEffect::AnalyzeFile(request)) => {
                assert_eq!(request.id, *analysis);
                assert_eq!(request.final_target, !more);
                assert_eq!(request.target.path, std::path::Path::new("src/calc.py"));
                RunPhase::Analyze
            }
            ("NextFile", RunEffect::AnalyzeFile(request)) => {
                assert!(*more && request.final_target);
                assert_eq!(request.target.path, std::path::Path::new("src/other.py"));
                RunPhase::Analyze
            }
            ("Warning", RunEffect::EmitOutput(_)) => RunPhase::Analyze,
            ("Reading", RunEffect::ReadCandidate(request)) => {
                assert_eq!(request.spool, spool(2));
                assert_eq!(request.target, CandidateReadTarget::Next);
                assert_eq!(request.worker, 0);
                RunPhase::Mutants
            }
            ("Verifying" | "Cancelled" | "Expired", RunEffect::VerifyOriginals(request)) => {
                assert_eq!(request.checkpoint, IntegrityCheckpoint::PreFinalReport);
                RunPhase::Finalize
            }
            ("ReportingFailure", RunEffect::EmitOutput(_)) => RunPhase::Finalize,
            _ => panic!("expected {phase}, got {pending:?}"),
        };
        assert_eq!(state.phase(), machine_phase);
        let stopped = matches!(phase, "Cancelled" | "Expired" | "ReportingFailure");
        let outstanding = delayed.is_some() && !stopped;
        assert_eq!(state.pending_count(), 1 + usize::from(outstanding));
        let mut gaps = 0;
        if let Some(id) = *delayed {
            assert_eq!(state.is_effect_pending(id), outstanding);
            assert_eq!(state.is_effect_retired(id), stopped);
            if outstanding {
                // All effects between these two live IDs have completed.
                gaps = usize::try_from(pending.id().0 - id.0 - 1).unwrap();
            }
        }
        assert_eq!(state.completion_ledger_entries(), gaps);
        assert!(state.is_effect_pending(pending.id()));
        assert_eq!(
            u64::try_from(state.exit_code()).unwrap(),
            quint::number(&expected["exit"])
        );
        let acknowledged = usize::try_from(quint::number(&expected["acknowledged"])).unwrap();
        assert_eq!(
            warnings.issued.len(),
            expected["issued"].as_array().unwrap().len()
        );
        for (index, &id) in warnings.issued.iter().enumerate() {
            assert_eq!(id.0, analysis.0 + 1 + index as u64);
            assert_eq!(
                state.is_effect_pending(id),
                index == acknowledged && phase == "Warning"
            );
            assert_eq!(
                state.is_effect_retired(id),
                index == acknowledged && matches!(phase, "Cancelled" | "Expired")
            );
        }
    }

    fn advance(&self, dispatch: &Value, report: &Value, reply: &str, expected: &Value) -> Self {
        let event = match dispatch["tag"].as_str().unwrap() {
            "Finish" => finish(self.analysis, report),
            "Ack" => RunEvent::OutputEmitted(OutputEmitted {
                id: self.warnings.issued
                    [usize::try_from(quint::number(&dispatch["value"])).unwrap()],
            }),
            "Cancel" => RunEvent::CancellationRequested,
            "Deadline" => RunEvent::DeadlineReached,
            "FailOutput" => RunEvent::EffectFailed(EffectFailed::other(
                self.pending.id(),
                "fixture.analysis.failed",
                "fixture diagnostic failure",
            )),
            "Idle" => {
                self.check(expected);
                return self.clone();
            }
            other => panic!("unknown analysis input {other}"),
        };
        let id = match &event {
            RunEvent::OutputEmitted(output) => output.id,
            RunEvent::AnalysisFinished(report) => report.id,
            _ => self.pending.id(),
        };
        // Rejections consume the input without returning a state. Probe each
        // edge independently from the same reachable snapshot.
        let mut next = self.clone();
        let outcome = transition(self.state.clone(), event);
        match reply {
            "Accepted" => {
                let (updated, effects) = outcome.unwrap();
                [next.pending] = <[_; 1]>::try_from(effects).expect("one post-analysis request");
                assert_eq!(next.pending.id().0, self.pending.id().0 + 1);
                next.warnings.check_output(&next.pending, expected);
                next.state = updated;
            }
            "Duplicate" => assert_eq!(outcome.unwrap_err(), MachineError::DuplicateEffect(id)),
            "Late" => assert_eq!(outcome.unwrap_err(), MachineError::RetiredEffect(id)),
            "MissingSpool" => assert_eq!(outcome.unwrap_err(), MachineError::MissingCandidateSpool),
            "MissingCandidate" => assert_eq!(
                outcome.unwrap_err(),
                MachineError::SelectedCandidateMissing(SELECTED_ID.into())
            ),
            other => panic!("unknown analysis result {other}"),
        }
        next.check(expected);
        next
    }
}

fn replay(history: &[Value]) {
    let mut current = Replay::new(waiting_for_analysis(), false);
    current.check(&history[0]["s"]);
    for row in &history[1..] {
        let dispatch = &row["dispatch"];
        let expected = &row["s"];
        current = current.advance(
            dispatch,
            &dispatch["value"],
            expected["result"]["tag"].as_str().unwrap(),
            expected,
        );
    }
}

const SELECTED_ID: &str = "m1_selected";

fn selections(mode: &str) -> Vec<RunSelection> {
    let ids = vec![SELECTED_ID.to_owned()];
    match mode {
        "ordinary" => vec![RunSelection::all()],
        "empty" => vec![explicit_selection([]), ordered_selection(vec![])],
        "selected" => vec![
            explicit_selection(ids.clone()),
            ordered_selection(ids.clone()),
            RunSelection::ordered(
                ids.clone(),
                VerificationSelection::sample(1, VerificationSampling::new(100, 42, ids).unwrap())
                    .unwrap(),
            )
            .unwrap(),
        ],
        other => panic!("unknown selection {other}"),
    }
}

fn replay_graph(input: &Value, nodes: &[Value], selection: RunSelection) -> usize {
    let more = input["more"].as_bool().unwrap();
    let initial = RunState::with_selection(
        "run-1",
        fixture_config(),
        selection,
        test_resource_control(),
    );
    let target = |path: &str| TargetSlice {
        path: path.into(),
        lines: Vec::new(),
        symbols: Vec::new(),
    };
    let mut targets = vec![target("src/calc.py")];
    if more {
        targets.push(target("src/other.py"));
    }
    let (state, effects) = waiting_for_baseline_with_targets(initial, targets);
    let (state, effects, id) = successful_baseline(state, &effects);
    let mut initial = Replay::new(restore_for_analysis(state, &effects), more);
    initial.delayed = Some(id);
    // Preserve every position of the baseline acknowledgement, including
    // before Finish and after the first post-analysis request.
    let mut work = vec![(0, initial)];
    let mut visited = vec![false; nodes.len()];
    let mut count = 0;
    while let Some((source, current)) = work.pop() {
        let node = &nodes[source];
        current.check(node);
        visited[source] = true;
        let result = transition(
            current.state.clone(),
            RunEvent::OutputEmitted(OutputEmitted { id }),
        );
        if current.delayed.is_none() {
            assert_eq!(result.unwrap_err(), MachineError::DuplicateEffect(id));
        } else if current.state.is_effect_retired(id) {
            assert_eq!(result.unwrap_err(), MachineError::RetiredEffect(id));
        } else {
            let (state, emitted) = result.unwrap();
            assert_eq!(emitted, Vec::new());
            work.push((
                source,
                Replay {
                    state,
                    delayed: None,
                    ..current.clone()
                },
            ));
        }
        for edge in node["edges"].as_array().unwrap() {
            let target = usize::try_from(edge["target"].as_u64().unwrap()).unwrap();
            let reply = edge["reply"].as_str().unwrap();
            let next = current.advance(&edge["dispatch"], input, reply, &nodes[target]);
            if reply == "Accepted" {
                assert!(target > source);
                work.push((target, next));
            } else {
                assert_eq!(target, source);
            }
            count += 1;
        }
    }
    assert!(visited.into_iter().all(|seen| seen));
    count
}

#[test]
fn lean_analysis_graphs_match_public_transition() {
    let corpus = include_str!("../../../../formal/HoiminOracle/corpus/analysis-diagnostics.jsonl");
    let mut inputs = BTreeSet::new();
    let mut transitions = 0;
    for line in corpus.lines() {
        let graph: Value = serde_json::from_str(line).unwrap();
        let nodes = graph["nodes"].as_array().unwrap();
        for input in graph["inputs"].as_array().unwrap() {
            assert!(inputs.insert(input.to_string()));
            for selection in selections(input["selection"].as_str().unwrap()) {
                transitions += replay_graph(input, nodes, selection);
            }
        }
    }
    assert_eq!(inputs.len(), 180);
    assert_eq!(transitions, 43_380);
}

#[rstest::rstest]
#[case::random_0(include_str!("../../../../formal/quint/traces/analysis_diagnostics_0.itf.json"))]
#[case::random_1(include_str!("../../../../formal/quint/traces/analysis_diagnostics_1.itf.json"))]
#[case::random_2(include_str!("../../../../formal/quint/traces/analysis_diagnostics_2.itf.json"))]
#[case::random_3(include_str!("../../../../formal/quint/traces/analysis_diagnostics_3.itf.json"))]
#[case::fifo(include_str!("../../../../formal/quint/traces/analysis_diagnostics_fifoStep_0.itf.json"))]
#[case::repeated(include_str!("../../../../formal/quint/traces/analysis_diagnostics_repeatedStep_0.itf.json"))]
#[case::truncated(include_str!("../../../../formal/quint/traces/analysis_diagnostics_truncatedStep_0.itf.json"))]
#[case::no_spool(include_str!("../../../../formal/quint/traces/analysis_diagnostics_noSpoolStep_0.itf.json"))]
#[case::cancel(include_str!("../../../../formal/quint/traces/analysis_diagnostics_cancelStep_0.itf.json"))]
#[case::failure(include_str!("../../../../formal/quint/traces/analysis_diagnostics_failureStep_0.itf.json"))]
#[case::deadline(include_str!("../../../../formal/quint/traces/analysis_diagnostics_deadlineStep_0.itf.json"))]
#[case::second_failure(include_str!("../../../../formal/quint/traces/analysis_diagnostics_secondFailureStep_0.itf.json"))]
fn analysis_history_matches_public_transition(#[case] trace: &str) {
    let history = quint::states(trace);
    assert!(history.len() > 1);
    replay(&history);
}
