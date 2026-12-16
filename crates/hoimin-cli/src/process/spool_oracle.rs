//! Compare first-write failures before EOF with the Lean drain and process decisions.
use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, OnceLock};
use std::task::{Context, Wake, Waker};

use hoimin_core::{EffectFailed, EffectId, ProcessTermination};
use serde::Deserialize;

use super::super::tests::{drain_task, execution_context, output_ref};
use super::super::{
    CompletionGuard, OutputDrainOutcome, POST_TERMINATION_GRACE, ProcessHandler, await_output,
    combine_process_and_output, failure_message,
};
use super::{
    FileOutputSink, PIPE_CHANNEL_CHUNKS, ProcessCancellation, SpoolAdmission, SpoolFailure,
    collect_output_with_sink, pipe_channel,
};

use crate::resource::{PortableBackend, ResourceBackend};
use crate::workspace::{
    DiskMeter, DiskWriteBudget, FilesystemKey, RootCapability, SystemAvailableSpace, WorkspaceError,
};

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
    limit: u64,
    floor: u64,
    cancelled: bool,
    pending: u64,
    published: String,
    stdout: String,
    stderr: String,
    finish: String,
    process_failed: bool,
    merged: Vec<String>,
    #[serde(rename = "final")]
    diagnostics: Vec<String>,
    joined: bool,
    infer_joined: Option<bool>,
}

// The first chunk needs two bytes. Refuse it at either capacity gate or
// let it reach a read-only file so an admitted write cannot be confirmed.
async fn sink(
    root: &camino::Utf8Path,
    case: &Case,
    cancellation: ProcessCancellation,
    failure: SpoolFailure,
) -> (FileOutputSink, FilesystemKey) {
    let path = root.join("spool");
    std::fs::write(&path, []).unwrap();
    let file = tokio::fs::OpenOptions::new()
        .read(true)
        .open(&path)
        .await
        .unwrap();
    let destination = file.try_clone().await.unwrap().into_std().await;
    let meter = DiskMeter::new(
        vec![RootCapability::open(root).unwrap()],
        SystemAvailableSpace,
    );
    let reading = meter.measure().unwrap();
    assert_eq!(reading.owned_bytes, 0);
    let (&key, &available) = reading.available_by_filesystem.first_key_value().unwrap();
    assert!(available > 3, "the write fixture needs four free bytes");
    let budget = Arc::new(DiskWriteBudget::new(
        hoimin_core::DiskPolicy {
            max_owned_bytes: case.limit.try_into().unwrap(),
            min_free_bytes: case.floor.try_into().unwrap(),
        },
        Some(reading.owned_bytes),
        meter,
    ));
    let sink = FileOutputSink {
        file,
        admission: Some(SpoolAdmission {
            budget,
            cancellation,
            failure: Some(failure),
            path: Arc::new(path),
            destination: Arc::new(destination),
            retained: 0,
        }),
    };
    (sink, key)
}

fn publication_tag(first: &EffectFailed) -> &'static str {
    match first.failure.code() {
        "process.output.write" => "write",
        hoimin_core::WORKSPACE_SIZE_EXCEEDED => "owned",
        hoimin_core::FILESYSTEM_RESERVE_REACHED => "reserve",
        other => panic!("unexpected publication {other}"),
    }
}

fn diagnostics(error: &EffectFailed, first: &EffectFailed) -> Vec<&'static str> {
    let mut tags = Vec::new();
    for (index, field) in failure_message(error).split("; ").enumerate() {
        let message = if index == 0 {
            field
        } else {
            field.split_once(": ").unwrap().1
        };
        let (tag, code) = match message {
            "stdout" => ("stdout", "process.stdout.read"),
            "stderr" => ("stderr", "process.stderr.read"),
            "fixture process failure" => ("process", "process.resource.terminate"),
            "timed out draining process output after termination" => {
                ("timeout", "process.output.close.timeout")
            }
            s if s == failure_message(first) => (publication_tag(first), first.failure.code()),
            s if s.contains("cancelled") => ("join", "process.output.join"),
            other => panic!("unexpected diagnostic {other:?} in {error:?}"),
        };
        if index == 0 {
            assert_eq!(error.failure.code(), code);
        }
        tags.push(tag);
    }
    tags
}

