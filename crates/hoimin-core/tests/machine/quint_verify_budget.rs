//! Replay the ordered verification budget observation and warning barrier.
use super::{
    baseline_restoration_for, complete_baseline_restoration, ordered_selection, quint,
    waiting_for_top_budget_observation,
};
use hoimin_core::{
    EffectFailed, EffectId, IntegrityCheckpoint, MachineError, OutputEmitted, OutputEvent,
    RemainingBudgetObserved, RunEffect, RunEvent, RunPhase, RunSelection, RunState,
    VerificationSampling, VerificationSelection, WorkerReset, transition,
};
use serde_json::Value;
use std::time::Duration;

fn one(effects: Vec<RunEffect>) -> RunEffect {
    let [effect] = <[_; 1]>::try_from(effects).expect("one verification request");
    effect
}

#[derive(Clone)]
struct Replay {
    state: RunState,
    pending: RunEffect,
    observation: EffectId,
    warning: Option<EffectId>,
    output: Option<EffectId>,
}

impl Replay {
    fn new((state, effects): (RunState, Vec<RunEffect>), output: Option<EffectId>) -> Self {
        let pending = one(effects);
        Self {
            state,
            observation: pending.id(),
            pending,
            warning: None,
            output,
        }
    }

    fn check(&self, expected: &Value) {
        let state = &self.state;
        let pending = &self.pending;

        let phase = match (expected["phase"]["tag"].as_str().unwrap(), pending) {
            ("Observing", RunEffect::ObserveRemainingBudget(_)) => RunPhase::BudgetCheck,
            ("Warning", RunEffect::EmitOutput(output)) => {
                let OutputEvent::Diagnostic(diagnostic) = &output.event else {
                    panic!("expected budget diagnostic: {output:?}");
                };
                assert_eq!(diagnostic.level, "warning");
                assert_eq!(diagnostic.code, "budget.projected_shortfall");
                assert_eq!(diagnostic.run_id, "run-1");
                for field in [
                    "selected=30".to_owned(),
                    "jobs=1".to_owned(),
                    "planned_total_timeout=300s".to_owned(),
                    "baseline=17s".to_owned(),
                    "effective_mutant_timeout=35s".to_owned(),
                    format!(
                        "remaining={}s",
                        Duration::from_nanos(quint::number(&expected["remaining"])).as_secs()
                    ),
                    "projected_capacity=1050s".to_owned(),
                ] {
                    assert!(diagnostic.message.contains(&field), "{diagnostic:?}");
                }
                RunPhase::BudgetCheck
            }
            ("Analyzing", RunEffect::AnalyzeFile(request)) => {
                assert!(request.final_target);
                assert_eq!(request.target.path.as_str(), "src/calc.py");
                RunPhase::Analyze
            }
            ("Verifying", RunEffect::VerifyOriginals(request)) => {
                assert_eq!(request.checkpoint, IntegrityCheckpoint::PreFinalReport);
                RunPhase::Finalize
            }
            ("ReportingFailure", RunEffect::EmitOutput(output)) => {
                let OutputEvent::Diagnostic(diagnostic) = &output.event else {
                    panic!("expected failure diagnostic: {output:?}");
                };
                assert_eq!(diagnostic.level, "error");
                assert_eq!(diagnostic.code, "fixture.verify-budget.failed");
                assert_eq!(diagnostic.message, "fixture budget failure");
                RunPhase::Finalize
            }
            (phase, effect) => panic!("unexpected {phase} effect: {effect:?}"),
        };
        assert_eq!(state.phase(), phase);
        let mut count = 1;
        if let Some(output) = self.output {
            let slot = &expected["output"];
            assert_eq!(state.is_effect_pending(output), slot == "Pending");
            assert_eq!(state.is_effect_retired(output), slot == "Retired");
            assert_eq!(expected["entries"], state.completion_ledger_entries());
            assert_eq!(expected["requestOffset"], pending.id().0 - output.0);
            assert_eq!(self.observation.0, output.0 + 2);
            if let Some(warning) = self.warning {
                assert_eq!(warning.0, output.0 + 3);
            }
            count += usize::from(slot == "Pending");
        }
        assert_eq!(state.pending_count(), count);
        assert!(state.is_effect_pending(pending.id()));
        assert_eq!(
            u64::try_from(state.exit_code()).unwrap(),
            quint::number(&expected["exit"])
        );
        for (id, slot) in [
            (Some(self.observation), &expected["observation"]),
            (self.warning, &expected["warning"]),
        ] {
            assert_eq!(id.is_none(), slot["tag"] == "Absent");
            if let Some(id) = id {
                assert_eq!(state.is_effect_pending(id), slot["tag"] == "Pending");
                assert_eq!(state.is_effect_retired(id), slot["tag"] == "Retired");
            }
        }
    }

