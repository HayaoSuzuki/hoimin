//! Compare a named archive, the live stream and the durable session.
//! The destination can become occupied only after the run has started.
use super::*;
use std::path::{Path, PathBuf};

mod receipt;

// The archive corpus observes the CLI interrupt override and otherwise
// distinguishes a returned error from a numeric code. Check both fields
// independently in the finalization corpus.
async fn observe_archive(run: impl Future<Output = RunCompletion>) -> Result<i32, String> {
    let completion = run.await;
    if completion.exit_code == 130 {
        return Ok(completion.exit_code);
    }
    let code = completion.exit_code;
    let result = completion.into_result();
    assert_eq!(code, result.as_ref().copied().unwrap_or(2));
    result
}

#[derive(Debug, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum Mode {
    Ready,
    Capacity,
    Cleanup,
    Commit,
    Io,
}

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
#[allow(clippy::struct_excessive_bools)] // Independent inputs to the Lean schedule.
struct Case {
    schema: u8,
    stop: Stop,
    complete: bool,
    occupied: bool,
    mode: Mode,
    point: String,
    fail: bool,
    hold: bool,
    expected: ArchivePrediction,
}

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct ArchivePrediction {
    events: Vec<String>,
    published: bool,
    phase: Option<String>,
    expiry: Option<String>,
    exit_code: Option<i32>,
    frame: String,
    final_frame: String,
    summary_code: i32,
    report_complete: Option<bool>,
    finished: bool,
    complete: bool,
    resume: ResumeDeliveryExpectation,
}

// ArchiveTee uses buffered writes. Force legal short writes at the tag
// and newline so both sides of the tee receive the same accepted prefix.
struct Segmented(Stdout);

impl Write for Segmented {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let marker = br#""kind":"run_finished""#;
        let end = if self.0.inner.progress == FinalRecordProgress::Pending {
            bytes
                .windows(marker.len())
                .position(|part| part == marker)
                .map_or(bytes.len(), |start| start + marker.len())
        } else if bytes.len() > 1 && bytes.ends_with(b"\n") {
            bytes.len() - 1
        } else {
            bytes.len()
        };
        self.0.write(&bytes[..end])
    }

    fn flush(&mut self) -> io::Result<()> {
        self.0.flush()
    }
}

struct Diagnostics(Stderr, CollectingWriter);

impl Write for Diagnostics {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.1.write(bytes)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.0.flush()
    }
}

const COMPETING: &[u8] = b"another report";

fn private_stage(parent: &Path) -> PathBuf {
    let mut entries = std::fs::read_dir(parent)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| {
            path.file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with(".hoimin-report-")
        });
    let stage = entries
        .next()
        .expect("private stage exists during final delivery");
    assert!(stage.is_dir());
    assert!(entries.next().is_none());
    stage
}

fn check_destination(path: &Path, case: &Case, live: &[u8]) {
    if case.occupied {
        assert!(!case.expected.published);
        assert_eq!(std::fs::read(path).unwrap(), COMPETING);
    } else if case.expected.published {
        assert_eq!(crate::test_report::read_saved(path), live);
        crate::progress::read_report(path)
            .expect("published archive must pass the progress reader");
    } else {
        assert!(!path.try_exists().unwrap(), "{case:?}");
    }
}

fn check_result(case: &Case, result: &Result<i32, String>, stderr: &[u8], run_id: &str) {
    let expected = &case.expected;
    assert_eq!(
        result.as_ref().ok().copied(),
        expected.exit_code,
        "{case:?}: {result:?}, stderr={}",
        String::from_utf8_lossy(stderr)
    );
    if let Err(error) = result {
        if let Some(cause) = &expected.expiry {
            assert!(
                error.contains(&format!("{cause}: shutdown grace expired")),
                "{case:?}: {error}"
            );
            assert!(error.contains("workspace.cleanup.deferred:"), "{error}");
        } else {
            let stage = match case.mode {
                Mode::Capacity => "capacity",
                Mode::Cleanup => "cleanup",
                Mode::Io => &case.point,
                _ => panic!("unexpected CLI error {case:?}: {error}"),
            };
            assert_eq!(errors(error), [stage], "{case:?}: {error}");
        }
    }
    let mut archive_errors = Vec::new();
    for event in complete_delivery_events(stderr) {
        let OutputEvent::Diagnostic(d) = event else {
            panic!("unexpected stderr record {event:?}");
        };
        if d.code.starts_with("report.archive.") {
            assert_eq!(d.run_id, run_id);
            assert_eq!(d.code, "report.archive.save_failed");
            archive_errors.push(d.message);
        }
    }
    if let Some(phase) = &expected.phase {
        assert_eq!(archive_errors.len(), 1, "{case:?}: {archive_errors:?}");
        assert!(
            archive_errors[0].starts_with(&format!("{phase}:")),
            "{case:?}: {archive_errors:?}"
        );
    } else {
        assert!(archive_errors.is_empty(), "{case:?}: {archive_errors:?}");
    }
}

