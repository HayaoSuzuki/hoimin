use super::{
    ArtifactCheckpoint, ReduceArgs,
    artifacts::{Artifacts, StagedArtifact, disk_policy, fits_on_disk},
    final_publication::FinalPublication,
    final_report::{FinalReportContext, SessionReport, render_bytes},
    input::{Input, Variant, VariantFailure, VariantHash},
    runner::{
        IntegrityFailure, Runner, SetupFailure, SetupReportRoots, StageFailure, StageTask, Stop,
        discard, open_disk_meter,
    },
};
use crate::interrupt::InterruptMonitor;
use crate::workspace::ManagedRunRoot;
use camino::Utf8PathBuf;
use hoimin_budget_math::MutantTimeout;
use hoimin_core::reduce::{
    Context, Event, Identity, Outcome, Proposal, ResultEntry, State, Triple, exact_results, median,
    pair_pass,
};
use hoimin_core::{DiskPolicy, MutationCandidate, ProcessTermination};
use serde_json::json;
use std::{collections::VecDeque, io, path::Path, sync::Arc, time::Duration};
use tokio::time::Instant;

use super::input::Files;

pub(super) async fn run(args: ReduceArgs) -> Result<i32, Stop> {
    run_with_interrupts(
        args,
        InterruptMonitor::spawn(),
        #[cfg(test)]
        None,
    )
    .await
}

pub(super) async fn run_with_interrupts(
    args: ReduceArgs,
    mut interrupts: InterruptMonitor,
    #[cfg(test)] before_plan_read: Option<super::input::BeforePlanRead>,
) -> Result<i32, Stop> {
    let start = Instant::now();
    let budget = humantime::parse_duration(&args.total_timeout).map_err(|e| e.to_string())?;
    if budget.is_zero() {
        return Err("total-timeout must be positive".to_owned().into());
    }
    let deadline = start
        .checked_add(budget)
        .ok_or_else(|| "total-timeout is too large".to_owned())?;
    let args = Arc::new(args);
    let input = tokio::select! {
        biased;
        () = tokio::time::sleep_until(deadline) => return Ok(4),
        signal = interrupts.first() => {
            return Ok(if Instant::now() >= deadline { 4 } else { Stop::interrupt(signal).exit_code });
        }
        result = Input::prepare(
            Arc::clone(&args),
            #[cfg(test)]
            before_plan_read,
        ) => result,
    };
    if Instant::now() >= deadline {
        return Ok(4);
    }
    let input = Arc::new(input?);
    let artifacts = Artifacts::prepare(&input.output, deadline, &mut interrupts).await?;
    let mut runner = match Runner::new(&input, artifacts.clone(), start, deadline, interrupts).await
    {
        Ok(runner) => runner,
        Err((failure, mut interrupts)) => {
            return write_setup_failure(
                &artifacts,
                &input.output,
                disk_policy(&input.config.limits),
                failure,
                &mut interrupts,
                #[cfg(test)]
                None,
            )
            .await;
        }
    };
    let mut state = State::new(budget.as_nanos());
    let mut trials = Vec::new();
    let mut frozen_timeout = None;
    let search = search(
        &input,
        &mut runner,
        &mut state,
        &mut trials,
        &mut frozen_timeout,
    )
    .await;
    let (stops, verified) = resolve_final_integrity(&mut runner, &input, search.err()).await;
    if !verified {
        state.best = None;
    }
    let FinalizationStops {
        primary: stop,
        secondary: finalization_errors,
    } = finish_runner(&mut runner, stops).await;
    let best = state.best.map(Arc::new);
    let diff = best.as_ref().map(|best| {
        let best = Arc::clone(best);
        let input = Arc::clone(&input);
        let render: DiffRenderer = Box::new(move |check| make_diff(&input, &best.removed, check));
        render
    });
    let report = SessionReport {
        input,
        args,
        budget_ns: budget.as_nanos(),
        frozen_timeout,
        trials,
        best,
        finalization_errors: finalization_errors.clone(),
    };
    publish_final_artifacts(&mut runner, diff, stop, move |context, check| {
        report.render(&context, check)
    })
    .await
    .map_err(|error| append_finalization_diagnostics(error, finalization_errors))
}

fn append_finalization_diagnostics(mut error: Stop, finalization_errors: Vec<Stop>) -> Stop {
    for failure in finalization_errors {
        error.reason.push_str(" (finalization: ");
        error.reason.push_str(&failure.reason);
        error.reason.push(')');
    }
    error
}

pub(super) struct FinalizationStops {
    pub(super) primary: Option<Stop>,
    pub(super) secondary: Vec<Stop>,
}

impl FinalizationStops {
    pub(super) fn new(primary: Option<Stop>) -> Self {
        Self {
            primary,
            secondary: Vec::new(),
        }
    }

    fn record(&mut self, result: Result<(), Stop>) {
        if let Err(error) = result {
            if self.primary.is_some() {
                self.secondary.push(error);
            } else {
                self.primary = Some(error);
            }
        }
    }
}

pub(super) async fn resolve_final_integrity(
    runner: &mut Runner,
    input: &Arc<Input>,
    stop: Option<Stop>,
) -> (FinalizationStops, bool) {
    let mut stops = FinalizationStops::new(stop);
    let verified = match runner
        .verify_final_integrity(Arc::clone(input), stops.primary.is_some())
        .await
    {
        Ok(()) => true,
        Err(IntegrityFailure::Check(error)) => {
            stops.primary = Some(error);
            false
        }
        Err(IntegrityFailure::Unconfirmed(error)) => {
            stops.record(Err(error));
            false
        }
    };
    (stops, verified)
}