    fn advance(&self, input: &Value, result: &Value, expected: &Value) -> Self {
        let command = input["tag"].as_str().unwrap();
        let (event, callback) = match command {
            "Observe" => (
                RunEvent::RemainingBudgetObserved(RemainingBudgetObserved {
                    id: self.observation,
                    remaining: Duration::from_nanos(quint::number(&input["value"])),
                }),
                Some(self.observation),
            ),
            "Ack" | "Output" => {
                let id = if command == "Ack" {
                    self.warning
                } else {
                    self.output
                }
                .unwrap();
                (RunEvent::OutputEmitted(OutputEmitted { id }), Some(id))
            }
            "Cancel" => (RunEvent::CancellationRequested, None),
            "Deadline" => (RunEvent::DeadlineReached, None),
            "FailRequest" | "FailOutput" => {
                let id = if command == "FailOutput" {
                    self.output.unwrap()
                } else {
                    self.pending.id()
                };
                (
                    RunEvent::EffectFailed(EffectFailed::other(
                        id,
                        "fixture.verify-budget.failed",
                        "fixture budget failure",
                    )),
                    Some(id),
                )
            }
            other => panic!("unknown budget input {other}"),
        };
        let outcome = transition(self.state.clone(), event);
        let mut next = self.clone();
        match result["tag"].as_str().unwrap() {
            "Accepted" => {
                let (updated, effects) = outcome.unwrap();
                if command == "Output" {
                    assert_eq!(effects, Vec::new());
                } else {
                    next.pending = one(effects);
                    if expected["phase"]["tag"] == "Warning" {
                        assert!(next.warning.replace(next.pending.id()).is_none());
                    }
                }
                next.state = updated;
            }
            "Duplicate" => assert_eq!(
                outcome.unwrap_err(),
                MachineError::DuplicateEffect(callback.unwrap())
            ),
            "Late" => assert_eq!(
                outcome.unwrap_err(),
                MachineError::RetiredEffect(callback.unwrap())
            ),
            other => panic!("unknown budget result {other}"),
        }
        next.check(expected);
        next
    }
}

fn replay(history: &[Value]) {
    let mut current = Replay::new(waiting_for_top_budget_observation(), None);
    current.check(&history[0]["s"]);
    for row in &history[1..] {
        current = current.advance(&row["dispatch"], &row["s"]["result"], &row["s"]);
    }
}

