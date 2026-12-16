//! Replay a rejected candidate save through the final JSONL write,
//! session close, and a new CLI invocation on the same database.
use super::*;
use std::io;

mod wait;

// Independent histories each run two CLI sessions with real child
// processes. Limit contention between histories before starting their
// clocks. The schedule and deadlines inside each history stay unchanged.
static DELIVERY_REPLAYS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(2);

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum Record {
    Body,
    Newline,
    Flush,
    Ok,
}

#[derive(Clone, Copy, Debug, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum Flush {
    Ok,
    Stdout,
    Stderr,
    Both,
}

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Trial {
    schema: u8,
    recovery: Case,
    record: Record,
    flush: Flush,
    capacity_ok: bool,
    cleanup_ok: bool,
    commit_ok: bool,
    expected: Expected,
}

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
#[allow(clippy::struct_excessive_bools)] // Independent observations across two CLI runs.
struct Expected {
    frame: String,
    attempts: Vec<String>,
    errors: Vec<String>,
    events: Vec<String>,
    report_complete: Option<bool>,
    exit_code: Option<i32>,
    acknowledged: bool,
    finished: bool,
    complete: bool,
    resumed: bool,
    executes: bool,
}

#[derive(Clone)]
struct Capture {
    actions: Arc<Mutex<Vec<&'static str>>>,
    observed: RunControl,
    gate: Option<Arc<wait::Gate>>,
}

impl Capture {
    // Outer finalization may flush again after reporting the error.
    fn delivering(&self) -> bool {
        let actions = self.actions.lock().unwrap();
        if self.gate.as_ref().is_some_and(|gate| gate.detached) {
            // A detached flush can reach stderr after cleanup is deferred.
            return !actions.is_empty();
        }
        !actions.is_empty()
            && !self
                .observed
                .finalization_events()
                .contains(&"delivery_cleanup_requested_once")
    }

    fn attempt(&self, action: &'static str, fail: bool) -> io::Result<()> {
        self.actions.lock().unwrap().push(action);
        if let Some(gate) = &self.gate {
            gate.pause(action)?;
        }
        if fail {
            return Err(io::Error::other(format!("injected final {action} failure")));
        }
        Ok(())
    }
}

struct Stdout {
    inner: FinalRecordWriter,
    record: Record,
    flush: Flush,
    capture: Capture,
}

impl Write for Stdout {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let pending = self.inner.progress == FinalRecordProgress::Pending;
        if self.inner.progress == FinalRecordProgress::Started {
            // Leave the kind tag visible, then reject the next body chunk.
            if self.record == Record::Body {
                return Err(io::Error::other("injected final body failure"));
            }
            if bytes == b"\n" {
                self.capture
                    .attempt("newline", self.record == Record::Newline)?;
            }
        }
        let n = self.inner.write(bytes)?;
        if pending && self.inner.progress == FinalRecordProgress::Started {
            self.capture.attempt("body", false)?;
        }
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        let record = self.inner.progress == FinalRecordProgress::Started
            && self.inner.record.ends_with(b"\n");
        self.inner.flush()?;
        if record {
            self.capture
                .attempt("record_flush", self.record == Record::Flush)?;
        } else if self.capture.delivering() {
            self.capture
                .attempt("stdout", matches!(self.flush, Flush::Stdout | Flush::Both))?;
        }
        Ok(())
    }
}

struct Stderr {
    flush: Flush,
    capture: Capture,
}

impl Drop for Stderr {
    fn drop(&mut self) {
        if let Some(gate) = &self.capture.gate {
            gate.finished();
        }
    }
}

impl Write for Stderr {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        if self.capture.delivering() {
            self.capture
                .attempt("stderr", matches!(self.flush, Flush::Stderr | Flush::Both))?;
        }
        Ok(())
    }
}

fn errors(error: &str) -> Vec<&'static str> {
    let markers = [
        ("deferred", "workspace.cleanup.deferred:"),
        ("capacity", "injected final capacity query failure"),
        ("body", "injected final body failure"),
        ("newline", "injected final newline failure"),
        ("record_flush", "injected final record_flush failure"),
        ("stdout", "injected final stdout failure"),
        ("stderr", "injected final stderr failure"),
        ("cleanup", "workspace.cleanup.failed:"),
    ];
    let mut found = markers
        .into_iter()
        .flat_map(|(name, marker)| {
            error
                .match_indices(marker)
                .map(move |(index, _)| (index, name))
        })
        .collect::<Vec<_>>();
    found.sort_unstable();
    found.into_iter().map(|(_, name)| name).collect()
}