pub(super) async fn finish_runner(
    runner: &mut Runner,
    mut stops: FinalizationStops,
) -> FinalizationStops {
    stops.record(runner.finish_execution(stops.primary.as_ref()).await);
    stops.record(runner.close().await);
    stops
}

pub(super) type DiffRenderer =
    Box<dyn FnOnce(&ArtifactCheckpoint<'_>) -> Result<Vec<u8>, Stop> + Send>;

pub(super) async fn publish_final_artifacts(
    runner: &mut Runner,
    diff: Option<DiffRenderer>,
    stop: Option<Stop>,
    report: impl FnOnce(FinalReportContext, &ArtifactCheckpoint<'_>) -> Result<Vec<u8>, Stop>
    + Send
    + 'static,
) -> Result<i32, Stop> {
    runner.begin_finalization(stop.is_some());
    let (diff, diff_error) = match diff {
        Some(render) => {
            let result = match runner.render_final_artifact(render).await {
                Ok(bytes) => runner.publish_tracked("proposal.diff", bytes).await,
                Err(error) => Err(error.into()),
            };
            match result {
                Ok(published) => (
                    Some(published.artifact),
                    published
                        .cleanup
                        .err()
                        .map(|error| final_cleanup_stop("proposal.diff", &error)),
                ),
                Err(error) if error.unconfirmed => {
                    return Err(final_delivery_failure(
                        stop,
                        error.stop.exit_code,
                        error.stop.reason,
                    ));
                }
                Err(error) => (None, Some(error.stop)),
            }
        }
        None => (None, None),
    };
    let context = FinalReportContext::capture(
        runner,
        diff.as_ref()
            .map(super::artifact_rollback::PublishedArtifact::name),
        stop.as_ref().or(diff_error.as_ref()).cloned(),
        diff_error.clone(),
    );
    let published = match runner
        .render_final_artifact(move |check| report(context, check))
        .await
    {
        Ok(bytes) => runner.publish_final("report.json", bytes).await,
        Err(error) => Err(error.into()),
    };
    let stop = stop.or(diff_error);
    let error = match published {
        Ok(installation) => {
            return match installation.cleanup {
                Ok(()) => Ok(stop.map_or(0, |stop| stop.exit_code)),
                Err(error) => {
                    let error = final_cleanup_stop("report.json", &error);
                    Err(final_delivery_failure(stop, error.exit_code, error.reason))
                }
            };
        }
        Err(error) => error,
    };
    let mut diagnostic = if error.unconfirmed {
        error.stop.reason
    } else {
        format!("report.json unavailable ({})", error.stop.reason)
    };
    if let Some(diff) = diff {
        let name = diff.name();
        if error.unconfirmed {
            diagnostic = format!("{diagnostic} ({name} retained for the unconfirmed report)");
        } else if let Err(rollback) = runner.rollback_final_diff(diff).await {
            diagnostic = format!("{diagnostic} ({name} rollback failed, {rollback})");
        }
    }
    Err(final_delivery_failure(
        stop,
        error.stop.exit_code,
        diagnostic,
    ))
}

fn final_cleanup_stop(name: &str, error: &io::Error) -> Stop {
    Stop::infrastructure(format!(
        "remove staging name after publishing {name}: {error}"
    ))
}

fn final_delivery_failure(prior: Option<Stop>, exit_code: i32, diagnostic: String) -> Stop {
    match prior {
        Some(stop) => Stop {
            reason: format!("{} ({diagnostic})", stop.reason),
            ..stop
        },
        None => Stop {
            exit_code,
            reason: diagnostic,
        },
    }
}

#[cfg(test)]
type SetupReportFault = super::final_publication::PublicationFault;

async fn write_setup_failure(
    artifacts: &Artifacts,
    output: &Path,
    policy: DiskPolicy,
    failure: SetupFailure,
    interrupts: &mut InterruptMonitor,
    #[cfg(test)] fault: Option<SetupReportFault>,
) -> Result<i32, Stop> {
    let SetupFailure {
        stop,
        roots,
        cutoff,
        interrupt_seen,
    } = failure;
    let published = async {
        let root = match roots {
            SetupReportRoots::Absent => None,
            SetupReportRoots::Retained(root) => Some(root),
            SetupReportRoots::Unknown => {
                return Err(Stop::infrastructure("workspace disk use is unresolved"));
            }
        };
        if Instant::now() >= cutoff {
            return Err(Stop::budget());
        }
        let output = Utf8PathBuf::from_path_buf(output.to_path_buf())
            .map_err(|_| Stop::infrastructure("output is not UTF-8"))?;
        let report = json!({"schema_version":1,"kind":"reduce","stop":stop,"best":null});
        let bytes = serde_json::to_vec_pretty(&report).map_err(Stop::infrastructure)?;
        let artifacts = artifacts.clone();
        #[cfg(test)]
        let (publication_fault, fault) = if fault
            .as_ref()
            .is_some_and(|(point, _, _)| point.starts_with("reduce.final_output."))
        {
            (fault, None)
        } else {
            (None, fault)
        };
        let mut task = StageTask::spawn(cutoff, move |check| {
            #[cfg(test)]
            let _fault = fault
                .map(|(point, skip, action)| crate::io_faults::arm_action(point, skip, action));
            stage_setup_report(&artifacts, output, root.as_deref(), policy, &bytes, check)
        });
        let completion = tokio::select! {
            biased;
            () = tokio::time::sleep_until(cutoff) => Err(Stop::budget()),
            signal = interrupts.first(), if !interrupt_seen => Err(Stop::interrupt(signal)),
            result = &mut task.completion => Ok(result),
        };
        let staged = match completion {
            Ok(result) => result
                .map_err(Stop::infrastructure)
                .and_then(|result| result.map_err(|failure| failure.stop)),
            Err(delivery_stop) => {
                drop(task.discard());
                return Err(delivery_stop);
            }
        };
        if Instant::now() >= cutoff {
            if let Ok(staged) = staged {
                drop(discard(staged));
            }
            return Err(Stop::budget());
        }
        let staged = staged?;
        FinalPublication::spawn(
            "report.json",
            cutoff,
            move |admit| staged.publish_final("report.json", admit),
            #[cfg(test)]
            publication_fault,
        )
        .wait(interrupts, interrupt_seen)
        .await
        .0
        .map_err(|failure| failure.stop)
    }
    .await;
    match published {
        Ok(installation) => match installation.cleanup {
            Ok(()) => Ok(stop.exit_code),
            Err(error) => {
                let error = final_cleanup_stop("report.json", &error);
                Err(final_delivery_failure(
                    Some(stop),
                    error.exit_code,
                    error.reason,
                ))
            }
        },
        Err(error) => Err(Stop {
            reason: format!(
                "{} (setup report unavailable, {})",
                stop.reason, error.reason
            ),
            exit_code: stop.exit_code,
        }),
    }
}

fn stage_setup_report(
    artifacts: &Artifacts,
    output: Utf8PathBuf,
    root: Option<&ManagedRunRoot>,
    policy: DiskPolicy,
    bytes: &[u8],
    check: &dyn Fn() -> io::Result<()>,
) -> Result<StagedArtifact, StageFailure> {
    check()?;
    let meter = open_disk_meter(artifacts, output, root)?;
    let capacity = |additional| -> io::Result<()> {
        check()?;
        let reading =
            crate::io_faults::checked_io!("reduce.setup_report.measure", meter.measure())?;
        if fits_on_disk(&reading, policy, additional) {
            Ok(())
        } else {
            Err(io::Error::other("disk policy exceeded"))
        }
    };
    capacity(bytes.len() as u64)?;
    let staged = artifacts.stage_write_checked("report.json", bytes, check)?;
    if let Err(error) = capacity(0) {
        return Err(staged.reject(error).into());
    }
    Ok(staged)
}

async fn normal(runner: &mut Runner, id: u64, files: &Arc<Files>) -> Result<Option<u128>, Stop> {
    let result = runner
        .execute(id, Arc::clone(files), None, runner.normal_timeout())
        .await?;
    Ok(matches!(result.termination, ProcessTermination::Exit(0)).then_some(result.elapsed_ns))
}
async fn three(
    runner: &mut Runner,
    id: u64,
    files: &Arc<Files>,
) -> Result<Option<[u128; 3]>, Stop> {
    let mut times = [0; 3];
    for slot in &mut times {
        let Some(time) = normal(runner, id, files).await? else {
            return Ok(None);
        };
        *slot = time;
    }
    Ok(Some(times))
}
async fn results(
    runner: &mut Runner,
    id: u64,
    files: &Arc<Files>,
    candidates: &[MutationCandidate],
    timeout: Duration,
) -> Result<Vec<ResultEntry>, Stop> {
    let mut results = Vec::new();
    for (i, candidate) in candidates.iter().enumerate() {
        let observation = runner
            .execute(id, Arc::clone(files), Some(candidate), timeout)
            .await?;
        let outcome = match observation.termination {
            ProcessTermination::Exit(0) => Outcome::Survived,
            ProcessTermination::Exit(_) => Outcome::Killed,
            _ => unreachable!("runner rejects non-exit outcomes"),
        };
        results.push(ResultEntry {
            id: i as u64,
            outcome,
        });
    }
    Ok(results)
}
fn confirmation_reserve_nanos(original: [u128; 3], reduced: [u128; 3]) -> u128 {
    let total = original
        .into_iter()
        .max()
        .unwrap_or(0)
        .saturating_add(reduced.into_iter().max().unwrap_or(0))
        .saturating_mul(3);
    total.saturating_add(total / 5)
}
#[allow(
    clippy::too_many_lines,
    reason = "keeps search, candidate rejection, and certification ordering explicit"
)]
async fn search(
    input: &Arc<Input>,
    runner: &mut Runner,
    state: &mut State,
    trials: &mut Vec<serde_json::Value>,
    frozen_timeout: &mut Option<Duration>,
) -> Result<(), Stop> {
    let original_files: Files = input
        .sources
        .iter()
        .map(|s| (s.path.clone(), s.bytes.clone()))
        .collect();
    let original_files = Arc::new(original_files);
    let originals = three(runner, 0, &original_files)
        .await?
        .ok_or_else(|| Stop {
            reason: "original_baseline_failed".into(),
            exit_code: 2,
        })?;
    let timeout = match input.config.limits.mutant_timeout {
        MutantTimeout::Auto => hoimin_budget_math::auto_mutant_timeout(Duration::from_nanos(
            u64::try_from(originals[0]).map_err(Stop::infrastructure)?,
        )),
        MutantTimeout::Fixed(value) => value.get(),
    };
    *frozen_timeout = Some(timeout);
    let before = results(runner, 0, &original_files, &input.candidates, timeout).await?;
    let context = Context {
        original: input.original.clone(),
        kept_spans: input.kept_spans.clone(),
        selected: (0..input.candidates.len() as u64).collect(),
        before,
        // These handles are scoped to this owned session; variant IDs are bound
        // to the actual immutable file bytes constructed immediately below.
        identity: Identity {
            source: 1,
            plan: 1,
            command: 1,
            environment: 1,
            timeout: timeout.as_nanos(),
            variant: 0,
        },
        baseline_pass: true,
        source_disjoint: true,
        selectors_unique: true,
        numerator: input.rate.0,
        denominator: input.rate.1,
    };
    if !context.valid() {
        return Err(Stop {
            reason: "original suite killed no selected mutant".into(),
            exit_code: 2,
        });
    }
    let mut groups = VecDeque::from([input.selected.clone()]);
    let mut removed = Vec::new();
    let mut id = 0u64;
    while let Some(group) = groups.pop_front() {
        if group.is_empty() {
            continue;
        }
        runner.check_deadline()?;
        if runner.remaining().as_nanos() <= confirmation_reserve_nanos(originals, originals) {
            return Err(Stop {
                reason: "final_confirmation_reserve".into(),
                exit_code: 4,
            });
        }
        id += 1;
        let mut attempt = removed.clone();
        attempt.extend(&group);
        attempt.sort_unstable();
        attempt.dedup();
        let variant_input = Arc::clone(input);
        let (attempt, variant) = runner
            .prepare_variant(move |check| {
                let variant = variant_input.variant(&attempt, check);
                (attempt, variant)
            })
            .await?;
        let Variant {
            files,
            spans,
            hashes,
        } = match variant {
            Ok(v) => v,
            Err(VariantFailure::Rejected(e)) => {
                trials.push(json!({"id":id,"removed":attempt,"rejected":e}));
                split(&mut groups, &group);
                continue;
            }
            Err(VariantFailure::Stopped(stop)) => return Err(stop),
        };
        let files = Arc::new(files);
        trials.push(json!({
            "id": id, "removed": attempt, "status": "evaluating", "variant_hashes": hashes,
        }));
        let Some(exploration) = three(runner, id, &files).await? else {
            trials.push(json!({"id":id,"removed":attempt,"rejected":"normal_test_failed"}));
            split(&mut groups, &group);
            continue;
        };
        let after = results(runner, id, &files, &input.candidates, timeout).await?;
        let faster = median(exploration)
            < state
                .best
                .as_ref()
                .map_or(median(originals), |p| median(p.exploration.values()));
        if !exact_results(&context.selected, &context.before, &after)
            || !faster
            || !pair_pass(
                input.rate.0,
                input.rate.1,
                median(originals),
                median(exploration),
            )
        {
            trials.push(json!({"id":id,"removed":attempt,"exploration_ns":exploration,"after":after,"rejected":"results_or_exploration"}));
            split(&mut groups, &group);
            continue;
        }
        if runner.remaining().as_nanos() <= confirmation_reserve_nanos(originals, exploration) {
            trials.push(json!({"id":id,"removed":attempt,"exploration_ns":exploration,"after":after,"rejected":"insufficient_final_budget"}));
            return Err(Stop {
                reason: "final_confirmation_reserve".into(),
                exit_code: 4,
            });
        }
        let mut original_pairs = [0; 3];
        let mut reduced_pairs = [0; 3];
        let mut baseline_pass = true;
        let mut pair_count = 0;
        for i in 0..3 {
            let Some(o) = normal(runner, 0, &original_files).await? else {
                baseline_pass = false;
                break;
            };
            original_pairs[i] = o;
            let Some(r) = normal(runner, id, &files).await? else {
                baseline_pass = false;
                break;
            };
            reduced_pairs[i] = r;
            pair_count += 1;
        }
        let mut evidence = context.identity.clone();
        evidence.variant = id;
        let physical: Vec<_> = spans.iter().map(|s| s.id).collect();
        let proposal = Proposal {
            id,
            retained: input
                .original
                .iter()
                .filter(|n| !physical.contains(n))
                .copied()
                .collect(),
            removed: spans,
            after,
            evidence,
            baseline_pass,
            exploration: Triple::from(exploration),
            original_pairs: Triple::from(original_pairs),
            reduced_pairs: Triple::from(reduced_pairs),
            pair_count,
            completed_at: runner.tick(),
        };
        let certified = record_trial(&context, state, trials, proposal, &hashes);
        if state.stopped {
            return Err(Stop::budget());
        }
        if certified {
            removed = physical;
            let remaining = input
                .selected
                .iter()
                .filter(|i| !removed.contains(i))
                .copied()
                .collect::<Vec<_>>();
            groups = VecDeque::from([remaining]);
        } else {
            split(&mut groups, &group);
        }
    }
    Ok(())
}