// The strict limit forces a fresh scan. Subtract the visible extent
// from the reported excess to isolate the unconfirmed charge.
pub(super) fn check_charges(
    root: &camino::Utf8Path,
    budget: &Arc<DiskWriteBudget>,
    key: FilesystemKey,
    limit: u64,
    visible: u64,
    pending: u64,
) {
    let result = budget.reserve_with(root, limit, key, true, || {
        panic!("the owned limit must reject before the filesystem check")
    });
    let Err(WorkspaceError::OwnedWorkspaceLimit {
        planned,
        limit: observed,
    }) = result
    else {
        panic!("expected an owned limit refusal");
    };
    assert_eq!(observed, limit);
    assert_eq!(planned - limit, visible + pending);
    // Force the destination check to fail so its diagnostic exposes all pending bytes.
    let refusal = budget.reserve_with(root, 1, key, true, || Ok(0));
    let Err(WorkspaceError::CopyFilesystemReserve { additional, .. }) = refusal else {
        panic!("expected a filesystem reserve refusal with {pending} bytes pending");
    };
    assert_eq!(additional - 1, pending);
}

// Read the published failure in the notification itself. Polling the
// waiter again after the collector returns would miss a reversed order.
struct AtWake {
    published: SpoolFailure,
    first: OnceLock<Option<EffectFailed>>,
}

impl Wake for AtWake {
    fn wake(self: Arc<Self>) {
        self.first.get_or_init(|| self.published.observed());
    }
}

fn watch(
    published: &SpoolFailure,
    waiter: std::pin::Pin<&mut impl Future<Output = ()>>,
) -> Arc<AtWake> {
    let observation = Arc::new(AtWake {
        published: published.clone(),
        first: OnceLock::new(),
    });
    let waker = Waker::from(Arc::clone(&observation));
    assert!(waiter.poll(&mut Context::from_waker(&waker)).is_pending());
    observation
}

#[test]
fn wake_observation_detects_reversed_publication() {
    let published = SpoolFailure::new(EffectId(48));
    let cancellation = ProcessCancellation::new();
    let mut waiter = std::pin::pin!(cancellation.cancelled());
    let wake = watch(&published, waiter.as_mut());
    cancellation.cancel();
    published.record(&std::io::Error::other(
        WorkspaceError::OwnedWorkspaceLimit {
            planned: 2,
            limit: 2,
        },
    ));
    assert_eq!(publication_tag(&published.observed().unwrap()), "owned");
    assert!(cancellation.is_cancelled());
    assert_eq!(wake.first.get(), Some(&None));
}

async fn replay(case: &Case) -> (Vec<&'static str>, OutputDrainOutcome) {
    let id = EffectId(48);
    let published = SpoolFailure::new(id);
    let directory = tempfile::tempdir().unwrap();
    let root = camino::Utf8Path::from_path(directory.path()).unwrap();
    let cancellation = ProcessCancellation::new();
    let mut waiter = std::pin::pin!(cancellation.cancelled());
    let wake = watch(&published, waiter.as_mut());
    let (file, key) = sink(root, case, cancellation.clone(), published.clone()).await;
    let budget = Arc::clone(&file.admission.as_ref().unwrap().budget);
    let (sender, receiver) = pipe_channel();
    let collector = tokio::spawn(collect_output_with_sink(
        "output".into(),
        64,
        receiver,
        Ok(file),
        Some(published.clone()),
    ));
    // A second receive must happen after the collector has recorded the
    // first failure. Keep a sender until the scheduled EOF or abort.
    for _ in 0..PIPE_CHANNEL_CHUNKS + 2 {
        sender.send(vec![1, 2]).await.unwrap();
    }
    let first = published.observed().unwrap();
    assert_eq!(publication_tag(&first), case.published);
    assert_eq!(cancellation.is_cancelled(), case.cancelled);
    assert_eq!(
        wake.first.get().map(Option::as_ref),
        case.cancelled.then_some(Some(&first)),
        "{case:?}"
    );
    published.record(&std::io::Error::other("later failure"));
    assert_eq!(published.observed().as_ref(), Some(&first));
    assert!(!collector.is_finished());
    check_charges(root, &budget, key, case.limit, 0, case.pending);
    let mut eof = Some(sender);
    match case.finish.as_str() {
        "returned" => drop(eof.take()),
        "join_failed" => collector.abort(),
        "expired" => (),
        other => panic!("unknown collector schedule {other}"),
    }
    let stdout = drain_task("stdout", &case.stdout, ());
    let stderr = drain_task("stderr", &case.stderr, ());
    while (case.stdout != "close_timed_out" && !stdout.is_finished())
        || (case.stderr != "close_timed_out" && !stderr.is_finished())
        || (case.finish != "expired" && !collector.is_finished())
    {
        tokio::task::yield_now().await;
    }
    let outcome = await_output(
        id,
        stdout,
        stderr,
        collector,
        tokio::time::Instant::now() + POST_TERMINATION_GRACE,
        Some(&published),
    )
    .await;
    drop(eof);
    check_charges(root, &budget, key, case.limit, 0, case.pending);
    assert_eq!(outcome.quiescent, case.joined, "{case:?}");
    assert_eq!(
        diagnostics(outcome.result.as_ref().unwrap_err(), &first),
        case.merged,
        "{case:?}"
    );
    let process = if case.process_failed {
        Err(EffectFailed::other(
            id,
            "process.resource.terminate",
            "fixture process failure",
        ))
    } else {
        Ok(ProcessTermination::Exit(0))
    };
    let error = combine_process_and_output(
        process,
        outcome.result.clone(),
        &execution_context("mutant"),
        output_ref(),
    )
    .expect_err("a published failure is fatal");
    assert_eq!(cancellation.is_cancelled(), case.cancelled);
    let observed = diagnostics(&error, &first);
    assert_eq!(std::fs::metadata(root.join("spool")).unwrap().len(), 0);
    assert_eq!(observed, case.diagnostics, "{case:?}");
    (observed, outcome)
}

