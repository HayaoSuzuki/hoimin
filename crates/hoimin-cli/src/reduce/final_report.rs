use super::{
    ArtifactCheckpoint, ReduceArgs,
    input::Input,
    runner::{Observation, Runner, Stop},
};
use hoimin_core::{RunConfig, reduce::Proposal};
use serde::Serialize;
use std::{io, sync::Arc, time::Duration};
use tokio::time::Instant;

pub(super) struct SessionReport {
    pub(super) input: Arc<Input>,
    pub(super) args: Arc<ReduceArgs>,
    pub(super) budget_ns: u128,
    pub(super) frozen_timeout: Option<Duration>,
    pub(super) trials: Vec<serde_json::Value>,
    pub(super) best: Option<Arc<Proposal>>,
    pub(super) finalization_errors: Vec<Stop>,
}

pub(super) struct FinalReportContext {
    snapshot_hash: String,
    run_id: String,
    environment_hash: String,
    start: Instant,
    observations: Vec<Observation>,
    pub(super) diff: Option<&'static str>,
    pub(super) stop: Option<Stop>,
    pub(super) diff_error: Option<Stop>,
}

impl FinalReportContext {
    pub(super) fn capture(
        runner: &mut Runner,
        diff: Option<&'static str>,
        stop: Option<Stop>,
        diff_error: Option<Stop>,
    ) -> Self {
        Self {
            snapshot_hash: runner.snapshot_hash.clone(),
            run_id: runner.run_id.clone(),
            environment_hash: runner.environment_hash(),
            start: runner.start,
            observations: std::mem::take(&mut runner.observations),
            diff,
            stop,
            diff_error,
        }
    }
}

#[derive(Serialize)]
struct Definition<'a> {
    id: u64,
    path: &'a camino::Utf8Path,
    name: &'a str,
    start: usize,
    end: usize,
}

#[derive(Serialize)]
struct SourceHash<'a> {
    path: &'a camino::Utf8Path,
    blake3: String,
}

#[derive(Serialize)]
struct MinimumReduction {
    numerator: u128,
    denominator: u128,
}

#[derive(Serialize)]
struct Report<'a> {
    schema_version: u32,
    kind: &'static str,
    plan_hash: &'a str,
    snapshot_hash: &'a str,
    run_id: &'a str,
    source_hashes: Vec<SourceHash<'a>>,
    environment_hash: &'a str,
    normalized_config: &'a RunConfig,
    selected_mutants: Vec<&'a str>,
    test_selectors: &'a [String],
    keep_selectors: &'a [String],
    definitions: Vec<Definition<'a>>,
    selected_definitions: &'a [u64],
    kept_definitions: &'a [u64],
    minimum_reduction: MinimumReduction,
    frozen_mutant_timeout_ns: Option<u128>,
    termination_reason: &'a str,
    budget_ns: u128,
    elapsed_ns: u128,
    stop: Option<&'a Stop>,
    exit_code: i32,
    observations: &'a [Observation],
    trials: &'a [serde_json::Value],
    best: Option<&'a Proposal>,
    diff: Option<&'static str>,
    limitations: [&'static str; 2],
    #[serde(skip_serializing_if = "Option::is_none")]
    diff_publication_error: Option<&'a Stop>,
    #[serde(skip_serializing_if = "<[Stop]>::is_empty")]
    finalization_errors: &'a [Stop],
}

impl SessionReport {
    pub(super) fn render(
        &self,
        context: &FinalReportContext,
        check: &ArtifactCheckpoint<'_>,
    ) -> Result<Vec<u8>, Stop> {
        let mut definitions = Vec::new();
        let mut source_hashes = Vec::new();
        for source in &self.input.sources {
            check().map_err(Stop::infrastructure)?;
            source_hashes.push(SourceHash {
                path: &source.path,
                blake3: blake3::hash(&source.bytes).to_hex().to_string(),
            });
            for (index, definition) in source.definitions.definitions().iter().enumerate() {
                check().map_err(Stop::infrastructure)?;
                definitions.push(Definition {
                    id: source.first_id + index as u64,
                    path: &source.path,
                    name: &definition.name,
                    start: definition.range.start,
                    end: definition.range.end,
                });
            }
        }
        let report = Report {
            schema_version: 1,
            kind: "reduce",
            plan_hash: &self.input.plan_hash,
            snapshot_hash: &context.snapshot_hash,
            run_id: &context.run_id,
            source_hashes,
            environment_hash: &context.environment_hash,
            normalized_config: &self.input.config,
            selected_mutants: self
                .input
                .candidates
                .iter()
                .map(|m| m.id.as_str())
                .collect(),
            test_selectors: &self.args.test,
            keep_selectors: &self.args.keep,
            definitions,
            selected_definitions: &self.input.selected,
            kept_definitions: &self.input.kept,
            minimum_reduction: MinimumReduction {
                numerator: self.input.rate.0,
                denominator: self.input.rate.1,
            },
            frozen_mutant_timeout_ns: self.frozen_timeout.map(|duration| duration.as_nanos()),
            termination_reason: context
                .stop
                .as_ref()
                .map_or("search_exhausted", |stop| &stop.reason),
            budget_ns: self.budget_ns,
            elapsed_ns: context.start.elapsed().as_nanos(),
            stop: context.stop.as_ref(),
            exit_code: context.stop.as_ref().map_or(0, |stop| stop.exit_code),
            observations: &context.observations,
            trials: &self.trials,
            best: self.best.as_deref(),
            diff: context.diff,
            limitations: [
                "Nonzero mutant exits cannot generally distinguish assertion failures from import or collection errors; inspect retained execution output.",
                "Evidence is restricted to the selected mutants, sources, tests and execution conditions; future fault detection and global optimality are not guaranteed.",
            ],
            diff_publication_error: context.diff_error.as_ref(),
            finalization_errors: &self.finalization_errors,
        };
        encode_report(&report, check)
    }
}

pub(super) fn encode_report(
    value: &impl Serialize,
    check: &ArtifactCheckpoint<'_>,
) -> Result<Vec<u8>, Stop> {
    render_bytes(check, |buffer| {
        serde_json::to_writer_pretty(buffer, value).map_err(Stop::infrastructure)
    })
}

pub(super) fn render_bytes(
    check: &ArtifactCheckpoint<'_>,
    render: impl FnOnce(&mut dyn io::Write) -> Result<(), Stop>,
) -> Result<Vec<u8>, Stop> {
    let mut buffer = io::BufWriter::new(ArtifactBuffer {
        bytes: Vec::new(),
        check,
    });
    render(&mut buffer)?;
    check().map_err(Stop::infrastructure)?;
    Ok(buffer.into_inner().map_err(Stop::infrastructure)?.bytes)
}

struct ArtifactBuffer<'a> {
    bytes: Vec<u8>,
    check: &'a ArtifactCheckpoint<'a>,
}

impl io::Write for ArtifactBuffer<'_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        (self.check)()?;
        self.bytes.extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        (self.check)()
    }
}