fn record_trial(
    context: &Context,
    state: &mut State,
    trials: &mut Vec<serde_json::Value>,
    proposal: Proposal,
    variant_hashes: &[VariantHash],
) -> bool {
    let completed_before_deadline = proposal.completed_at < state.deadline;
    let mut checks = context.check(&proposal);
    checks.certified &= completed_before_deadline;
    let certified = checks.certified;
    trials.push(json!({
        "proposal": proposal, "checks": checks, "variant_hashes": variant_hashes,
        "completed_before_deadline": completed_before_deadline,
    }));
    state.step(
        context,
        Event {
            tick: proposal.completed_at,
            proposal: Some(proposal),
            stop: false,
        },
    );
    certified
}
fn split(groups: &mut VecDeque<Vec<u64>>, group: &[u64]) {
    if group.len() > 1 {
        let middle = group.len() / 2;
        groups.push_front(group[middle..].to_vec());
        groups.push_front(group[..middle].to_vec());
    }
}
fn make_diff(
    input: &Input,
    removed: &[hoimin_core::reduce::Span],
    check: &ArtifactCheckpoint<'_>,
) -> Result<Vec<u8>, Stop> {
    let ids: Vec<_> = removed.iter().map(|span| span.id).collect();
    render_bytes(check, |diff| {
        for source in &input.sources {
            check().map_err(Stop::infrastructure)?;
            let local = source.local_ids(&ids);
            if local.is_empty() {
                continue;
            }
            let bytes = source
                .definitions
                .remove(&local, &source.local_ids(&input.kept))?;
            check().map_err(Stop::infrastructure)?;
            if source.bytes != bytes {
                append_file_diff(diff, source.path.as_str(), &source.bytes, &bytes)
                    .map_err(Stop::infrastructure)?;
            }
        }
        Ok(())
    })
}
fn append_file_diff(
    diff: &mut dyn io::Write,
    path: &str,
    original: &[u8],
    bytes: &[u8],
) -> io::Result<()> {
    let lines = |b: &[u8]| b.split_inclusive(|c| *c == b'\n').count();
    let old = lines(original);
    let new = lines(bytes);
    write!(
        diff,
        "--- a/{path}\n+++ b/{path}\n@@ -{},{old} +{},{new} @@\n",
        usize::from(old > 0),
        usize::from(new > 0)
    )?;
    append_lines(diff, b'-', original)?;
    append_lines(diff, b'+', bytes)
}
fn append_lines(output: &mut dyn io::Write, prefix: u8, bytes: &[u8]) -> io::Result<()> {
    for line in bytes.split_inclusive(|c| *c == b'\n') {
        output.write_all(&[prefix])?;
        output.write_all(line)?;
        if !line.ends_with(b"\n") {
            output.write_all(b"\n\\ No newline at end of file\n")?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::quint_itf::{number, states};
    use crate::workspace::{ManagedRootCoordinator, ManagedRunRoot, OwnerKind};

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_finalization_stop_capacityAndDrainStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_finalization_stop_cancelAndCleanupStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_finalization_stop_firstDrainStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_finalization_stop_firstCleanupStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_finalization_stop_bothFailStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_finalization_stop_successStep_0.itf.json"))]
    fn quint_reduce_finalization_keeps_the_primary_and_ordered_diagnostics(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let input = &expected["input"];
        let existing = |tag: &str| match tag {
            "NoStop" => None,
            "Capacity" => Some(Stop {
                reason: tag.to_owned(),
                exit_code: 4,
            }),
            "Cancelled" => Some(Stop {
                reason: tag.to_owned(),
                exit_code: 130,
            }),
            "DrainFailed" | "CleanupFailed" => Some(Stop::infrastructure(tag)),
            unknown => panic!("unknown reduce stop {unknown}"),
        };
        let mut stops = FinalizationStops {
            primary: existing(input["stop"]["tag"].as_str().unwrap()),
            secondary: Vec::new(),
        };
        for (condition, kind) in [
            ("drainFailed", "DrainFailed"),
            ("cleanupFailed", "CleanupFailed"),
        ] {
            stops.record(if input[condition] == true {
                Err(existing(kind).unwrap())
            } else {
                Ok(())
            });
        }
        let primary = stops.primary.map(|stop| (stop.reason, stop.exit_code));
        let expected_primary = existing(expected["primary"]["tag"].as_str().unwrap())
            .map(|stop| (stop.reason, stop.exit_code));
        let secondary: Vec<_> = stops
            .secondary
            .iter()
            .map(|stop| stop.reason.as_str())
            .collect();
        let expected_secondary: Vec<_> = expected["secondary"]
            .as_array()
            .unwrap()
            .iter()
            .map(|stop| stop["tag"].as_str().unwrap())
            .collect();
        assert_eq!(primary, expected_primary);
        assert_eq!(secondary, expected_secondary);
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_trial_certification_beforeStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_trial_certification_equalStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_trial_certification_afterStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_trial_certification_rejectedStep_0.itf.json"))]
    fn quint_reduce_trial_certification_agrees_with_search(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let context = Context {
            original: vec![1, 2],
            kept_spans: vec![],
            selected: vec![1],
            before: vec![ResultEntry {
                id: 1,
                outcome: Outcome::Killed,
            }],
            identity: Identity {
                source: 1,
                plan: 1,
                command: 1,
                environment: 1,
                timeout: 1,
                variant: 0,
            },
            baseline_pass: true,
            source_disjoint: true,
            selectors_unique: true,
            numerator: 1,
            denominator: 20,
        };
        let mut state = State::new(u128::from(number(&expected["deadline"])));
        let first = hoimin_core::reduce::Span {
            id: 1,
            lo: 1,
            hi: 2,
        };
        let earlier = Proposal {
            id: 1,
            retained: vec![2],
            removed: vec![first.clone()],
            after: context.before.clone(),
            evidence: Identity {
                variant: 1,
                ..context.identity.clone()
            },
            baseline_pass: true,
            exploration: [90; 3].into(),
            original_pairs: [100; 3].into(),
            reduced_pairs: [90; 3].into(),
            pair_count: 3,
            completed_at: 1,
        };
        let proposal = Proposal {
            id: 2,
            retained: vec![],
            removed: vec![
                first,
                hoimin_core::reduce::Span {
                    id: 2,
                    lo: 2,
                    hi: 3,
                },
            ],
            evidence: Identity {
                variant: 2,
                ..context.identity.clone()
            },
            baseline_pass: expected["validEvidence"].as_bool().unwrap(),
            exploration: [80; 3].into(),
            reduced_pairs: [80; 3].into(),
            completed_at: u128::from(number(&expected["completed"])),
            ..earlier.clone()
        };
        if expected["earlierBest"] == true {
            state.step(
                &context,
                Event {
                    tick: earlier.completed_at,
                    proposal: Some(earlier),
                    stop: false,
                },
            );
        }
        let mut trials = Vec::new();

        let certified = record_trial(&context, &mut state, &mut trials, proposal, &[]);

        assert_eq!(state.stopped, expected["stopped"].as_bool().unwrap());
        assert_eq!(
            state.best.map_or(0, |proposal| proposal.id),
            number(&expected["best"])
        );
        assert_eq!(trials[0]["checks"]["certified"], expected["certified"]);
        assert_eq!(trials[0]["completed_before_deadline"], !state.stopped);
        assert_eq!(certified, expected["certified"].as_bool().unwrap());
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_setup_report_absentStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_setup_report_retainedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_setup_report_retainedRefusedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_setup_report_unmeasuredStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_setup_report_refusedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_setup_report_existingStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_setup_report_rollbackStep_0.itf.json"))]
    #[tokio::test]
    async fn quint_reduce_setup_report_preserves_the_stop(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let admitted = history
            .iter()
            .any(|state| state["s"]["phase"]["tag"] == "Admitted");
        let written = history
            .iter()
            .any(|state| state["s"]["phase"]["tag"] == "Written");
        let published = expected["created"].as_bool().unwrap();
        let existing = expected["existing"].as_bool().unwrap();
        let parent = tempfile::tempdir().unwrap();
        let output = parent.path().join("output");
        let artifacts = Artifacts::create(&output).unwrap();
        let roots = match expected["roots"]["tag"].as_str().unwrap() {
            "Absent" => SetupReportRoots::Absent,
            "Retained" => {
                let parent = camino::Utf8Path::from_path(parent.path()).unwrap();
                let coordinator = ManagedRootCoordinator::open(parent).unwrap();
                let root =
                    ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap();
                std::fs::write(root.path().join("retained"), [b'x'; 8192]).unwrap();
                SetupReportRoots::Retained(std::sync::Arc::new(root))
            }
            "Unknown" => SetupReportRoots::Unknown,
            roots => panic!("unexpected setup roots {roots}"),
        };
        let policy = DiskPolicy {
            max_owned_bytes: if !admitted && matches!(roots, SetupReportRoots::Retained(_)) {
                1024u64
            } else {
                u64::MAX
            }
            .try_into()
            .unwrap(),
            min_free_bytes: if !admitted && matches!(roots, SetupReportRoots::Absent) {
                u64::MAX
            } else {
                1u64
            }
            .try_into()
            .unwrap(),
        };
        if existing {
            artifacts.write("report.json", b"preexisting").unwrap();
        }
        let fault: Option<SetupReportFault> = (written && !published).then(|| {
            (
                "reduce.setup_report.measure",
                1,
                (Box::new(|| Err(std::io::Error::other("injected post-write failure"))) as Box<_>),
            )
        });
        let failure = SetupFailure {
            stop: Stop {
                reason: "primary setup failure".into(),
                exit_code: i32::try_from(number(&expected["primary"])).unwrap(),
            },
            roots,
            cutoff: Instant::now() + Duration::from_secs(2),
            interrupt_seen: false,
        };

        let result = write_setup_failure(
            &artifacts,
            &output,
            policy,
            failure,
            &mut InterruptMonitor::spawn(),
            fault,
        )
        .await;
        let expected_exit = i32::try_from(number(&expected["exit"])).unwrap();
        let destination = output.join("report.json");
        if published {
            assert_eq!(result.unwrap(), expected_exit);
            let report: serde_json::Value =
                serde_json::from_slice(&std::fs::read(destination).unwrap()).unwrap();
            assert_eq!(report["stop"]["exit_code"], expected_exit);
            assert_eq!(report["stop"]["reason"], "primary setup failure");
        } else {
            let stop = result.unwrap_err();
            assert_eq!(stop.exit_code, expected_exit);
            assert!(
                stop.reason
                    .starts_with("primary setup failure (setup report unavailable,")
            );
            if existing {
                assert_eq!(std::fs::read(destination).unwrap(), b"preexisting");
            } else {
                assert!(!destination.exists());
            }
        }
    }

    #[tokio::test]
    async fn setup_report_refuses_to_start_at_the_existing_cutoff() {
        let trace = include_str!(
            "../../../../formal/quint/traces/reduce_setup_report_expiredBeforeAdmissionStep_0.itf.json"
        );
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let directory = tempfile::tempdir().unwrap();
        let output = directory.path().join("output");
        let artifacts = Artifacts::create(&output).unwrap();
        let mut interrupts = InterruptMonitor::spawn();

        let stop = write_setup_failure(
            &artifacts,
            &output,
            permissive_setup_policy(),
            setup_failure_at(expected, Instant::now()),
            &mut interrupts,
            None,
        )
        .await
        .unwrap_err();
        assert_eq!(
            stop.exit_code,
            i32::try_from(number(&expected["exit"])).unwrap()
        );
        assert!(stop.reason.contains("total_timeout"));
        assert!(std::fs::read_dir(output).unwrap().next().is_none());
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_setup_report_expiredWritingStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_setup_report_interruptWritingStep_0.itf.json"))]
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn quint_reduce_setup_report_does_not_wait_for_a_stopped_writer(#[case] trace: &str) {
        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let interrupted = expected["deliveryStop"]["tag"] == "Interrupted";
        let directory = tempfile::tempdir().unwrap();
        let output = directory.path().join("output");
        let artifacts = Artifacts::create(&output).unwrap();
        let (signal, received) = tokio::sync::mpsc::unbounded_channel();
        let mut interrupts = crate::interrupt::spawn_test_monitor(received, |_| {
            panic!("unexpected second interrupt")
        });
        let (entered, started) = tokio::sync::oneshot::channel();
        let (release, gate) = std::sync::mpsc::channel();
        let fault: SetupReportFault = (
            "reduce.artifact.final_write_started",
            0,
            Box::new(move || {
                entered.send(()).unwrap();
                gate.recv_timeout(Duration::from_secs(5)).unwrap();
                Ok(())
            }),
        );
        let failure = setup_failure_at(
            expected,
            Instant::now()
                + if interrupted {
                    Duration::from_secs(4)
                } else {
                    Duration::from_millis(600)
                },
        );
        let write_path = output.clone();
        let mut task = tokio::spawn(async move {
            write_setup_failure(
                &artifacts,
                &write_path,
                permissive_setup_policy(),
                failure,
                &mut interrupts,
                Some(fault),
            )
            .await
        });
        tokio::time::timeout(Duration::from_secs(1), started)
            .await
            .unwrap()
            .unwrap();
        if interrupted {
            signal.send(Ok(())).unwrap();
        }
        let Ok(outcome) = tokio::time::timeout(Duration::from_millis(1250), &mut task).await else {
            release.send(()).unwrap();
            let _ = task.await;
            panic!("setup report waited for the held writer after the stop");
        };
        let stop = outcome.unwrap().unwrap_err();
        assert_eq!(
            stop.exit_code,
            i32::try_from(number(&expected["exit"])).unwrap()
        );
        assert!(stop.reason.starts_with("primary setup failure"));
        assert!(stop.reason.contains(if interrupted {
            "cancelled"
        } else {
            "total_timeout"
        }));
        assert!(!output.join("report.json").exists());
        release.send(()).unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while std::fs::read_dir(&output).unwrap().next().is_some() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn quint_reduce_setup_final_name_can_remain_unconfirmed_after_a_stop() {
        let history = states(include_str!(
            "../../../../formal/quint/traces/reduce_final_publication_heldSetupReportStep_0.itf.json"
        ));
        let expected = &history.last().unwrap()["s"];
        let directory = tempfile::tempdir().unwrap();
        let output = directory.path().join("output");
        let artifacts = Artifacts::create(&output).unwrap();
        let (_signals, received) = tokio::sync::mpsc::unbounded_channel();
        let mut interrupts = crate::interrupt::spawn_test_monitor(received, |_| {});
        let (entered, started) = tokio::sync::oneshot::channel();
        let (release, hold) = std::sync::mpsc::channel();
        let failure = SetupFailure {
            stop: Stop {
                reason: "primary setup failure".into(),
                exit_code: i32::try_from(number(&expected["prior"])).unwrap(),
            },
            roots: SetupReportRoots::Absent,
            cutoff: Instant::now() + Duration::from_millis(700),
            interrupt_seen: false,
        };
        let write_path = output.clone();
        let mut task = tokio::spawn(async move {
            write_setup_failure(
                &artifacts,
                &write_path,
                permissive_setup_policy(),
                failure,
                &mut interrupts,
                Some((
                    "reduce.final_output.publish",
                    0,
                    Box::new(move || {
                        entered.send(()).unwrap();
                        hold.recv_timeout(Duration::from_secs(5))
                            .map_err(std::io::Error::other)
                    }),
                )),
            )
            .await
        });
        tokio::time::timeout(Duration::from_secs(1), started)
            .await
            .unwrap()
            .unwrap();
        let Ok(result) = tokio::time::timeout(Duration::from_millis(1500), &mut task).await else {
            release.send(()).unwrap();
            let _ = task.await;
            panic!("setup final name held the session after a stop");
        };
        let stop = result.unwrap().unwrap_err();
        assert_eq!(
            stop.exit_code,
            i32::try_from(number(&expected["exit"])).unwrap()
        );
        assert!(stop.reason.starts_with("primary setup failure"));
        assert!(
            stop.reason
                .contains("report.json publication was not confirmed")
        );
        let report = output.join("report.json");
        assert!(!report.exists());
        release.send(()).unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while !report.exists() {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .unwrap();
        let actual: serde_json::Value =
            serde_json::from_slice(&std::fs::read(report).unwrap()).unwrap();
        assert_eq!(actual["stop"]["reason"], "primary setup failure");
    }

    #[tokio::test]
    async fn quint_reduce_final_alias_failure_preserves_setup_stop() {
        let history = states(include_str!(
            "../../../../formal/quint/traces/reduce_final_publication_setupAliasFailureStep_0.itf.json"
        ));
        let expected = &history.last().unwrap()["s"];
        let directory = tempfile::tempdir().unwrap();
        let output = directory.path().join("output");
        let artifacts = Artifacts::create(&output).unwrap();
        let (_signals, received) = tokio::sync::mpsc::unbounded_channel();
        let mut interrupts = crate::interrupt::spawn_test_monitor(received, |_| {});
        let failure = SetupFailure {
            stop: Stop {
                reason: "primary setup failure".into(),
                exit_code: i32::try_from(number(&expected["prior"])).unwrap(),
            },
            roots: SetupReportRoots::Absent,
            cutoff: Instant::now() + Duration::from_secs(5),
            interrupt_seen: false,
        };
        let result = write_setup_failure(
            &artifacts,
            &output,
            permissive_setup_policy(),
            failure,
            &mut interrupts,
            Some((
                "reduce.final_output.cleanup",
                0,
                Box::new(|| Err(std::io::Error::other("staging alias failure"))),
            )),
        )
        .await;
        assert_eq!(output.join("report.json").exists(), expected["report"]);
        let stop = result.expect_err("setup report cleanup failure needs a diagnostic");
        assert_eq!(
            stop.exit_code,
            i32::try_from(number(&expected["exit"])).unwrap()
        );
        assert!(stop.reason.starts_with("primary setup failure"));
        assert!(
            stop.reason
                .contains("remove staging name after publishing report.json")
        );
    }

    fn setup_failure_at(expected: &serde_json::Value, cutoff: Instant) -> SetupFailure {
        SetupFailure {
            stop: Stop {
                reason: "primary setup failure".into(),
                exit_code: i32::try_from(number(&expected["primary"])).unwrap(),
            },
            roots: SetupReportRoots::Absent,
            cutoff,
            interrupt_seen: false,
        }
    }

    fn permissive_setup_policy() -> DiskPolicy {
        DiskPolicy {
            max_owned_bytes: u64::MAX.try_into().unwrap(),
            min_free_bytes: 1.try_into().unwrap(),
        }
    }

    #[tokio::test]
    async fn quint_reduce_interrupt_before_input_keeps_output_absent() {
        let history = crate::quint_itf::states(include_str!(
            "../../../../formal/quint/traces/reduce_workspace_preparation_interruptBeforeSetupStep_0.itf.json"
        ));
        let expected = &history.last().unwrap()["s"];
        let directory = tempfile::tempdir().unwrap();
        let output = directory.path().join("output");
        let args = ReduceArgs {
            plan: directory.path().join("missing-plan.json"),
            candidate: vec!["unused".into()],
            test: vec!["test.py:example".into()],
            keep: vec![],
            total_timeout: "30s".into(),
            min_reduction: "5".into(),
            output: output.clone(),
        };
        let (signals, received) = tokio::sync::mpsc::unbounded_channel();
        let interrupts = crate::interrupt::spawn_test_monitor(received, |_| {
            panic!("unexpected repeated interrupt")
        });
        signals.send(Ok(())).unwrap();
        tokio::task::yield_now().await;

        let exit = run_with_interrupts(args, interrupts, None).await.unwrap();

        assert_eq!(expected["cause"]["tag"], "Interrupted");
        assert_eq!(expected["root"]["tag"], "Absent");
        assert_eq!(exit, 130);
        assert!(!output.exists());
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_confirmation_reserve_belowStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_confirmation_reserve_equalStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_confirmation_reserve_aboveStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_confirmation_reserve_wideStep_0.itf.json"))]
    fn quint_reduce_confirmation_reserve_preserves_full_nanoseconds(#[case] trace: &str) {
        let states = crate::quint_itf::states(trace);
        let expected = &states.last().unwrap()["s"];
        assert_eq!(expected["decided"], true);
        let nanos =
            |value: &serde_json::Value| value["#bigint"].as_str().unwrap().parse::<u128>().unwrap();
        let samples = |key: &str| {
            let items = expected[key].as_array().unwrap();
            assert_eq!(items.len(), 3);
            std::array::from_fn(|i| nanos(&items[i]))
        };

        let reserved = confirmation_reserve_nanos(samples("original"), samples("reduced"));

        assert_eq!(reserved, nanos(&expected["reserved"]));
        assert_eq!(
            nanos(&expected["remaining"]) > reserved,
            expected["admitted"].as_bool().unwrap()
        );
    }
    use std::io::Write;

    fn apply_patch(original: &[u8], patch: &[u8], file_name: &str) -> Vec<u8> {
        let directory = tempfile::tempdir().unwrap();
        std::fs::write(directory.path().join(file_name), original).unwrap();
        let mut child = std::process::Command::new("git")
            .arg("apply")
            .current_dir(directory.path())
            .stdin(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(patch).unwrap();
        let result = child.wait_with_output().unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        std::fs::read(directory.path().join(file_name)).unwrap()
    }
    #[rstest::rstest]
    #[case(b"def test_a(): pass\n", b"", "checks.py")]
    #[case(
        b"# coding: latin-1\r\nname='\xe9'\r\ndef test_a(): pass\r\n",
        b"# coding: latin-1\r\nname='\xe9'\r\n",
        "checks.py"
    )]
    #[case(b"def test_a(): pass", b"", "checks.py")]
    #[case(b"def test_a(): pass\n", b"", "check file.py")]
    fn diff_applies_to_the_exact_validated_bytes(
        #[case] original: &[u8],
        #[case] expected: &[u8],
        #[case] file_name: &str,
    ) {
        // Arrange
        let mut patch = Vec::new();
        append_file_diff(&mut patch, file_name, original, expected).unwrap();
        // Act
        let actual = apply_patch(original, &patch, file_name);
        // Assert
        assert_eq!(actual, expected);
    }
}
