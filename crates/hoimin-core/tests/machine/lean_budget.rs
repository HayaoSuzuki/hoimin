//! Route the Lean arithmetic fixtures through the production machine.
use super::top_budget::{CORPUS, OracleCase, duration_from_nanos, parse_corpus};
use super::{
    complete_baseline_restoration, fixture_raw_config, process_finished, test_resource_control,
    waiting_for_selected_baseline,
};
use hoimin_core::{
    EnvironmentSnapshot, OutputEmitted, OutputEvent, ProcessTermination, RemainingBudgetObserved,
    RunConfig, RunEffect, RunEvent, RunPhase, RunSelection, RunState, VerificationSampling,
    VerificationSelection, VerificationTopPolicy, transition,
};
use std::time::Duration;

fn duration(text: &str) -> Duration {
    duration_from_nanos(text.parse().unwrap()).unwrap()
}

fn selection(selected: usize, sample: bool) -> RunSelection {
    // Deliberately request more than selected. Capacity uses unique selected
    // IDs, even if the ranked input repeats the first ID.
    let mut ids: Vec<_> = (1..=selected).map(|i| format!("m{i}")).collect();
    let requested = selected + 2;
    let metadata = if sample {
        let evidence = VerificationSampling::new(100, 42, ids.clone()).unwrap();
        VerificationSelection::sample(requested, evidence).unwrap()
    } else {
        if let Some(first) = ids.first().cloned() {
            ids.push(first);
        }
        VerificationSelection::top(requested, selected, VerificationTopPolicy::Strict, false)
            .unwrap()
    };
    RunSelection::ordered(ids, metadata).unwrap()
}

fn observe(item: &OracleCase, selection: RunSelection) -> (RunState, Vec<RunEffect>) {
    let mut raw = fixture_raw_config();
    let jobs = item.jobs.parse::<u32>().unwrap();
    raw.limits.jobs = usize::try_from(jobs).unwrap();
    raw.limits.total_timeout = duration(&item.planned_total_timeout_ns);
    raw.limits.mutant_timeout = item.fixed_timeout_ns.as_deref().map(duration);
    let config = RunConfig::try_from(raw)
        .unwrap()
        .with_environment(EnvironmentSnapshot::Untracked)
        .unwrap();
    let initial = RunState::with_selection("run-1", config, selection, test_resource_control());
    let (state, effects) = waiting_for_selected_baseline(initial, jobs);
    let [RunEffect::RunBaseline(request)] = effects.as_slice() else {
        panic!("expected baseline: {effects:?}");
    };
    let mut finished = process_finished(request.id, ProcessTermination::Exit(0));
    finished.elapsed = duration(&item.baseline_ns);
    let (state, effects) = transition(state, RunEvent::BaselineFinished(finished)).unwrap();
    let [RunEffect::EmitOutput(output), RunEffect::ResetWorker(_)] = effects.as_slice() else {
        panic!("expected baseline output and reset: {effects:?}");
    };
    let (state, emitted) = transition(
        state,
        RunEvent::OutputEmitted(OutputEmitted { id: output.id }),
    )
    .unwrap();
    assert_eq!(emitted, Vec::new());
    complete_baseline_restoration(state, &effects)
}

fn check_reading(
    item: &OracleCase,
    (state, effects): &(RunState, Vec<RunEffect>),
    remaining: Duration,
    shortfall: bool,
) {
    let [RunEffect::ObserveRemainingBudget(request)] = effects.as_slice() else {
        panic!("expected budget observation: {effects:?}");
    };
    let (mut state, mut effects) = transition(
        state.clone(),
        RunEvent::RemainingBudgetObserved(RemainingBudgetObserved {
            id: request.id,
            remaining,
        }),
    )
    .unwrap();
    if shortfall {
        let [RunEffect::EmitOutput(output)] = effects.as_slice() else {
            panic!(
                "{} expected budget warning at {remaining:?}: {effects:?}",
                item.id
            );
        };
        let OutputEvent::Diagnostic(warning) = &output.event else {
            panic!("expected diagnostic: {output:?}");
        };
        assert_eq!(state.phase(), RunPhase::BudgetCheck);
        assert_eq!(state.pending_count(), 1);
        assert_eq!(warning.code, "budget.projected_shortfall");
        assert_eq!(warning.level, "warning");
        let fields = format!(
            "verify budget projection: selected={}, jobs={}, planned_total_timeout={}s, baseline={}s, effective_mutant_timeout={}s, remaining={}s, projected_capacity={}s.",
            item.selected,
            item.jobs,
            duration(&item.planned_total_timeout_ns).as_secs(),
            duration(&item.baseline_ns).as_secs(),
            duration(&item.expected_effective_timeout_ns).as_secs(),
            remaining.as_secs(),
            duration(&item.expected_capacity_ns).as_secs(),
        );
        assert!(
            warning.message.starts_with(&fields),
            "{}: {warning:?}",
            item.id
        );
        (state, effects) = transition(
            state,
            RunEvent::OutputEmitted(OutputEmitted { id: output.id }),
        )
        .unwrap();
    }
    assert!(
        matches!(effects.as_slice(), [RunEffect::AnalyzeFile(_)]),
        "{} at {remaining:?}: {effects:?}",
        item.id
    );
    assert_eq!(state.phase(), RunPhase::Analyze);
    assert_eq!(state.exit_code(), 0);
    assert_eq!(state.pending_count(), 1);
}

#[rstest::rstest]
#[case::top(false, 8)]
#[case::sample(true, 7)]
fn machine_observation_matches_lean_capacity(#[case] sample: bool, #[case] expected: usize) {
    let mut count = 0;
    for item in parse_corpus(CORPUS).unwrap() {
        let n = item.selected.parse::<u128>().unwrap();
        // The four huge arithmetic cases cannot be materialized as ID lists.
        // Empty top selections are legal, but a sample must be nonempty.
        if n > 100 || (sample && n == 0) {
            continue;
        }
        let pending = observe(&item, selection(usize::try_from(n).unwrap(), sample));
        check_reading(
            &item,
            &pending,
            duration(&item.remaining_ns),
            item.expected_shortfall,
        );

        // Gate.observation_boundary applies to the same projected capacity
        // with any new reading. Stay inside Rust's Duration domain.
        let capacity = duration(&item.expected_capacity_ns);
        let tick = Duration::from_nanos(1);
        if let Some(below) = capacity.checked_sub(tick) {
            check_reading(&item, &pending, below, true);
        }
        check_reading(&item, &pending, capacity, false);
        if let Some(above) = capacity.checked_add(tick) {
            check_reading(&item, &pending, above, false);
        }
        count += 1;
    }
    assert_eq!(count, expected);
}
