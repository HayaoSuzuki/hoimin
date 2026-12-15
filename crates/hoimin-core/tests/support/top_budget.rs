//! Shared Lean projection fixture schema for arithmetic and machine replays.
use std::collections::BTreeSet;
use std::time::Duration;

use serde::Deserialize;

pub(crate) const CORPUS: &str =
    include_str!("../../../../formal/HoiminOracle/corpus/top-budget-projection.jsonl");
const NANOS_PER_SECOND: u128 = 1_000_000_000;

#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct OracleCase {
    pub(crate) schema: u64,
    pub(crate) id: String,
    pub(crate) mode: String,
    pub(crate) selected: String,
    pub(crate) jobs: String,
    pub(crate) planned_total_timeout_ns: String,
    pub(crate) baseline_ns: String,
    pub(crate) timeout_mode: String,
    pub(crate) fixed_timeout_ns: Option<String>,
    pub(crate) remaining_ns: String,
    pub(crate) duration_max_ns: String,
    pub(crate) expected_effective_timeout_ns: String,
    pub(crate) expected_waves: String,
    pub(crate) expected_capacity_ns: String,
    pub(crate) expected_shortfall: bool,
}

pub(crate) fn parse_corpus(input: &str) -> Result<Vec<OracleCase>, String> {
    let mut ids = BTreeSet::new();
    let mut cases = Vec::new();
    for (index, line) in input.lines().enumerate() {
        if line.is_empty() {
            continue;
        }
        let item: OracleCase = serde_json::from_str(line)
            .map_err(|error| format!("line {} is invalid JSON: {error}", index + 1))?;
        validate_case(&item)?;
        if !ids.insert(item.id.clone()) {
            return Err(format!("duplicate case id {}", item.id));
        }
        cases.push(item);
    }
    if cases.is_empty() {
        return Err("corpus contains no cases".to_owned());
    }
    Ok(cases)
}

pub(crate) fn validate_case(item: &OracleCase) -> Result<(), String> {
    if item.schema != 1 {
        return Err(format!(
            "{} has unsupported schema {}",
            item.id, item.schema
        ));
    }
    if !matches!(item.mode.as_str(), "strict" | "model-only") || item.id.is_empty() {
        return Err(format!("{} has an invalid identity or mode", item.id));
    }
    let jobs = parse_u128(&item.id, "jobs", &item.jobs)?;
    if jobs == 0 {
        return Err(format!("{} has zero jobs", item.id));
    }
    let duration_max = parse_u128(&item.id, "duration_max_ns", &item.duration_max_ns)?;
    if duration_max != Duration::MAX.as_nanos() {
        return Err(format!("{} has the wrong Duration::MAX", item.id));
    }
    for (field, value) in [
        ("selected", &item.selected),
        ("planned_total_timeout_ns", &item.planned_total_timeout_ns),
        ("baseline_ns", &item.baseline_ns),
        ("remaining_ns", &item.remaining_ns),
        (
            "expected_effective_timeout_ns",
            &item.expected_effective_timeout_ns,
        ),
        ("expected_waves", &item.expected_waves),
        ("expected_capacity_ns", &item.expected_capacity_ns),
    ] {
        let value = parse_u128(&item.id, field, value)?;
        if field.ends_with("_ns") && value > Duration::MAX.as_nanos() {
            return Err(format!("{} has {field} beyond Duration::MAX", item.id));
        }
    }
    match (item.timeout_mode.as_str(), item.fixed_timeout_ns.as_deref()) {
        ("auto", None) => {}
        ("fixed", Some(value)) if parse_u128(&item.id, "fixed_timeout_ns", value)? > 0 => {}
        _ => return Err(format!("{} has an inconsistent timeout mode", item.id)),
    }
    Ok(())
}

pub(crate) fn parse_u128(id: &str, field: &str, value: &str) -> Result<u128, String> {
    value
        .parse()
        .map_err(|error| format!("{id} has invalid {field}: {error}"))
}

pub(crate) fn duration_from_nanos(value: u128) -> Result<Duration, String> {
    if value > Duration::MAX.as_nanos() {
        return Err(format!("duration {value} exceeds Duration::MAX"));
    }
    // The maximum-duration check above bounds seconds by u64::MAX.
    let seconds =
        u64::try_from(value / NANOS_PER_SECOND).expect("bounded duration seconds fit u64");
    // A nanosecond remainder is strictly below one billion.
    let nanos = u32::try_from(value % NANOS_PER_SECOND).expect("nanosecond remainder fits u32");
    Ok(Duration::new(seconds, nanos))
}
