//! Run the shell through a paused archive operation after SQLite has
//! answered `FinishSession`. The caller and the worker can settle separately.
use super::*;

mod cleanup;

#[derive(Debug, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum ArchiveWorkerResult {
    Saved,
    Timeout,
    Refused,
}

#[derive(Debug, serde::Deserialize)]
#[serde(untagged)]
enum Diagnostics {
    One(Option<String>),
    Many(Vec<String>),
}

impl Diagnostics {
    fn as_slice(&self) -> &[String] {
        match self {
            Self::One(code) => code.as_slice(),
            Self::Many(codes) => codes,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum Point {
    Readback,
    Install,
    Fallback,
    Clean,
    Retry,
    Retain,
    DropRetry,
    DropRetain,
    DirectoryRename,
    DirectoryLink,
    DirectoryRetry,
}

impl Point {
    fn cleanup(self) -> bool {
        !matches!(self, Self::Readback | Self::Install | Self::Fallback)
    }
}

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
#[allow(clippy::struct_excessive_bools)] // All five input switches are varied independently.
struct Schedule {
    schema: u8,
    point: Point,
    directory_blocked: Option<bool>,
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
    archive_error: Diagnostics,
    diagnostic: Diagnostics,
    cleanup: Option<cleanup::Expected>,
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

struct Settlement {
    worker: ArchiveWorkerResult,
    cleanup: cleanup::Outcome,
    charged: u64,
}

fn arm_pause(
    control: &RunControl,
    case: &Schedule,
    path: &Path,
) -> (
    oneshot::Receiver<u64>,
    std::sync::mpsc::Sender<()>,
    oneshot::Receiver<Settlement>,
) {
    let (entered, ready) = oneshot::channel();
    let (release, wait) = std::sync::mpsc::channel();
    let (done, settled) = oneshot::channel();
    let point = case.point;
    let competitor = case.occupied.then(|| path.to_owned());
    *control.archive_pause.lock().unwrap() = Some(ArchivePause(Box::new(move |archive| {
        let budget = archive.test_budget();
        let pending = Arc::clone(&budget);
        let pause = move || {
            entered.send(pending.external_staged_for_test()).unwrap();
            wait.recv_timeout(Duration::from_secs(10))
                .map_err(std::io::Error::other)
        };
        let guard = match point {
            Point::Readback => crate::io_faults::arm_action("report.archive.readback", 0, pause),
            Point::Install => crate::io_faults::arm_action("report.archive.install", 0, pause),
            Point::Fallback => {
                crate::io_faults::arm_action("report.archive.rename", 0, move || {
                    pause()?;
                    cleanup::unsupported()
                })
            }
            _ => cleanup::arm(point, competitor, pause),
        };
        Box::new(move |receipt| {
            assert!(guard.triggered());
            let worker = match &receipt.save {
                Ok(()) => ArchiveWorkerResult::Saved,
                Err(error) if error.is_timeout() => ArchiveWorkerResult::Timeout,
                Err(_) => ArchiveWorkerResult::Refused,
            };
            let _ = done.send(Settlement {
                worker,
                cleanup: cleanup::Outcome::observed(&receipt.cleanup),
                charged: budget.external_staged_for_test(),
            });
        })
    })));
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
    assert_eq!(
        archive.failure,
        expected
            .archive_exit
            .map(ArchiveFailure::from_expected_exit),
        "{case:?}"
    );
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

fn check_pause(
    case: &Schedule,
    path: &Path,
    stage: &Path,
    bytes: &[u8],
    charged: u64,
) -> Option<u64> {
    let expected = &case.expected;
    assert_eq!(case.point.cleanup(), expected.cleanup.is_some());
    let cleanup = expected.cleanup.as_ref();
    let directory = cleanup.and_then(|c| c.directory.as_ref());
    assert_eq!(case.directory_blocked.is_some(), directory.is_some());
    if let Some(dir) = directory {
        let blocked = case.directory_blocked.unwrap();
        assert_eq!(
            stage.join("report.zst").try_exists().unwrap(),
            dir.named_at_pause
        );
        assert!(!cleanup.unwrap().charged_at_pause);
        assert_eq!(charged, 0);
        check_file(path, expected.published, case.occupied, bytes);
        cleanup::check_links(path, stage, expected.published, dir.named_at_pause);
        cleanup::prepare_directory(stage, blocked);
        return None;
    }
    assert_eq!(
        crate::test_report::read_saved(stage.join("report.zst")),
        bytes
    );
    let size = stage.join("report.zst").metadata().unwrap().len();
    assert!(size > 0);
    let before = cleanup.is_none_or(|c| c.charged_at_pause);
    assert_eq!(charged, if before { size } else { 0 }, "{case:?}");
    if case.point.cleanup() {
        check_file(path, expected.published, case.occupied, bytes);
        cleanup::check_links(path, stage, expected.published, true);
    } else {
        assert!(!path.try_exists().unwrap());
    }
    Some(size)
}

fn check_settlement(
    case: &Schedule,
    path: &Path,
    stage: &Path,
    bytes: &[u8],
    size: Option<u64>,
    worker: &Settlement,
) {
    let expected = &case.expected;
    let cleanup = expected.cleanup.as_ref();
    assert_eq!(worker.worker, expected.worker, "{case:?}");
    assert_eq!(
        worker.cleanup != cleanup::Outcome::Ok,
        cleanup.is_some_and(|c| c.failed),
        "{case:?}"
    );
    let named = cleanup.is_some_and(|c| c.named);
    let directory = cleanup.and_then(|c| c.directory.as_ref());
    let retained = directory.map_or(named, |dir| dir.retained);
    assert_eq!(stage.try_exists().unwrap(), retained, "{case:?}");
    assert_eq!(
        stage.join("report.zst").try_exists().unwrap(),
        named,
        "{case:?}"
    );
    if let Some(dir) = directory {
        assert_eq!(worker.cleanup, dir.error, "{case:?}");
        if retained {
            cleanup::check_directory(stage, case.directory_blocked.unwrap());
        }
    }
    let charged = cleanup.is_some_and(|c| c.charged);
    assert_eq!(
        worker.charged,
        if charged { size.unwrap() } else { 0 },
        "{case:?}"
    );
    if named {
        assert_eq!(
            crate::test_report::read_saved(stage.join("report.zst")),
            bytes
        );
    }
    if case.point.cleanup() {
        cleanup::check_links(path, stage, expected.published, named);
    }
    check_file(path, expected.published, case.occupied, bytes);
}

async fn replay(case: Schedule, id: &str) {
    let _permit = DELIVERY_REPLAYS.acquire().await.unwrap();
    assert_eq!(case.schema, 1);
    let project = tempfile::tempdir().unwrap();
    let artifacts = tempfile::tempdir().unwrap();
    let session = Utf8PathBuf::from_path_buf(artifacts.path().join("session.sqlite3")).unwrap();
    let path = artifacts.path().join("report.zst");
    let config = delivery_session_test_config(&project, &session, case.complete);
    let mut control = delivery_test_control(true);
    control.shutdown_grace = Duration::from_secs(15);
    let (ready, release, settled) = arm_pause(&control, &case, &path);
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
    let mut run = Box::pin(observe_archive(run_loop_with_report_control(
        config.clone(),
        out,
        stderr.clone(),
        control,
        Some(path.clone()),
    )));
    let charged = tokio::select! {
        result = &mut run => panic!("{id}: returned before pause: {result:?}"),
        ready = tokio::time::timeout(Duration::from_secs(10), ready) => ready.unwrap().unwrap(),
    };
    let expected = &case.expected;
    let bytes = stdout.snapshot();
    let stage = private_stage(artifacts.path());
    let size = check_pause(&case, &path, &stage, &bytes, charged);
    let prior = check_store(
        &session,
        &bytes,
        case.complete,
        Some(case.complete),
        expected.finished,
        expected.complete,
    );
    assert!(delivery_events(&observed).contains(&"session_finish_requested"));
    if case.occupied && !case.late && !case.point.cleanup() {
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
        case.occupied && (!case.late || case.point.cleanup()),
        &bytes,
    );
    let read = || read_delivery_run(&open_delivery_database(&session), prior.run_id.clone());
    assert_eq!(read(), prior);
    if case.late {
        if let Some(blocked) = case.directory_blocked {
            cleanup::check_directory(&stage, blocked);
        } else {
            assert_eq!(
                crate::test_report::read_saved(stage.join("report.zst")),
                bytes
            );
        }
        if case.occupied && !case.point.cleanup() {
            std::fs::write(&path, COMPETING).unwrap();
        }
        release.send(()).unwrap();
    }
    let worker = tokio::time::timeout(Duration::from_secs(5), settled)
        .await
        .unwrap()
        .unwrap();
    check_settlement(&case, &path, &stage, &bytes, size, &worker);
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