// The completion guard consumes only the quiescence flag. Retain one
// real outcome per diagnostic sequence and flag for the pair replay.
type Samples = BTreeMap<Vec<String>, BTreeMap<bool, OutputDrainOutcome>>;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PairRow {
    schema: u8,
    first: Vec<String>,
    admission: [Option<bool>; 21],
}

async fn check_pairs(samples: &Samples) {
    let rows = include_str!("../../../../formal/HoiminOracle/corpus/process-spool-pairs.jsonl")
        .lines()
        .map(|line| serde_json::from_str::<PairRow>(line).unwrap())
        .collect::<Vec<_>>();
    assert_eq!(rows.len(), 21);
    assert_eq!(
        rows.iter().map(|row| &row.first).collect::<BTreeSet<_>>(),
        samples.keys().collect::<BTreeSet<_>>()
    );
    let root = tempfile::tempdir().unwrap();
    let path = camino::Utf8Path::from_path(root.path()).unwrap();
    for row in &rows {
        assert_eq!(row.schema, 1);
        for (column, prediction) in rows.iter().zip(row.admission) {
            let mut admissions = BTreeSet::new();
            for left in samples[&row.first].values() {
                for right in samples[&column.first].values() {
                    let handler = ProcessHandler::new(
                        ResourceBackend::Portable(PortableBackend::for_tests()),
                        path.to_owned(),
                    );
                    for drain in [left, right] {
                        let guard = CompletionGuard::enter(
                            &handler.active_output_drains,
                            &handler.output_drain_failed,
                        );
                        drain.clone().finish(guard).unwrap_err();
                    }
                    let report = handler.drain_for_shutdown(POST_TERMINATION_GRACE).await;
                    assert!(report.all_reaped);
                    let admitted = crate::shell::drain_cleanup_admitted(&report, true, true);
                    admissions.insert(admitted);
                }
            }
            let expected =
                prediction.map_or_else(|| BTreeSet::from([false, true]), |b| BTreeSet::from([b]));
            assert_eq!(
                admissions, expected,
                "{:?} then {:?}",
                row.first, column.first
            );
        }
    }
}

#[tokio::test(start_paused = true)]
async fn published_spool_failure_matches_lean() {
    let cases = include_str!("../../../../formal/HoiminOracle/corpus/process-spool-failure.jsonl")
        .lines()
        .map(|line| serde_json::from_str::<Case>(line).unwrap())
        .collect::<Vec<_>>();
    let mut inputs = BTreeSet::new();
    let mut samples = Samples::new();
    let mut joins = BTreeMap::<_, BTreeSet<bool>>::new();
    for case in &cases {
        assert_eq!(case.schema, 2);
        assert!(inputs.insert((
            case.limit,
            case.floor,
            &case.stdout,
            &case.stderr,
            &case.finish,
            case.process_failed
        )));
        let (observed, outcome) = replay(case).await;
        let projection = observed
            .iter()
            .map(|tag| match *tag {
                "stdout" | "stderr" => "pipe".to_owned(),
                other => other.to_owned(),
            })
            .collect();
        joins.entry(observed).or_default().insert(outcome.quiescent);
        samples
            .entry(projection)
            .or_default()
            .insert(outcome.quiescent, outcome);
    }
    assert_eq!(inputs.len(), 162);
    assert_eq!(samples.values().map(BTreeMap::len).sum::<usize>(), 27);
    check_pairs(&samples).await;
    for case in &cases {
        let key = case
            .diagnostics
            .iter()
            .map(String::as_str)
            .collect::<Vec<_>>();
        let evidence = &joins[&key];
        let inferred = (evidence.len() == 1).then(|| *evidence.first().unwrap());
        assert_eq!(inferred, case.infer_joined, "{case:?}");
    }
}
