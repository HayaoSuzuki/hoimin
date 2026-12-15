#![cfg_attr(coverage_nightly, feature(coverage_attribute))]
use std::num::NonZeroUsize;
use std::time::Duration;

use camino::Utf8PathBuf;
use hoimin_budget_math::{MutantTimeout, project_top_budget};
use hoimin_core::{CommandArg, RawRunConfig, RunConfig};

#[path = "support/top_budget.rs"]
mod top_budget;
use top_budget::{
    CORPUS, OracleCase, duration_from_nanos, parse_corpus, parse_u128, validate_case,
};

fn duration_field(item: &OracleCase, field: &str, value: &str) -> Result<Duration, String> {
    duration_from_nanos(parse_u128(&item.id, field, value)?)
}

fn fixed_timeout(value: Duration) -> Result<MutantTimeout, String> {
    let mut raw = RawRunConfig {
        root: Utf8PathBuf::from("project"),
        files: vec![Utf8PathBuf::from("pkg/a.py")],
        test_argv: vec![CommandArg::Unix(b"python".to_vec())],
        ..RawRunConfig::default()
    };
    raw.limits.mutant_timeout = Some(value);
    RunConfig::try_from(raw)
        .map(|config| config.limits.mutant_timeout)
        .map_err(|error| format!("cannot construct fixed timeout: {error}"))
}

fn timeout(item: &OracleCase) -> Result<MutantTimeout, String> {
    match (item.timeout_mode.as_str(), item.fixed_timeout_ns.as_deref()) {
        ("auto", None) => Ok(MutantTimeout::Auto),
        ("fixed", Some(value)) => fixed_timeout(duration_field(item, "fixed_timeout_ns", value)?),
        _ => Err(format!("{} has an inconsistent timeout mode", item.id)),
    }
}

#[test]
fn lean_top_budget_projection_corpus_is_valid() {
    let cases = parse_corpus(CORPUS).expect("Lean corpus must satisfy the adapter schema");
    assert_eq!(cases.len(), 12);
    assert!(cases.iter().all(|item| item.mode == "strict"));
}

#[test]
fn public_projection_matches_every_strict_lean_case() {
    let cases = parse_corpus(CORPUS).expect("valid Lean corpus");
    let mut compared = 0;
    for item in cases.iter().filter(|item| item.mode == "strict") {
        let selected_u128 = parse_u128(&item.id, "selected", &item.selected).unwrap();
        // All corpus counts fit u64; only 32-bit hosts need to skip an unrepresentable case.
        #[cfg(not(target_pointer_width = "32"))]
        let selected = usize::try_from(selected_u128).expect("corpus counts fit a 64-bit usize");
        #[cfg(target_pointer_width = "32")]
        let Ok(selected) = usize::try_from(selected_u128) else {
            eprintln!(
                "infrastructure-error: {} selected={} is not configurable on this platform",
                item.id, item.selected
            );
            continue;
        };
        let jobs = usize::try_from(parse_u128(&item.id, "jobs", &item.jobs).unwrap())
            .ok()
            .and_then(NonZeroUsize::new)
            .expect("validated representable positive jobs");
        let planned_total_timeout = duration_field(
            item,
            "planned_total_timeout_ns",
            &item.planned_total_timeout_ns,
        )
        .unwrap();
        let baseline = duration_field(item, "baseline_ns", &item.baseline_ns).unwrap();
        let remaining = duration_field(item, "remaining_ns", &item.remaining_ns).unwrap();
        let projection = project_top_budget(
            selected,
            jobs,
            planned_total_timeout,
            baseline,
            timeout(item).unwrap(),
            remaining,
        );

        assert_eq!(projection.selected, selected, "case={}", item.id);
        assert_eq!(projection.jobs, jobs.get(), "case={}", item.id);
        assert_eq!(
            projection.planned_total_timeout, planned_total_timeout,
            "case={}",
            item.id
        );
        assert_eq!(projection.baseline, baseline, "case={}", item.id);
        assert_eq!(projection.remaining, remaining, "case={}", item.id);
        assert_eq!(
            projection.effective_mutant_timeout,
            duration_field(
                item,
                "expected_effective_timeout_ns",
                &item.expected_effective_timeout_ns,
            )
            .unwrap(),
            "case={}",
            item.id
        );
        assert_eq!(
            projection.waves,
            usize::try_from(parse_u128(&item.id, "expected_waves", &item.expected_waves).unwrap())
                .expect("expected waves fit when selected fits"),
            "case={}",
            item.id
        );
        assert_eq!(
            projection.projected_capacity,
            duration_field(item, "expected_capacity_ns", &item.expected_capacity_ns).unwrap(),
            "case={}",
            item.id
        );
        assert_eq!(
            projection.is_shortfall(),
            item.expected_shortfall,
            "case={}",
            item.id
        );
        compared += 1;
    }
    #[cfg(target_pointer_width = "32")]
    assert_eq!(compared, 8);
    #[cfg(not(target_pointer_width = "32"))]
    assert_eq!(compared, cases.len());
}

