//! Run the shell through a paused archive operation after SQLite has
//! answered `FinishSession`. The caller and the worker can settle separately.
use super::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum Point {
    Readback,
    Install,
    Fallback,
}

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
#[allow(clippy::struct_excessive_bools)] // All five input switches are varied independently.
struct Schedule {
    schema: u8,
    point: Point,
    cancel: bool,
    late: bool,
    occupied: bool,
    complete: bool,
    commit: bool,
    expected: Receipt,
}

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
#[allow(clippy::struct_excessive_bools)] // Snapshots of the destination, stage and SQLite.
struct Receipt {
    worker: ArchiveWorkerResult,
    exit_code: Option<i32>,
    archive_exit: Option<i32>,
    archive_error: Option<String>,
    diagnostic: Option<String>,
    retained: bool,
    published_at_return: bool,
    published: bool,
    complete: bool,
    finished: bool,
    resume: ResumeDeliveryExpectation,
}

fn check_file(path: &Path, published: bool, occupied: bool, live: &[u8]) {
    if published {
        assert!(!occupied);
        assert_eq!(crate::test_report::read_saved(path), live);
        crate::progress::read_report(path).unwrap();
    } else if occupied {
        assert_eq!(std::fs::read(path).unwrap(), COMPETING);
    } else {
        assert!(!path.try_exists().unwrap());
    }
}

fn check_diagnostics(bytes: &[u8], expected: &Receipt, run_id: &str) {
    let errors = complete_delivery_events(bytes)
        .filter_map(|event| {
            let OutputEvent::Diagnostic(d) = event else {
                panic!("unexpected stderr record {event:?}");
            };
            assert_eq!(d.run_id, run_id);
            d.code.starts_with("report.archive.").then_some(d.code)
        })
        .collect::<Vec<_>>();
    assert_eq!(errors, expected.diagnostic.as_slice());
}

async fn wait_for_receipt(
    case: &Schedule,
    observed: &RunControl,
    timeout: Duration,
    mut run: impl Future<Output = Result<i32, String>> + Unpin,
    release: &std::sync::mpsc::Sender<()>,
) -> Result<i32, String> {
    if case.cancel {
        observed.cancel();
        tokio::select! {
            result = &mut run => panic!("returned before archive interruption: {result:?}"),
            () = coverage_tests::wait_for_finalization_event(observed, "archive_cancel_observed") => {}
        }
    }
    if case.late {
        advance_test_clock(if case.cancel || !case.commit {
            observed.shutdown_grace
        } else {
            timeout
        })
        .await;
    } else {
        release.send(()).unwrap();
    }
    tokio::time::timeout(Duration::from_secs(5), run)
        .await
        .unwrap()
}

fn arm_pause(
    control: &RunControl,
    point: Point,
) -> (
    oneshot::Receiver<()>,
    std::sync::mpsc::Sender<()>,
    oneshot::Receiver<ArchiveWorkerResult>,
) {
    let (entered, ready) = oneshot::channel();
    let (release, wait) = std::sync::mpsc::channel();
    let (done, settled) = oneshot::channel();
    *control.archive_pause.lock().unwrap() = Some(ArchivePause {
        point: match point {
            Point::Readback => "report.archive.readback",
            Point::Install => "report.archive.install",
            Point::Fallback => "report.archive.rename",
        },
        on_release: match point {
            #[cfg(any(target_os = "linux", target_os = "macos"))]
            Point::Fallback => Err(rustix::io::Errno::NOSYS.into()),
            #[cfg(not(any(target_os = "linux", target_os = "macos")))]
            Point::Fallback => unreachable!("no exclusive rename fallback on this platform"),
            Point::Readback | Point::Install => Ok(()),
        },
        entered,
        release: wait,
        settled: done,
    });
    (ready, release, settled)
}

fn check_result(case: &Schedule, observed: &RunControl, result: &Result<i32, String>) {
    let expected = &case.expected;
    let archive = observed
        .archive_result
        .lock()
        .unwrap()
        .take()
        .expect("archive waiter returned");
    assert_eq!(archive.exit, expected.archive_exit, "{case:?}");
    let diagnostics: Vec<_> = archive.diagnostics.iter().map(|(code, _)| *code).collect();
    assert_eq!(diagnostics, expected.archive_error.as_slice(), "{case:?}");
    assert_eq!(
        result.as_ref().ok().copied(),
        expected.exit_code,
        "{case:?}: {result:?}"
    );
    if let Err(error) = result {
        assert!(
            error.contains("failure: shutdown grace expired"),
            "{case:?}: {error}"
        );
        assert!(
            error.contains("workspace.cleanup.deferred:"),
            "{case:?}: {error}"
        );
    }
}