fn check_frame(
    bytes: &[u8],
    run_id: &str,
    code: i32,
    complete: bool,
    execution: DiskCleanupStatus,
) -> &'static str {
    let last = bytes.split_inclusive(|b| *b == b'\n').next_back().unwrap();
    match serde_json::from_slice::<OutputEvent>(last) {
        Ok(OutputEvent::RunFinished(summary)) => {
            assert_eq!(summary.run_id, run_id);
            assert_eq!(
                summary.exit_code,
                code,
                "{}",
                String::from_utf8_lossy(bytes)
            );
            assert_eq!(summary.complete, complete);
            let cleanup = summary
                .disk
                .cleanup
                .iter()
                .find(|c| c.root_id == "execution")
                .unwrap();
            assert_eq!(cleanup.status, execution);
            if last.ends_with(b"\n") {
                "line"
            } else {
                "document"
            }
        }
        Err(error) if error.is_eof() => {
            assert!(!last.ends_with(b"\n"));
            assert!(
                std::str::from_utf8(last)
                    .unwrap()
                    .contains(r#""kind":"run_finished""#)
            );
            "fragment"
        }
        other => panic!("unexpected last record {other:?}"),
    }
}

fn check_report(bytes: &[u8], trial: &Trial) -> hoimin_core::MutantStarted {
    let started = first_started_mutant(bytes);
    let reported = read_reported_mutant(bytes, &started.run_id, &started.mutant_id).unwrap();
    assert_eq!(
        reported.outcome.status(),
        hoimin_core::MutationStatus::Survived
    );
    let frame = check_frame(
        bytes,
        &started.run_id,
        trial.recovery.steps.last().unwrap().2,
        false,
        trial.recovery.cleanup,
    );
    assert_eq!(frame, trial.expected.frame, "{trial:?}");
    let mut summaries = complete_delivery_events(bytes).filter_map(|event| match event {
        OutputEvent::RunFinished(summary) => Some(summary.complete),
        _ => None,
    });
    assert_eq!(summaries.next(), trial.expected.report_complete);
    assert_eq!(summaries.next(), None);
    started
}

fn check_session(session: &Utf8Path, started: &hoimin_core::MutantStarted, trial: &Trial) {
    let db = open_delivery_database(session);
    let prior = read_delivery_run(&db, started.run_id.clone());
    assert!(prior.outcomes.is_empty());
    assert_eq!(prior.finished, trial.expected.finished);
    assert_eq!(prior.complete, trial.expected.complete);
    if !trial.commit_ok {
        let rows: i64 = db
            .query_row("SELECT count(*) FROM finish_fault", [], |row| row.get(0))
            .unwrap();
        assert_eq!(rows, 0, "failed finish must roll back the insert");
        // Close the reader before removing the fixture schema so the
        // last writer can checkpoint the WAL before resume preflight.
        drop(db);
        rusqlite::Connection::open(session)
            .unwrap()
            .execute_batch("DROP TRIGGER reject_finish; DROP TABLE finish_fault;")
            .unwrap();
    }
}

async fn check_resume(
    config: RunConfig<hoimin_core::EnvironmentRequest>,
    session: &Utf8Path,
    started: &hoimin_core::MutantStarted,
    expected: &Expected,
) {
    let stdout = CollectingWriter::default();
    let stderr = CollectingWriter::default();
    let control = delivery_test_control(true);
    let exit = run_loop_with_control(
        persist_resume_config(config, session, 100),
        stdout.clone(),
        stderr.clone(),
        control.clone(),
    )
    .await;
    let bytes = stdout.snapshot();
    assert_eq!(
        exit,
        Ok(0),
        "{expected:?}: resume finalization {:?}: {}",
        control.finalization_events(),
        String::from_utf8_lossy(&stderr.snapshot())
    );
    let Some(OutputEvent::RunStarted(header)) = complete_delivery_events(&bytes).next() else {
        panic!("expected a resume header");
    };
    assert_eq!(header.resume, Some(hoimin_core::ResumeOutcome::Resumed));
    assert_eq!(header.run_id == started.run_id, expected.resumed);
    let resumed = read_reported_mutant(&bytes, &header.run_id, &started.mutant_id).unwrap();
    assert_eq!(
        matches!(
            resumed.outcome,
            hoimin_core::MutationOutcome::Executed { .. }
        ),
        expected.executes
    );
    let db = open_delivery_database(session);
    let saved = read_persisted_mutant(&db, &header.run_id, &started.mutant_id);
    saved.assert_report(&resumed, &started.mutant_id);
    let run = read_delivery_run(&db, header.run_id);
    assert!(run.finished && run.complete);
}