#[rstest::rstest]
#[case(|item: &mut OracleCase| item.schema = 2, "unsupported schema")]
#[case(|item: &mut OracleCase| item.id.clear(), "invalid identity or mode")]
#[case(|item: &mut OracleCase| item.mode = "unknown".into(), "invalid identity or mode")]
#[case(|item: &mut OracleCase| item.jobs = "0".into(), "zero jobs")]
#[case(|item: &mut OracleCase| item.jobs = "invalid".into(), "invalid jobs")]
#[case(|item: &mut OracleCase| item.duration_max_ns = "0".into(), "wrong Duration::MAX")]
#[case(|item: &mut OracleCase| item.duration_max_ns = "invalid".into(), "invalid duration_max_ns")]
#[case(|item: &mut OracleCase| item.selected = "invalid".into(), "invalid selected")]
#[case(|item: &mut OracleCase| item.baseline_ns = u128::MAX.to_string(), "beyond Duration::MAX")]
#[case(|item: &mut OracleCase| { item.timeout_mode = "fixed".into(); item.fixed_timeout_ns = Some("0".into()); }, "inconsistent timeout mode")]
#[case(|item: &mut OracleCase| { item.timeout_mode = "fixed".into(); item.fixed_timeout_ns = Some("invalid".into()); }, "invalid fixed_timeout_ns")]
fn projection_adapter_rejects_invalid_case_metadata(
    #[case] mutate: fn(&mut OracleCase),
    #[case] expected: &str,
) {
    let mut item = parse_corpus(CORPUS).unwrap().remove(0);
    mutate(&mut item);

    let actual = validate_case(&item).unwrap_err().contains(expected);

    assert!(actual);
}

#[test]
fn projection_adapter_rejects_empty_input() {
    let actual = parse_corpus("\n\n").unwrap_err();

    assert_eq!(actual, "corpus contains no cases");
}

#[test]
fn projection_adapter_rejects_invalid_json() {
    let actual = parse_corpus("{")
        .unwrap_err()
        .contains("line 1 is invalid JSON");

    assert!(actual);
}

#[test]
fn projection_adapter_rejects_duplicate_ids() {
    let line = CORPUS.lines().next().unwrap();

    let actual = parse_corpus(&format!("{line}\n{line}"))
        .unwrap_err()
        .contains("duplicate case id");

    assert!(actual);
}

#[test]
fn projection_adapter_rejects_duration_above_maximum() {
    let actual = duration_from_nanos(Duration::MAX.as_nanos() + 1)
        .unwrap_err()
        .contains("exceeds Duration::MAX");

    assert!(actual);
}

#[test]
fn projection_adapter_rejects_zero_fixed_timeout() {
    let actual = fixed_timeout(Duration::ZERO)
        .unwrap_err()
        .contains("cannot construct fixed timeout");

    assert!(actual);
}

#[test]
fn projection_execution_rejects_inconsistent_timeout_mode() {
    let mut item = parse_corpus(CORPUS).unwrap().remove(0);
    item.timeout_mode = "unknown".into();

    let actual = timeout(&item)
        .unwrap_err()
        .contains("inconsistent timeout mode");

    assert!(actual);
}

#[test]
fn projection_corpus_propagates_invalid_case_metadata() {
    let invalid = CORPUS.replacen("\"schema\":1", "\"schema\":2", 1);

    let actual = parse_corpus(&invalid)
        .unwrap_err()
        .contains("unsupported schema");

    assert!(actual);
}

#[test]
fn projection_duration_field_reports_invalid_numbers() {
    let item = parse_corpus(CORPUS).unwrap().remove(0);

    let actual = duration_field(&item, "remaining_ns", "invalid")
        .unwrap_err()
        .contains("invalid remaining_ns");

    assert!(actual);
}

#[test]
fn projection_timeout_reports_invalid_fixed_timeout_text() {
    let mut item = parse_corpus(CORPUS).unwrap().remove(0);
    item.timeout_mode = "fixed".into();
    item.fixed_timeout_ns = Some("invalid".into());

    let actual = timeout(&item)
        .unwrap_err()
        .contains("invalid fixed_timeout_ns");

    assert!(actual);
}