async fn replay(case: Schedule, id: &str) {
    assert_eq!(case.schema, 1);
    let project = tempfile::tempdir().unwrap();
    let artifacts = tempfile::tempdir().unwrap();
    let session = Utf8PathBuf::from_path_buf(artifacts.path().join("session.sqlite3")).unwrap();
    let path = artifacts.path().join("report.zst");
    let config = delivery_session_test_config(&project, &session, case.complete);
    let mut control = delivery_test_control(true);
    control.shutdown_grace = Duration::from_secs(15);
    let (ready, release, settled) = arm_pause(&control, case.point);
    let observed = control.clone();
    let stdout = CollectingWriter::default();
    let stderr = CollectingWriter::default();
    let out = FinalRecordWriter {
        fail_write: false,
        fail_flush: false,
        record: Vec::new(),
        progress: FinalRecordProgress::Pending,
        captured: stdout.clone(),
        reject_commit: (!case.commit).then(|| session.clone()),
    };
    let mut run = Box::pin(run_loop_with_report_control(
        config.clone(),
        out,
        stderr.clone(),
        control,
        Some(path.clone()),
    ));
    tokio::select! {
        result = &mut run => panic!("{id}: returned before pause: {result:?}"),
        ready = tokio::time::timeout(Duration::from_secs(10), ready) => ready.unwrap().unwrap(),
    }
    let expected = &case.expected;
    let bytes = stdout.snapshot();
    let stage = private_stage(artifacts.path());
    assert_eq!(
        crate::test_report::read_saved(stage.join("report.zst")),
        bytes
    );
    assert!(!path.try_exists().unwrap());
    let prior = check_store(
        &session,
        &bytes,
        case.complete,
        Some(case.complete),
        expected.finished,
        expected.complete,
    );
    assert!(delivery_events(&observed).contains(&"session_finish_requested"));
    if case.occupied && !case.late {
        std::fs::write(&path, COMPETING).unwrap();
    }
    let result = wait_for_receipt(
        &case,
        &observed,
        config.limits.total_timeout.get(),
        run,
        &release,
    )
    .await;
    check_result(&case, &observed, &result);
    check_diagnostics(&stderr.snapshot(), expected, &prior.run_id);
    assert_eq!(stage.try_exists().unwrap(), expected.retained);
    check_file(
        &path,
        expected.published_at_return,
        case.occupied && !case.late,
        &bytes,
    );
    let read = || read_delivery_run(&open_delivery_database(&session), prior.run_id.clone());
    assert_eq!(read(), prior);
    if case.late {
        assert_eq!(
            crate::test_report::read_saved(stage.join("report.zst")),
            bytes
        );
        if case.occupied {
            std::fs::write(&path, COMPETING).unwrap();
        }
        release.send(()).unwrap();
    }
    let worker = tokio::time::timeout(Duration::from_secs(5), settled)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(worker, expected.worker, "{case:?}");
    assert!(!stage.try_exists().unwrap());
    check_file(&path, expected.published, case.occupied, &bytes);
    assert_eq!(stdout.snapshot(), bytes);
    assert_eq!(read(), prior);
    if !case.commit {
        rusqlite::Connection::open(&session)
            .unwrap()
            .execute_batch("DROP TRIGGER reject_finish; DROP TABLE finish_fault;")
            .unwrap();
    }
    resume_after_final_delivery(config, &session, &prior, id, &expected.resume).await;
}

#[rstest::rstest]
#[case::readback(Point::Readback)]
#[case::install(Point::Install)]
#[tokio::test(flavor = "current_thread")]
async fn archive_receipt_matches_lean(#[case] point: Point) {
    run_schedules(point).await;
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
#[tokio::test(flavor = "current_thread")]
async fn unsupported_rename_requires_fresh_admission() {
    run_schedules(Point::Fallback).await;
}

async fn run_schedules(point: Point) {
    let corpus =
        include_str!("../../../../../../../../../formal/HoiminOracle/corpus/worker-receipt.jsonl");
    let mut count = 0;
    for (index, line) in corpus.lines().enumerate() {
        let case: Schedule = serde_json::from_str(line).unwrap();
        if case.point == point {
            replay(case, &format!("worker-receipt.jsonl:{}", index + 1)).await;
            count += 1;
        }
    }
    assert_eq!(count, 32);
}