async fn replay_trial(trial: Trial) {
    let _permit = DELIVERY_REPLAYS.acquire().await.unwrap();
    assert_eq!((trial.schema, trial.recovery.schema), (1, 2));
    assert_eq!(trial.recovery.site, Site::Persist);
    let project = tempfile::tempdir().unwrap();
    let artifacts = tempfile::tempdir().unwrap();
    let session = Utf8PathBuf::from_path_buf(artifacts.path().join("session.sqlite3")).unwrap();
    let config = delivery_session_test_config(&project, &session, false);
    let (control, probe) = prepare_control(&trial.recovery, &project);
    if !trial.capacity_ok {
        control.override_end_available(Err("injected final capacity query failure".to_owned()));
    }
    if !trial.cleanup_ok {
        control.inject_delivery_cleanup_identity_failure();
    }
    let capture = Capture {
        actions: Arc::default(),
        observed: control.clone(),
        gate: None,
    };
    let stdout = CollectingWriter::default();
    let writer = Stdout {
        inner: FinalRecordWriter {
            fail_write: false,
            fail_flush: false,
            record: Vec::new(),
            progress: FinalRecordProgress::Pending,
            captured: stdout.clone(),
            reject_commit: (!trial.commit_ok).then(|| session.clone()),
        },
        record: trial.record,
        flush: trial.flush,
        capture: capture.clone(),
    };
    let stderr = Stderr {
        flush: trial.flush,
        capture: capture.clone(),
    };
    let result = run_serial(
        &trial.recovery,
        config.clone(),
        control,
        &probe,
        &project,
        writer,
        stderr,
    )
    .await;
    check_steps(&probe, &trial.recovery, &result);
    let expected = &trial.expected;
    assert_eq!(
        *capture.actions.lock().unwrap(),
        expected.attempts,
        "{trial:?}: {result:?}"
    );
    let events = delivery_events(&capture.observed);
    assert_eq!(events, expected.events, "{trial:?}: {result:?}");
    assert_eq!(
        events.contains(&"output_acknowledged"),
        expected.acknowledged
    );
    assert_eq!(
        result.is_ok(),
        expected.errors.is_empty(),
        "{trial:?}: {result:?}"
    );
    if let Err(error) = &result {
        assert_eq!(errors(error), expected.errors, "{trial:?}: {error}");
    }
    assert_eq!(result.ok(), expected.exit_code);
    let roots = capture.observed.managed_root_paths();
    assert_eq!(roots.len(), 2);
    assert_eq!(
        roots[0].exists(),
        trial.recovery.cleanup != DiskCleanupStatus::Clean
    );
    assert_eq!(roots[1].exists(), !trial.cleanup_ok);
    if !trial.cleanup_ok {
        assert!(
            capture
                .observed
                .delivery_cleanup_sentinel()
                .unwrap()
                .exists()
        );
    }
    let started = check_report(&stdout.snapshot(), &trial);
    check_session(&session, &started, &trial);
    check_resume(config, &session, &started, expected).await;
}

#[rstest::rstest]
#[case::body(Record::Body, (96, 496, 192))]
#[case::newline(Record::Newline, (96, 496, 192))]
#[case::record_flush(Record::Flush, (96, 496, 192))]
#[case::accepted(Record::Ok, (100, 532, 184))]
#[tokio::test(flavor = "current_thread")]
async fn final_write_matches_lean(#[case] record: Record, #[case] totals: (usize, usize, usize)) {
    let corpus =
        include_str!("../../../../../../formal/HoiminOracle/corpus/worker-final-write.jsonl");
    let mut coverage = (0, 0, 0);
    for line in corpus.lines() {
        let trial: Trial = serde_json::from_str(line).unwrap();
        if trial.record != record {
            continue;
        }
        coverage.0 += 1;
        coverage.1 += trial.recovery.steps.len() - trial.recovery.withheld;
        coverage.2 += trial.recovery.withheld;
        replay_trial(trial).await;
    }
    assert_eq!(coverage, totals);
}
