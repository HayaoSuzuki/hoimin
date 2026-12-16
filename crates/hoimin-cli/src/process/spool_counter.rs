//! Replay actual u64 accounting and the decision delivered to the sink.
//! No byte allocation or host file size is inferred from a modeled length.
use std::io;

use hoimin_core::OutputSpoolRef;
use serde::Deserialize;

use super::{OutputCount, OutputSink, advance_ring};
use crate::baseline_output::truncation_label;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
    capacity: u64,
    amounts: Vec<u64>,
    states: Vec<Prediction>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Prediction {
    observed: u64,
    retained: u64,
    position: u64,
    truncated: bool,
    diagnostic: String,
}

fn cases() -> impl Iterator<Item = Case> {
    include_str!("../../../../formal/HoiminOracle/corpus/process-spool-counter.jsonl")
        .lines()
        .map(|row| serde_json::from_str(row).unwrap())
}

#[derive(Default)]
struct FinalizeProbe(Option<(u64, u64, bool)>);

impl OutputSink for FinalizeProbe {
    fn write_ring(&mut self, _: u64, _: u64, _: &[u8]) -> impl Future<Output = io::Result<u64>> {
        std::future::poll_fn(|_| panic!("only length arithmetic and finalization are modeled here"))
    }

    fn finalize(
        &mut self,
        capacity: u64,
        position: u64,
        truncated: bool,
    ) -> impl Future<Output = io::Result<()>> {
        assert!(self.0.replace((capacity, position, truncated)).is_none());
        std::future::ready(Ok(()))
    }
}

#[tokio::test]
async fn finalization_matches_lean_after_every_increment() {
    let mut inputs = std::collections::BTreeSet::new();
    let mut checked = 0;
    let mut hidden = 0;
    for case in cases() {
        assert_eq!(case.schema, 1);
        assert_eq!(case.states.len(), case.amounts.len() + 1);
        assert!(inputs.insert((case.capacity, case.amounts.clone())));
        let mut count = OutputCount::new(case.capacity);
        let mut position = 0;
        for (index, expected) in case.states.iter().enumerate() {
            if index > 0 {
                let amount = case.amounts[index - 1];
                count.observe(amount);
                if case.capacity > 0 {
                    position = advance_ring(position, amount, case.capacity);
                }
            }
            let mut probe = FinalizeProbe::default();
            let output = count
                .finish("test".into(), position, &mut probe)
                .await
                .unwrap();
            assert_eq!(output.observed, expected.observed);
            assert_eq!(output.retained, expected.retained);
            assert_eq!(
                probe.0,
                Some((case.capacity, expected.position, expected.truncated)),
                "capacity {} after {:?}",
                case.capacity,
                &case.amounts[..index]
            );
            checked += 1;
            hidden += usize::from(expected.truncated && output.observed == output.retained);
        }
    }
    assert_eq!((inputs.len(), checked, hidden), (72, 432, 13));
}

#[test]
fn baseline_diagnostic_reports_only_what_the_counts_establish() {
    let mut unknown = 0;
    for case in cases() {
        for state in case.states {
            let output = OutputSpoolRef {
                token: "test".into(),
                observed: state.observed,
                retained: state.retained,
            };
            assert_eq!(truncation_label(&output), state.diagnostic, "{output:?}");
            unknown += usize::from(state.diagnostic == "unknown");
        }
    }
    assert_eq!(unknown, 21);
}
