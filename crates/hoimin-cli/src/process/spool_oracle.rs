//! Compare first-write failures before EOF with the Lean drain and process decisions.
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use hoimin_core::{EffectFailed, EffectId, ProcessTermination};
use serde::Deserialize;

use super::super::tests::{drain_task, execution_context, output_ref};
use super::super::{
    POST_TERMINATION_GRACE, await_output, combine_process_and_output, failure_message,
};
use super::{
    FileOutputSink, PIPE_CHANNEL_CHUNKS, ProcessCancellation, SpoolAdmission, SpoolFailure,
    collect_output_with_sink, pipe_channel,
};

use crate::workspace::{
    DiskMeter, DiskWriteBudget, FilesystemKey, RootCapability, SystemAvailableSpace, WorkspaceError,
};

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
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
    tag: &str,
    cancellation: ProcessCancellation,
    failure: SpoolFailure,
) -> FileOutputSink {
    let path = root.join("spool");
    std::fs::write(&path, []).unwrap();
    let file = tokio::fs::OpenOptions::new()
        .read(true)
        .write(tag != "write")
        .open(&path)
        .await
        .unwrap();
    let destination = file.try_clone().await.unwrap().into_std().await;
    let limit = if tag == "owned" { 2_u64 } else { 4 };
    let reserve = if tag == "reserve" { u64::MAX } else { 1 };
    let budget = Arc::new(DiskWriteBudget::new(
        hoimin_core::DiskPolicy {
            max_owned_bytes: limit.try_into().unwrap(),
            min_free_bytes: reserve.try_into().unwrap(),
        },
        Some(0),
        DiskMeter::new(
            vec![RootCapability::open(root).unwrap()],
            SystemAvailableSpace,
        ),
    ));
    FileOutputSink {
        file,
        admission: Some(SpoolAdmission {
            budget,
            cancellation,
            failure: Some(failure),
            path: Arc::new(path),
            destination: Arc::new(destination),
            retained: 0,
        }),
    }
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

// A request at the strict limit must fail after a fresh scan. With
// zero visible bytes, the excess is exactly the outstanding charge.
fn pending_bytes(root: &camino::Utf8Path, budget: &Arc<DiskWriteBudget>, limit: u64) -> u64 {
    let result = budget.reserve_with(root, limit, FilesystemKey(0), true, || {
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
    planned - limit
}

async fn replay(case: &Case) -> (Vec<&'static str>, bool) {
    let id = EffectId(48);
    let published = SpoolFailure::new(id);
    let directory = tempfile::tempdir().unwrap();
    let root = camino::Utf8Path::from_path(directory.path()).unwrap();
    let cancellation = ProcessCancellation::new();
    let file = sink(
        root,
        &case.published,
        cancellation.clone(),
        published.clone(),
    )
    .await;
    let budget = Arc::clone(&file.admission.as_ref().unwrap().budget);
    let limit = if case.published == "owned" { 2 } else { 4 };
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
    assert_eq!(cancellation.is_cancelled(), case.published != "write");
    published.record(&std::io::Error::other("later failure"));
    assert_eq!(published.observed().as_ref(), Some(&first));
    assert!(!collector.is_finished());
    let charged = pending_bytes(root, &budget, limit);
    assert_eq!(charged, if case.published == "write" { 2 } else { 0 });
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
    assert_eq!(pending_bytes(root, &budget, limit), charged);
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
        outcome.result,
        &execution_context("mutant"),
        output_ref(),
    )
    .expect_err("a published failure is fatal");
    let observed = diagnostics(&error, &first);
    assert_eq!(std::fs::metadata(root.join("spool")).unwrap().len(), 0);
    assert_eq!(observed, case.diagnostics, "{case:?}");
    (observed, outcome.quiescent)
}

#[tokio::test(start_paused = true)]
async fn published_spool_failure_matches_lean() {
    let cases = include_str!("../../../../formal/HoiminOracle/corpus/process-spool-failure.jsonl")
        .lines()
        .map(|line| serde_json::from_str::<Case>(line).unwrap())
        .collect::<Vec<_>>();
    let mut inputs = BTreeSet::new();
    let mut joins = BTreeMap::<_, BTreeSet<bool>>::new();
    for case in &cases {
        assert_eq!(case.schema, 1);
        assert!(inputs.insert((
            &case.published,
            &case.stdout,
            &case.stderr,
            &case.finish,
            case.process_failed
        )));
        let (observed, joined) = replay(case).await;
        joins.entry(observed).or_default().insert(joined);
    }
    assert_eq!(inputs.len(), 162);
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