fn check_live(case: &Case, run: &str, bytes: &[u8], expected: &str) {
    let frame = check_frame(
        bytes,
        run,
        case.expected.summary_code,
        case.complete && case.mode != Mode::Capacity,
        DiskCleanupStatus::Clean,
    );
    assert_eq!(frame, expected, "{case:?}");
}

async fn replay_archive(case: Case, id: &str) {
    let _permit = DELIVERY_REPLAYS.acquire().await.unwrap();
    assert_eq!(case.schema, 1);
    let project = tempfile::tempdir().unwrap();
    let artifacts = tempfile::tempdir().unwrap();
    let session = Utf8PathBuf::from_path_buf(artifacts.path().join("session.sqlite3")).unwrap();
    let path = artifacts.path().join("report.jsonl.zst");
    let config = delivery_session_test_config(&project, &session, case.complete);
    let timeout = config.limits.total_timeout.get();
    let mut control = delivery_test_control(case.mode != Mode::Capacity);
    control.shutdown_grace = Duration::from_secs(5);
    if case.mode == Mode::Cleanup {
        control.inject_delivery_cleanup_identity_failure();
    }
    let Barrier {
        capture,
        ready,
        release,
        settled,
    } = barrier(&control, &case.point, case.hold);
    let stdout = CollectingWriter::default();
    let stderr = CollectingWriter::default();
    let (mut out, err) = writers(&case.point, case.fail, &capture, stdout.clone());
    if case.mode == Mode::Commit {
        out.inner.reject_commit = Some(session.clone());
    }
    let mut run = Box::pin(observe_archive(run_loop_with_report_control(
        config.clone(),
        Segmented(out),
        Diagnostics(err, stderr.clone()),
        control,
        Some(path.clone()),
    )));
    tokio::select! {
        result = &mut run => panic!("{id} returned before pause: {result:?}: {}", String::from_utf8_lossy(&stderr.snapshot())),
        ready = tokio::time::timeout(Duration::from_secs(10), ready) => ready.unwrap().unwrap(),
    }
    let stage = private_stage(artifacts.path());
    assert!(stage.join("report.zst").is_file());
    assert!(!path.try_exists().unwrap());
    if case.occupied {
        std::fs::write(&path, COMPETING).unwrap();
    }
    let started = first_started_mutant(&stdout.snapshot());
    let pending = read_delivery_run(&open_delivery_database(&session), started.run_id.clone());
    assert!(!pending.finished && !pending.complete);
    signal(case.stop, case.hold, &capture.observed, timeout, &mut run).await;
    if !case.hold {
        release.send(()).unwrap();
    }
    let result = tokio::time::timeout(Duration::from_secs(5), run)
        .await
        .unwrap();
    let expected = &case.expected;
    check_result(&case, &result, &stderr.snapshot(), &started.run_id);
    assert_eq!(delivery_events(&capture.observed), expected.events, "{id}");
    let bytes = stdout.snapshot();
    check_live(&case, &started.run_id, &bytes, &expected.frame);
    check_destination(&path, &case, &bytes);
    let prior = check_store(
        &session,
        &bytes,
        case.complete,
        expected.report_complete,
        expected.finished,
        expected.complete,
    );
    assert_eq!(pending.outcomes, prior.outcomes, "{id}");
    assert_eq!(stage.try_exists().unwrap(), case.hold, "{id}");
    if case.hold {
        release.send(()).unwrap();
    }
    tokio::time::timeout(Duration::from_secs(5), async {
        settled.await.unwrap();
        // The handler drops stderr before the archive's private stage.
        while stage.try_exists().unwrap() {
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    })
    .await
    .expect("staging directory remained after writer settlement");
    let after = stdout.snapshot();
    assert!(after.starts_with(&bytes));
    check_live(&case, &started.run_id, &after, &expected.final_frame);
    check_destination(&path, &case, &after);
    assert_eq!(
        read_delivery_run(&open_delivery_database(&session), started.run_id),
        prior
    );
    if case.mode == Mode::Commit {
        rusqlite::Connection::open(&session)
            .unwrap()
            .execute_batch("DROP TRIGGER reject_finish; DROP TABLE finish_fault;")
            .unwrap();
    }
    resume_after_final_delivery(config, &session, &prior, id, &expected.resume).await;
}

#[rstest::rstest]
#[case::quiet(Stop::Quiet, 36)]
#[case::cancel(Stop::Cancel, 76)]
#[case::deadline(Stop::Deadline, 76)]
#[case::late_cancel(Stop::LateCancel, 76)]
#[tokio::test(flavor = "current_thread")]
async fn archive_and_session_match_lean(#[case] stop: Stop, #[case] expected: usize) {
    let corpus =
        include_str!("../../../../../../../../formal/HoiminOracle/corpus/worker-archive.jsonl");
    let mut count = 0;
    for (index, line) in corpus.lines().enumerate() {
        let case: Case = serde_json::from_str(line).unwrap();
        if case.stop == stop {
            replay_archive(case, &format!("worker-archive.jsonl:{}", index + 1)).await;
            count += 1;
        }
    }
    assert_eq!(count, expected);
}