#[rstest::rstest]
#[case::top(false)]
#[case::sample(true)]
fn lean_budget_overlap_matches_public_transition(#[case] sample: bool) {
    let ids: Vec<_> = (1..=30).map(|id| format!("m{id}")).collect();
    let selection = if sample {
        let sampling = VerificationSampling::new(100, 42, ids.clone()).unwrap();
        RunSelection::ordered(ids, VerificationSelection::sample(30, sampling).unwrap()).unwrap()
    } else {
        ordered_selection(ids)
    };
    let (state, effects) = baseline_restoration_for(selection);
    let [RunEffect::EmitOutput(output), RunEffect::ResetWorker(reset)] = effects.as_slice() else {
        panic!("expected baseline output and reset: {effects:?}");
    };
    assert!(matches!(output.event, OutputEvent::BaselineFinished(_)));
    assert_eq!(reset.id.0, output.id.0 + 1);
    let start = Replay::new(
        complete_baseline_restoration(state, &effects),
        Some(output.id),
    );
    let graph: Vec<Value> =
        include_str!("../../../../formal/HoiminOracle/corpus/budget-overlap.jsonl")
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();

    // Preserve every concrete order that reaches the same abstract state.
    // Only rejected callbacks loop. Check them once at every prefix.
    let mut work = vec![(0, start, 0_u64)];
    let mut visited = vec![false; graph.len()];
    let mut transitions = 0;
    while let Some((source, current, accepted)) = work.pop() {
        let node = &graph[source];
        assert_eq!(node["rank"], accepted);
        assert!(accepted <= 3);
        visited[source] = true;
        current.check(node);
        // Reset is complete before any budget input, including when a
        // later stop retires a still-pending baseline report.
        let retry = RunEvent::WorkerReset(WorkerReset {
            id: reset.id,
            worker: reset.worker,
        });
        assert_eq!(
            transition(current.state.clone(), retry).unwrap_err(),
            MachineError::DuplicateEffect(reset.id)
        );
        for edge in node["edges"].as_array().unwrap() {
            let target = usize::try_from(edge["target"].as_u64().unwrap()).unwrap();
            let next = current.advance(&edge["dispatch"], &edge["result"], &graph[target]);
            if edge["result"]["tag"] == "Accepted" {
                work.push((target, next, accepted + 1));
            } else {
                assert_eq!(target, source);
            }
            transitions += 1;
        }
    }
    assert!(visited.into_iter().all(|seen| seen));
    let edges: usize = graph
        .iter()
        .map(|node| node["edges"].as_array().unwrap().len())
        .sum();
    assert_eq!((graph.len(), edges, transitions), (35, 218, 306));
}

#[rstest::rstest]
#[case::random_0(include_str!("../../../../formal/quint/traces/verify_budget_gate_0.itf.json"))]
#[case::random_1(include_str!("../../../../formal/quint/traces/verify_budget_gate_1.itf.json"))]
#[case::random_2(include_str!("../../../../formal/quint/traces/verify_budget_gate_2.itf.json"))]
#[case::random_3(include_str!("../../../../formal/quint/traces/verify_budget_gate_3.itf.json"))]
#[case::below(include_str!("../../../../formal/quint/traces/verify_budget_gate_belowStep_0.itf.json"))]
#[case::equal(include_str!("../../../../formal/quint/traces/verify_budget_gate_equalStep_0.itf.json"))]
#[case::above(include_str!("../../../../formal/quint/traces/verify_budget_gate_aboveStep_0.itf.json"))]
#[case::cancel_warning(include_str!("../../../../formal/quint/traces/verify_budget_gate_cancelWarningStep_0.itf.json"))]
#[case::deadline_observation(include_str!("../../../../formal/quint/traces/verify_budget_gate_deadlineObservationStep_0.itf.json"))]
#[case::fail_warning(include_str!("../../../../formal/quint/traces/verify_budget_gate_failWarningStep_0.itf.json"))]
#[case::deadline_warning(include_str!("../../../../formal/quint/traces/verify_budget_gate_deadlineWarningStep_0.itf.json"))]
#[case::fail_observation(include_str!("../../../../formal/quint/traces/verify_budget_gate_failObservationStep_0.itf.json"))]
#[case::zero(include_str!("../../../../formal/quint/traces/verify_budget_gate_zeroStep_0.itf.json"))]
#[case::cancel_below(include_str!("../../../../formal/quint/traces/verify_budget_gate_cancelBelowStep_0.itf.json"))]
#[case::deadline_zero(include_str!("../../../../formal/quint/traces/verify_budget_gate_deadlineZeroStep_0.itf.json"))]
#[case::fail_below(include_str!("../../../../formal/quint/traces/verify_budget_gate_failBelowStep_0.itf.json"))]
#[case::cancel_observation(include_str!("../../../../formal/quint/traces/verify_budget_gate_cancelObservationStep_0.itf.json"))]
fn budget_history_matches_public_transition(#[case] trace: &str) {
    let history = quint::states(trace);
    assert!(history.len() > 1);
    replay(&history);
}
