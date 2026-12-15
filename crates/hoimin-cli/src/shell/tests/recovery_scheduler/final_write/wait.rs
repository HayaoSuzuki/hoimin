//! Hold an actual final record or flush operation across the CLI wait.
//! The test observes both the return to the caller and the point at which
//! the blocking operation gives up the writer.
use super::*;
use tokio::sync::oneshot;

mod archive;

pub(super) struct Gate {
    point: String,
    pub(super) detached: bool,
    entered: Mutex<Option<oneshot::Sender<()>>>,
    release: Mutex<std::sync::mpsc::Receiver<()>>,
    done: Mutex<Option<oneshot::Sender<()>>>,
}

impl Gate {
    pub(super) fn pause(&self, action: &str) -> io::Result<()> {
        if action == self.point
            && let Some(tx) = self.entered.lock().unwrap().take()
        {
            tx.send(()).unwrap();
            self.release
                .lock()
                .unwrap()
                .recv_timeout(Duration::from_secs(10))
                .map_err(io::Error::other)?;
        }
        Ok(())
    }

    pub(super) fn finished(&self) {
        if let Some(done) = self.done.lock().unwrap().take() {
            let _ = done.send(());
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum Stop {
    Quiet,
    Cancel,
    Deadline,
    LateCancel,
}

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Wait {
    schema: u8,
    stop: Stop,
    hold: bool,
    point: String,
    fail: bool,
    complete: bool,
    expected: Prediction,
}

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
#[allow(clippy::struct_excessive_bools)] // Raw owner and SQLite observations from Lean.
struct Prediction {
    owner_at_return: bool,
    owner_after_settlement: bool,
    entered: Vec<String>,
    paused: String,
    at_return: Vec<String>,
    frame: String,
    settled: Vec<String>,
    final_frame: String,
    events: Vec<String>,
    expiry: Option<String>,
    exit_code: Option<i32>,
    report_complete: Option<bool>,
    finished: bool,
    complete: bool,
    resume: ResumeDeliveryExpectation,
}

fn writers(
    point: &str,
    fail: bool,
    capture: &Capture,
    stdout: CollectingWriter,
) -> (Stdout, Stderr) {
    let (record, flush) = match (fail, point) {
        (false, _) => (Record::Ok, Flush::Ok),
        (true, "body") => (Record::Body, Flush::Ok),
        (true, "newline") => (Record::Newline, Flush::Ok),
        (true, "record_flush") => (Record::Flush, Flush::Ok),
        (true, "stdout") => (Record::Ok, Flush::Stdout),
        (true, "stderr") => (Record::Ok, Flush::Stderr),
        _ => panic!("unknown wait point"),
    };
    (
        Stdout {
            inner: FinalRecordWriter {
                fail_write: false,
                fail_flush: false,
                record: Vec::new(),
                progress: FinalRecordProgress::Pending,
                captured: stdout,
                reject_commit: None,
            },
            record,
            flush,
            capture: capture.clone(),
        },
        Stderr {
            flush,
            capture: capture.clone(),
        },
    )
}

async fn signal(
    stop: Stop,
    hold: bool,
    observed: &RunControl,
    timeout: Duration,
    run: &mut (impl Future<Output = Result<i32, String>> + Unpin),
) {
    // Do not poll the CLI between passing the deadline and cancelling.
    if matches!(stop, Stop::Deadline | Stop::LateCancel) {
        advance_test_clock(timeout + Duration::from_secs(1)).await;
    }
    let event = match stop {
        Stop::Quiet => return,
        Stop::Deadline => "final_report_deadline_observed",
        Stop::Cancel | Stop::LateCancel => {
            observed.cancel();
            "final_report_cancel_observed"
        }
    };
    tokio::select! {
        result = run => panic!("{stop:?} returned before {event}: {result:?}"),
        () = coverage_tests::wait_for_finalization_event(observed, event) => {}
    }
    if hold {
        advance_test_clock(observed.shutdown_grace).await;
    }
}

fn snapshot(
    capture: &Capture,
    stdout: &CollectingWriter,
    case: &Wait,
    actions: &[String],
    expected_frame: &str,
    owner: bool,
) -> Vec<u8> {
    let bytes = stdout.snapshot();
    let started = first_started_mutant(&bytes);
    let frame = check_frame(
        &bytes,
        &started.run_id,
        if case.complete { 0 } else { 4 },
        case.complete,
        DiskCleanupStatus::Clean,
    );
    assert_eq!(frame, expected_frame, "{case:?}");
    assert_eq!(*capture.actions.lock().unwrap(), actions, "{case:?}");
    let observed = &capture.observed;
    let roots = observed.managed_root_paths();
    assert_eq!(roots.len(), 2);
    assert!(!roots[0].exists());
    assert_eq!(
        observed.delivery_child.lock().unwrap().upgrade().is_some(),
        owner,
        "{case:?}"
    );
    assert_eq!(roots[1].exists(), owner || case.hold, "{case:?}");
    bytes
}

fn check_return(result: &Result<i32, String>, observed: &RunControl, case: &Wait) {
    let expected = &case.expected;
    assert_eq!(
        result.as_ref().ok().copied(),
        expected.exit_code,
        "{case:?}: {result:?}"
    );
    if let Err(error) = result {
        if let Some(cause) = &expected.expiry {
            assert!(
                error.contains(&format!("{cause}: shutdown grace expired")),
                "{case:?}: {error}"
            );
            assert!(
                error.contains("workspace.cleanup.deferred:"),
                "{case:?}: {error}"
            );
            assert!(
                errors(error).iter().all(|stage| *stage == "deferred"),
                "{error}"
            );
        } else {
            assert_eq!(errors(error), [case.point.as_str()], "{case:?}: {error}");
        }
    }
    assert_eq!(delivery_events(observed), expected.events, "{case:?}");
}

fn check_store(
    session: &Utf8Path,
    bytes: &[u8],
    all_done: bool,
    report_complete: Option<bool>,
    finished: bool,
    stored_complete: bool,
) -> StoredDeliveryRun {
    let started = first_started_mutant(bytes);
    let saved = read_delivery_run(&open_delivery_database(session), started.run_id.clone());
    let mut reported = BTreeMap::new();
    let mut complete = None;
    for event in complete_delivery_events(bytes) {
        match event {
            OutputEvent::MutantFinished(value) => {
                assert_eq!(value.run_id, started.run_id);
                assert!(reported.insert(value.candidate.id, value.outcome).is_none());
            }
            OutputEvent::RunFinished(summary) => {
                assert_eq!(summary.run_id, started.run_id);
                assert!(complete.replace(summary.complete).is_none());
            }
            _ => {}
        }
    }
    assert_eq!(complete, report_complete);
    let announced = reported.len();
    reported.retain(|_, outcome| !matches!(outcome, hoimin_core::MutationOutcome::NotRun));
    assert_eq!(reported.len() == announced, all_done);
    assert!(!reported.is_empty());
    assert_eq!(saved.outcomes, reported);
    assert_eq!(saved.finished, finished);
    assert_eq!(saved.complete, stored_complete);
    saved
}

struct Barrier {
    capture: Capture,
    ready: oneshot::Receiver<()>,
    release: std::sync::mpsc::Sender<()>,
    settled: oneshot::Receiver<()>,
}

fn barrier(control: &RunControl, point: &str, hold: bool) -> Barrier {
    let (entered, ready) = oneshot::channel();
    let (release, wait) = std::sync::mpsc::channel();
    let (done, settled) = oneshot::channel();
    let capture = Capture {
        observed: control.clone(),
        actions: Arc::default(),
        gate: Some(Arc::new(Gate {
            point: point.to_owned(),
            detached: hold,
            entered: Mutex::new(Some(entered)),
            release: Mutex::new(wait),
            done: Mutex::new(Some(done)),
        })),
    };
    Barrier {
        capture,
        ready,
        release,
        settled,
    }
}

async fn replay_wait(case: Wait, id: &str) {
    let _permit = DELIVERY_REPLAYS.acquire().await.unwrap();
    assert_eq!(case.schema, 1);
    let project = tempfile::tempdir().unwrap();
    let artifacts = tempfile::tempdir().unwrap();
    let session = Utf8PathBuf::from_path_buf(artifacts.path().join("session.sqlite3")).unwrap();
    let config = delivery_session_test_config(&project, &session, case.complete);
    let timeout = config.limits.total_timeout.get();
    let mut control = delivery_test_control(true);
    control.shutdown_grace = Duration::from_secs(5);
    let Barrier {
        capture,
        ready,
        release,
        settled,
    } = barrier(&control, &case.point, case.hold);
    let stdout = CollectingWriter::default();
    let (out, err) = writers(&case.point, case.fail, &capture, stdout.clone());
    let mut run = Box::pin(run_loop_with_control(config.clone(), out, err, control));
    tokio::select! {
        result = &mut run => panic!("{case:?} returned before the pause: {result:?}"),
        ready = tokio::time::timeout(Duration::from_secs(10), ready) => ready.unwrap().unwrap(),
    }
    let expected = &case.expected;
    let before = snapshot(
        &capture,
        &stdout,
        &case,
        &expected.entered,
        &expected.paused,
        true,
    );
    let started = first_started_mutant(&before);
    let pending = read_delivery_run(&open_delivery_database(&session), started.run_id);
    assert!(!pending.finished && !pending.complete);
    signal(case.stop, case.hold, &capture.observed, timeout, &mut run).await;
    if !case.hold {
        release.send(()).unwrap();
    }
    let result = tokio::time::timeout(Duration::from_secs(5), run)
        .await
        .unwrap();
    check_return(&result, &capture.observed, &case);
    let bytes = snapshot(
        &capture,
        &stdout,
        &case,
        &expected.at_return,
        &expected.frame,
        expected.owner_at_return,
    );
    let prior = check_store(
        &session,
        &bytes,
        case.complete,
        expected.report_complete,
        expected.finished,
        expected.complete,
    );
    assert_eq!(pending.outcomes, prior.outcomes);
    if case.hold {
        release.send(()).unwrap();
    }
    tokio::time::timeout(Duration::from_secs(5), settled)
        .await
        .unwrap()
        .unwrap();
    let after = snapshot(
        &capture,
        &stdout,
        &case,
        &expected.settled,
        &expected.final_frame,
        expected.owner_after_settlement,
    );
    assert!(after.starts_with(&bytes));
    assert_eq!(delivery_events(&capture.observed), expected.events);
    assert_eq!(
        read_delivery_run(&open_delivery_database(&session), prior.run_id.clone()),
        prior
    );
    resume_after_final_delivery(config, &session, &prior, id, &expected.resume).await;
}

#[rstest::rstest]
#[case::quiet(Stop::Quiet, 20)]
#[case::cancel(Stop::Cancel, 40)]
#[case::deadline(Stop::Deadline, 40)]
#[case::late_cancel(Stop::LateCancel, 40)]
#[tokio::test(flavor = "current_thread")]
async fn final_delivery_wait_matches_lean(#[case] stop: Stop, #[case] expected: usize) {
    let corpus =
        include_str!("../../../../../../../formal/HoiminOracle/corpus/worker-delivery-wait.jsonl");
    let mut count = 0;
    for (index, line) in corpus.lines().enumerate() {
        let case: Wait = serde_json::from_str(line).unwrap();
        if case.stop == stop {
            replay_wait(case, &format!("worker-delivery-wait.jsonl:{}", index + 1)).await;
            count += 1;
        }
    }
    assert_eq!(count, expected);
}
