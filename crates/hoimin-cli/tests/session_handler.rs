#![cfg_attr(coverage_nightly, feature(coverage_attribute))]
#[path = "session_handler/resume_selection_oracle.rs"]
mod resume_selection_oracle;
#[path = "session_handler/stored_result_oracle.rs"]
mod stored_result_oracle;

use std::collections::HashSet;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::thread;
use std::time::Duration;
use std::time::Instant;

use hoimin_cli::session::SessionHandler;
use hoimin_core::{
    BeginSession, ByteSpan, CommandArg, EffectFailed, EffectFailure, EffectId, FingerprintInput,
    FingerprintInputFile, FinishSession, LineRange, LoadSession, LookupStoredResult, MutantResult,
    MutationCandidate, MutationProfile, MutationStatus, OutputSpoolRef, PersistResult,
    ProcessTermination, RawRunLimits, ResourceMode, ResultPersisted, ResumeDecision,
    ReusedMutationStatus, RunFingerprint, SessionFinished, SessionLoadOutcome, SessionLoaded,
    SessionResumeRef, SessionStarted, SourceHash, StoredResult, StoredResultLoaded, TargetSlice,
    resume_policy,
};
use rusqlite::types::Value;
use rusqlite::{Connection, OpenFlags};

fn resumed_run(loaded: SessionLoaded) -> SessionResumeRef {
    match loaded.outcome {
        SessionLoadOutcome::Resumed(reference) => reference,
        SessionLoadOutcome::Fresh(reason) => panic!("expected resumed run, got {reason:?}"),
    }
}

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
enum ContendedOperation {
    Begin,
    Persist,
    Lookup,
    Finish,
    Load,
}

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
enum HeldLock {
    BeginImmediate,
    ReadTransaction,
}

const CELLS: [(HeldLock, ContendedOperation); 10] = [
    (HeldLock::BeginImmediate, ContendedOperation::Begin),
    (HeldLock::BeginImmediate, ContendedOperation::Persist),
    (HeldLock::BeginImmediate, ContendedOperation::Lookup),
    (HeldLock::BeginImmediate, ContendedOperation::Finish),
    (HeldLock::BeginImmediate, ContendedOperation::Load),
    (HeldLock::ReadTransaction, ContendedOperation::Begin),
    (HeldLock::ReadTransaction, ContendedOperation::Persist),
    (HeldLock::ReadTransaction, ContendedOperation::Lookup),
    (HeldLock::ReadTransaction, ContendedOperation::Finish),
    (HeldLock::ReadTransaction, ContendedOperation::Load),
];

struct GoldenSessionRows {
    symbol: &'static str,
    output_token: &'static str,
    output_retained: i64,
    output_observed: i64,
    diagnostic_level: &'static str,
    diagnostic_code: &'static str,
    diagnostic_message: &'static str,
    termination: Option<(&'static str, i64)>,
}

fn all_optional_session_rows(schema_version: i64) -> GoldenSessionRows {
    GoldenSessionRows {
        symbol: "calculate",
        output_token: "spool",
        output_retained: 3,
        output_observed: 8,
        diagnostic_level: "warning",
        diagnostic_code: "fixture.warning",
        diagnostic_message: "fixture diagnostic",
        termination: (schema_version >= 3).then_some(("exit", 7)),
    }
}

#[rstest::rstest]
#[case::schema_one(1)]
#[case::schema_two(2)]
#[case::schema_three(3)]
#[case::schema_four(4)]
fn golden_session_schema_eras_reject_old_without_semantic_loss(#[case] version: i64) {
    let root = repo_root().join("crates/hoimin-cli/tests/golden/sessions");

    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("session.sqlite3");
    std::fs::copy(root.join(format!("schema-v{version}.sqlite3")), &path).unwrap();
    let before = Connection::open(&path).unwrap();
    assert_golden_session_rows(&before, version);
    let original_schema = schema_sql(&before);
    let original_rows = logical_rows(&before);
    drop(before);
    let Err(error) = SessionHandler::open(&path) else {
        panic!("old session schema {version} was accepted");
    };

    assert!(error.to_string().contains("unsupported"));
    assert!(error.to_string().contains("new session"));
    let after = Connection::open(&path).unwrap();
    assert_eq!(user_version(&after), version);
    assert_eq!(schema_sql(&after), original_schema);
    assert_eq!(logical_rows(&after), original_rows);
}

#[test]
fn golden_schema_five_loads_the_stored_mutant_after_resume() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("session.sqlite3");
    std::fs::copy(
        repo_root()
            .join("crates/hoimin-cli/tests/golden/sessions/schema-v5-required-budget.sqlite3"),
        &path,
    )
    .unwrap();
    let mut handler = SessionHandler::open(&path).unwrap();
    let resumed = handler
        .load(&LoadSession {
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
            id: EffectId(89),
            fingerprint: RunFingerprint::from_bytes([1; 32]),
        })
        .unwrap();
    let loaded = handler
        .lookup(&lookup_request(90, "golden-run", "golden-mutant"))
        .unwrap();

    assert_eq!(resumed_run(resumed).run_id, "golden-run");
    assert_eq!(
        loaded.result,
        Some(StoredResult {
            mutant_id: "golden-mutant".into(),
            status: MutationStatus::Killed
        })
    );
}

#[test]
#[should_panic(expected = "golden session table cardinalities differ")]
fn golden_session_corpus_rejects_extra_legacy_rows() {
    let source = repo_root().join("crates/hoimin-cli/tests/golden/sessions/schema-v1.sqlite3");
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("session.sqlite3");
    std::fs::copy(source, &path).unwrap();
    let connection = Connection::open(path).unwrap();
    connection
        .execute(
            "INSERT INTO fingerprints(digest,schema_version) VALUES (?1,4)",
            [[2_u8; 32].as_slice()],
        )
        .unwrap();

    assert_golden_session_rows(&connection, 1);
}

#[test]
fn schema_five_storage_matches_regeneration_across_fingerprint_versions() {
    let checked_path = repo_root()
        .join("crates/hoimin-cli/tests/golden/sessions/schema-v5-required-budget.sqlite3");
    let temp = tempfile::tempdir().unwrap();
    let checked_copy = temp.path().join("checked.sqlite3");
    std::fs::copy(&checked_path, &checked_copy).unwrap();
    let regenerated_path = temp.path().join("session.sqlite3");
    let mut handler = SessionHandler::open(&regenerated_path).unwrap();
    handler.begin(begin_request(1, "golden-run")).unwrap();
    handler.persist(&golden_persist_request()).unwrap();
    drop(handler);

    let checked = Connection::open(checked_copy).unwrap();
    let regenerated = Connection::open(regenerated_path).unwrap();

    assert_eq!(user_version(&checked), 5);
    assert_eq!(user_version(&regenerated), 5);
    assert_eq!(schema_sql(&checked), schema_sql(&regenerated));
    let checked_rows = logical_rows(&checked);
    let regenerated_rows = logical_rows(&regenerated);
    assert_eq!(checked_rows[0].1[1], Value::Integer(11));
    assert_eq!(
        regenerated_rows[0].1[1],
        Value::Integer(i64::from(hoimin_core::FINGERPRINT_SCHEMA_VERSION))
    );
    assert_eq!(checked_rows[0].0, regenerated_rows[0].0);
    assert_eq!(checked_rows[0].1[0], regenerated_rows[0].1[0]);
    assert_eq!(checked_rows[1..], regenerated_rows[1..]);
}

fn assert_golden_session_rows(connection: &Connection, original_version: i64) {
    assert_eq!(
        table_counts(connection),
        [
            ("fingerprints".to_owned(), 1),
            ("runs".to_owned(), 1),
            ("candidates".to_owned(), 1),
            ("results".to_owned(), 1),
            ("diagnostics".to_owned(), 1),
        ],
        "golden session table cardinalities differ"
    );
    let run_counts = connection
        .query_row(
            "SELECT count(*),
                    sum(CASE WHEN finished=0 AND complete=0 THEN 1 ELSE 0 END)
             FROM runs",
            [],
            |row| Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?)),
        )
        .unwrap();
    assert_eq!(
        run_counts,
        (1, 1),
        "golden session must contain exactly one incomplete run"
    );
    assert_eq!(
        logical_rows(connection),
        expected_logical_rows(original_version),
        "golden session logical rows differ"
    );
}

fn golden_persist_request() -> PersistResult {
    let rows = all_optional_session_rows(3);
    let mut request = persist_request(2, "golden-run", "golden-mutant");
    request.result.candidate.symbol = Some(rows.symbol.to_owned());
    request.result.outcome = hoimin_core::MutationOutcome::Executed {
        termination: ProcessTermination::Exit(7),
        output_state: hoimin_core::ProcessOutputState::Complete,
        output: OutputSpoolRef {
            token: rows.output_token.into(),
            retained: u64::try_from(rows.output_retained).unwrap(),
            observed: u64::try_from(rows.output_observed).unwrap(),
        },
        elapsed: Duration::from_millis(5),
    };
    let diagnostic = &mut request.result.diagnostics[0];
    rows.diagnostic_level.clone_into(&mut diagnostic.level);
    rows.diagnostic_code.clone_into(&mut diagnostic.code);
    rows.diagnostic_message.clone_into(&mut diagnostic.message);
    request
}

fn user_version(connection: &Connection) -> i64 {
    connection
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .unwrap()
}

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .and_then(std::path::Path::parent)
        .unwrap()
        .to_path_buf()
}

fn schema_sql(connection: &Connection) -> Vec<(String, String, String, String)> {
    connection
        .prepare(
            "SELECT type,name,tbl_name,sql FROM sqlite_master
             WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%'
             ORDER BY type,name",
        )
        .unwrap()
        .query_map([], |row| {
            Ok((
                row.get(0)?,
                row.get(1)?,
                row.get(2)?,
                row.get::<_, String>(3)?
                    .split_whitespace()
                    .collect::<String>()
                    .replace("\"results\"", "results"),
            ))
        })
        .unwrap()
        .collect::<Result<Vec<_>, _>>()
        .unwrap()
}

fn logical_rows(connection: &Connection) -> Vec<(String, Vec<Value>)> {
    let result_query = if user_version(connection) == 5 {
        "SELECT run_id,mutant_id,outcome_json,resource_mode FROM results ORDER BY run_id,mutant_id"
    } else if user_version(connection) >= 3 {
        "SELECT run_id,mutant_id,status,elapsed_secs,elapsed_nanos,resource_mode,output_token,output_retained,output_observed,termination_kind,termination_exit_code FROM results ORDER BY run_id,mutant_id"
    } else {
        "SELECT run_id,mutant_id,status,elapsed_secs,elapsed_nanos,resource_mode,output_token,output_retained,output_observed FROM results ORDER BY run_id,mutant_id"
    };
    let queries = [
        (
            "fingerprints",
            "SELECT hex(digest),schema_version FROM fingerprints ORDER BY digest",
        ),
        (
            "runs",
            "SELECT run_id,hex(fingerprint),finished,complete FROM runs ORDER BY run_id",
        ),
        (
            "candidates",
            "SELECT run_id,mutant_id,sequence,path,span_start,span_length,original,replacement,operator,line,column_number,symbol,file_hash FROM candidates ORDER BY run_id,mutant_id",
        ),
        ("results", result_query),
        (
            "diagnostics",
            "SELECT run_id,mutant_id,level,code,message FROM diagnostics ORDER BY run_id,mutant_id,level,code,message",
        ),
    ];
    let mut result = Vec::new();
    for (table, sql) in queries {
        let mut statement = connection.prepare(sql).unwrap();
        let columns = statement.column_count();
        let rows = statement
            .query_map([], |row| {
                (0..columns)
                    .map(|column| row.get::<_, Value>(column))
                    .collect::<Result<Vec<_>, _>>()
            })
            .unwrap();
        for row in rows {
            let mut row = row.unwrap();
            if table == "results" && row.len() == 9 {
                row.extend([Value::Null, Value::Null]);
            }
            result.push((table.to_owned(), row));
        }
    }
    result
}

fn table_counts(connection: &Connection) -> [(String, i64); 5] {
    [
        "fingerprints",
        "runs",
        "candidates",
        "results",
        "diagnostics",
    ]
    .map(|table| {
        let count = connection
            .query_row(&format!("SELECT count(*) FROM {table}"), [], |row| {
                row.get(0)
            })
            .unwrap();
        (table.to_owned(), count)
    })
}

fn expected_logical_rows(original_version: i64) -> Vec<(String, Vec<Value>)> {
    let rows = all_optional_session_rows(original_version);
    let fingerprint = "01".repeat(32);
    let (termination_kind, termination_code) = rows
        .termination
        .map_or((Value::Null, Value::Null), |(kind, code)| {
            (Value::Text(kind.to_owned()), Value::Integer(code))
        });
    vec![
        (
            "fingerprints".to_owned(),
            vec![
                Value::Text(fingerprint.clone()),
                Value::Integer(if original_version >= 4 {
                    // Historical fixture bytes retain their producing fingerprint schema.
                    11
                } else {
                    4
                }),
            ],
        ),
        (
            "runs".to_owned(),
            vec![
                Value::Text("golden-run".to_owned()),
                Value::Text(fingerprint),
                Value::Integer(0),
                Value::Integer(0),
            ],
        ),
        (
            "candidates".to_owned(),
            vec![
                Value::Text("golden-run".to_owned()),
                Value::Text("golden-mutant".to_owned()),
                Value::Integer(0),
                Value::Text("src/example.py".to_owned()),
                Value::Integer(0),
                Value::Integer(1),
                Value::Text("+".to_owned()),
                Value::Text("-".to_owned()),
                Value::Text("binary".to_owned()),
                Value::Integer(1),
                Value::Integer(0),
                Value::Text(rows.symbol.to_owned()),
                Value::Text("hash".to_owned()),
            ],
        ),
        (
            "results".to_owned(),
            vec![
                Value::Text("golden-run".to_owned()),
                Value::Text("golden-mutant".to_owned()),
                Value::Text("killed".to_owned()),
                Value::Integer(0),
                Value::Integer(5_000_000),
                Value::Text("hard".to_owned()),
                Value::Text(rows.output_token.to_owned()),
                Value::Integer(rows.output_retained),
                Value::Integer(rows.output_observed),
                termination_kind,
                termination_code,
            ],
        ),
        (
            "diagnostics".to_owned(),
            vec![
                Value::Text("golden-run".to_owned()),
                Value::Text("golden-mutant".to_owned()),
                Value::Text(rows.diagnostic_level.to_owned()),
                Value::Text(rows.diagnostic_code.to_owned()),
                Value::Text(rows.diagnostic_message.to_owned()),
            ],
        ),
    ]
}

#[derive(Debug)]
enum ContendedOutcome {
    Begin(Result<SessionStarted, EffectFailed>),
    Persist(Result<ResultPersisted, EffectFailed>),
    Lookup(Result<StoredResultLoaded, EffectFailed>),
    Finish(Result<SessionFinished, EffectFailed>),
    Load(Result<SessionLoaded, EffectFailed>),
}

struct Blocker {
    established: Receiver<Result<(), String>>,
    release: Sender<()>,
    released: Receiver<Result<(), String>>,
    thread: thread::JoinHandle<()>,
}

struct OperationTask {
    dispatched: Receiver<()>,
    outcome: Receiver<ContendedOutcome>,
    thread: thread::JoinHandle<()>,
}

#[rstest::rstest]
#[case::write_lock_begin(0)]
#[case::write_lock_persist(1)]
#[case::write_lock_lookup(2)]
#[case::write_lock_finish(3)]
#[case::write_lock_load(4)]
#[case::read_lock_begin(5)]
#[case::read_lock_persist(6)]
#[case::read_lock_lookup(7)]
#[case::read_lock_finish(8)]
#[case::read_lock_load(9)]
fn session_operations_complete_under_contention_matrix(#[case] index: usize) {
    let cell = CELLS[index];

    let result = run_contention_cell(index, cell);

    assert!(result.is_ok(), "{cell:?}: {}", result.unwrap_err());
}

#[test]
fn contention_matrix_declares_every_cell_once() {
    let unique: HashSet<_> = CELLS.into_iter().collect();

    assert_eq!(CELLS.len(), 10);
    assert_eq!(unique.len(), CELLS.len());
}

fn run_contention_cell(
    index: usize,
    (lock, operation): (HeldLock, ContendedOperation),
) -> Result<(), String> {
    const READY_TIMEOUT: Duration = Duration::from_secs(1);
    const PRE_RELEASE_WINDOW: Duration = Duration::from_millis(250);
    const COMPLETION_TIMEOUT: Duration = Duration::from_secs(6);

    let temp = tempfile::tempdir().map_err(|error| error.to_string())?;
    let path = temp.path().join("sessions.sqlite3");
    let mut handler = SessionHandler::open(&path).map_err(|error| error.to_string())?;
    let seed_id = 100 + index as u64 * 10;
    let operation_id = EffectId(seed_id + 9);
    let run_id = format!("contended-run-{index}");
    let mutant_id = format!("contended-mutant-{index}");

    seed_contention_cell(&mut handler, operation, seed_id, &run_id, &mutant_id)?;

    let blocker = await_blocker_establishment(spawn_blocker(path.clone(), lock))?;

    let OperationTask {
        dispatched: dispatched_rx,
        outcome: outcome_rx,
        thread: operation_thread,
    } = spawn_contended_operation(handler, operation, operation_id, &run_id, &mutant_id);

    let dispatch_started = Instant::now();
    if let Err(error) = dispatched_rx.recv_timeout(READY_TIMEOUT) {
        drop(dispatched_rx);
        let release = blocker.release.send(());
        let released = blocker.released.recv_timeout(READY_TIMEOUT);
        let operation_cleanup = join_finished_thread(operation_thread, "operation");
        let blocker_cleanup = join_finished_thread(blocker.thread, "blocker");
        return Err(format!(
            "operation dispatch signal failed: {error}; \
             release={release:?}; released={released:?}; \
             operation_cleanup={operation_cleanup:?}; blocker_cleanup={blocker_cleanup:?}"
        ));
    }

    let must_still_be_pending = lock == HeldLock::BeginImmediate
        && matches!(
            operation,
            ContendedOperation::Begin | ContendedOperation::Persist | ContendedOperation::Finish
        );
    let mut pre_release_failure = None;
    let mut outcome = match outcome_rx.recv_timeout(PRE_RELEASE_WINDOW) {
        Ok(outcome) if must_still_be_pending => {
            pre_release_failure = Some(format!(
                "operation was not pending before BEGIN IMMEDIATE release: {outcome:?}"
            ));
            Some(outcome)
        }
        Ok(outcome) => Some(outcome),
        Err(RecvTimeoutError::Timeout) => None,
        Err(RecvTimeoutError::Disconnected) => {
            pre_release_failure = Some("operation channel disconnected before release".to_owned());
            None
        }
    };

    let release_elapsed = dispatch_started.elapsed();
    let release_deadline_failure = (release_elapsed > READY_TIMEOUT).then(|| {
        format!("blocker was held {release_elapsed:?} after dispatch, exceeding 1 second")
    });
    let release_failure = blocker
        .release
        .send(())
        .err()
        .map(|error| format!("blocker release signal failed: {error}"));
    let release_observation_failure = match blocker.released.recv_timeout(READY_TIMEOUT) {
        Ok(Ok(())) => None,
        Ok(Err(error)) => Some(error),
        Err(error) => Some(format!("blocker released signal failed: {error}")),
    };

    let mut completion_failure = None;
    if outcome.is_none() {
        let remaining = COMPLETION_TIMEOUT.saturating_sub(dispatch_started.elapsed());
        match outcome_rx.recv_timeout(remaining) {
            Ok(received) => outcome = Some(received),
            Err(error) => {
                completion_failure = Some(format!(
                    "operation did not complete within 6 seconds: {error}"
                ));
                if let Ok(received) = outcome_rx.recv_timeout(READY_TIMEOUT) {
                    outcome = Some(received);
                }
            }
        }
    }

    let operation_join_failure = join_finished_thread(operation_thread, "operation").err();
    let blocker_join_failure = join_finished_thread(blocker.thread, "blocker").err();

    if let Some(error) = pre_release_failure
        .or(release_deadline_failure)
        .or(release_failure)
        .or(release_observation_failure)
        .or(completion_failure)
        .or(operation_join_failure)
        .or(blocker_join_failure)
    {
        return Err(error);
    }
    assert_exact_outcome(
        outcome.expect("outcome was populated above"),
        operation,
        operation_id,
        &run_id,
        &mutant_id,
    )
}

fn await_blocker_establishment(blocker: Blocker) -> Result<Blocker, String> {
    match blocker.established.recv_timeout(Duration::from_secs(1)) {
        Ok(Ok(())) => Ok(blocker),
        Ok(Err(error)) => cleanup_failed_blocker(blocker, error),
        Err(error) => cleanup_failed_blocker(
            blocker,
            format!("blocker establishment signal failed: {error}"),
        ),
    }
}

fn seed_contention_cell(
    handler: &mut SessionHandler,
    operation: ContendedOperation,
    seed_id: u64,
    run_id: &str,
    mutant_id: &str,
) -> Result<(), String> {
    match operation {
        ContendedOperation::Begin => Ok(()),
        ContendedOperation::Persist | ContendedOperation::Finish | ContendedOperation::Load => {
            handler
                .begin(begin_request(seed_id, run_id))
                .map(|_| ())
                .map_err(|error| format!("seed run failed: {error:?}"))
        }
        ContendedOperation::Lookup => {
            handler
                .begin(begin_request(seed_id, run_id))
                .map_err(|error| format!("seed run failed: {error:?}"))?;
            handler
                .persist(&persist_request(seed_id + 1, run_id, mutant_id))
                .map(|_| ())
                .map_err(|error| format!("seed result failed: {error:?}"))
        }
    }
}

fn spawn_contended_operation(
    mut handler: SessionHandler,
    operation: ContendedOperation,
    id: EffectId,
    run_id: &str,
    mutant_id: &str,
) -> OperationTask {
    let (dispatched_tx, dispatched) = mpsc::sync_channel(0);
    let (outcome_tx, outcome) = mpsc::sync_channel(1);
    let run_id = run_id.to_owned();
    let mutant_id = mutant_id.to_owned();
    let thread = thread::spawn(move || {
        if dispatched_tx.send(()).is_err() {
            return;
        }
        let actual = match operation {
            ContendedOperation::Begin => {
                ContendedOutcome::Begin(handler.begin(begin_request(id.0, &run_id)))
            }
            ContendedOperation::Persist => ContendedOutcome::Persist(
                handler.persist(&persist_request(id.0, &run_id, &mutant_id)),
            ),
            ContendedOperation::Lookup => {
                ContendedOutcome::Lookup(handler.lookup(&lookup_request(id.0, &run_id, &mutant_id)))
            }
            ContendedOperation::Finish => {
                ContendedOutcome::Finish(handler.finish(finish_request(id.0, &run_id)))
            }
            ContendedOperation::Load => ContendedOutcome::Load(handler.load(&LoadSession {
                max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
                id,
                fingerprint: RunFingerprint::from_bytes([1; 32]),
            })),
        };
        let _ = outcome_tx.send(actual);
    });
    OperationTask {
        dispatched,
        outcome,
        thread,
    }
}

fn cleanup_failed_blocker<T>(blocker: Blocker, error: String) -> Result<T, String> {
    drop(blocker.release);
    let released = blocker.released.recv_timeout(Duration::from_secs(3));
    match join_finished_thread(blocker.thread, "blocker") {
        Ok(()) => Err(error),
        Err(cleanup) => Err(format!("{error}; {cleanup}; released={released:?}")),
    }
}

fn join_finished_thread(thread: thread::JoinHandle<()>, name: &str) -> Result<(), String> {
    let deadline = Instant::now() + Duration::from_secs(1);
    while !thread.is_finished() && Instant::now() < deadline {
        thread::yield_now();
    }
    if !thread.is_finished() {
        return Err(format!("{name} thread remained live after bounded cleanup"));
    }
    match thread.join() {
        Ok(()) => Ok(()),
        Err(panic) => Err(format!("{name} panicked: {panic:?}")),
    }
}

fn spawn_blocker(path: PathBuf, lock: HeldLock) -> Blocker {
    let (established_tx, established) = mpsc::sync_channel(1);
    let (release, release_rx) = mpsc::channel();
    let (released_tx, released) = mpsc::sync_channel(1);
    let thread = thread::spawn(move || {
        let connection = match Connection::open(path) {
            Ok(connection) => connection,
            Err(error) => {
                let _ = established_tx.send(Err(format!("open blocker failed: {error}")));
                return;
            }
        };
        let begin = match lock {
            HeldLock::BeginImmediate => connection.execute_batch("BEGIN IMMEDIATE"),
            HeldLock::ReadTransaction => {
                connection.execute_batch("BEGIN; SELECT count(*) FROM runs;")
            }
        };
        if let Err(error) = begin {
            let _ = established_tx.send(Err(format!("establish {lock:?} failed: {error}")));
            return;
        }
        if established_tx.send(Ok(())).is_err() {
            let _ = connection.execute_batch("ROLLBACK");
            return;
        }

        let release_result = match release_rx.recv_timeout(Duration::from_secs(2)) {
            Ok(()) => connection
                .execute_batch("ROLLBACK")
                .map_err(|error| format!("release {lock:?} failed: {error}")),
            Err(error) => {
                let rollback = connection.execute_batch("ROLLBACK");
                Err(format!(
                    "release signal for {lock:?} failed: {error}; rollback={rollback:?}"
                ))
            }
        };
        let _ = released_tx.send(release_result);
    });

    Blocker {
        established,
        release,
        released,
        thread,
    }
}

fn assert_exact_outcome(
    actual: ContendedOutcome,
    operation: ContendedOperation,
    id: EffectId,
    run_id: &str,
    mutant_id: &str,
) -> Result<(), String> {
    let expected_mismatch = match (operation, actual) {
        (ContendedOperation::Begin, ContendedOutcome::Begin(Ok(actual))) => {
            let expected = SessionStarted {
                id,
                run_id: run_id.to_owned(),
            };
            (actual != expected).then(|| format!("expected {expected:?}, got {actual:?}"))
        }
        (ContendedOperation::Persist, ContendedOutcome::Persist(Ok(actual))) => {
            let expected = ResultPersisted {
                id,
                worker: 0,
                run_id: run_id.to_owned(),
                mutant_id: mutant_id.to_owned(),
            };
            (actual != expected).then(|| format!("expected {expected:?}, got {actual:?}"))
        }
        (ContendedOperation::Lookup, ContendedOutcome::Lookup(Ok(actual))) => {
            let expected = StoredResultLoaded {
                id,
                worker: 0,
                result: Some(StoredResult {
                    mutant_id: mutant_id.to_owned(),
                    status: MutationStatus::Killed,
                }),
            };
            (actual != expected).then(|| format!("expected {expected:?}, got {actual:?}"))
        }
        (ContendedOperation::Finish, ContendedOutcome::Finish(Ok(actual))) => {
            let expected = SessionFinished {
                id,
                run_id: run_id.to_owned(),
                complete: true,
            };
            (actual != expected).then(|| format!("expected {expected:?}, got {actual:?}"))
        }
        (ContendedOperation::Load, ContendedOutcome::Load(Ok(actual))) => {
            let expected = SessionLoaded {
                id,
                outcome: SessionLoadOutcome::Resumed(SessionResumeRef {
                    run_id: run_id.to_owned(),
                }),
            };
            (actual != expected).then(|| format!("expected {expected:?}, got {actual:?}"))
        }
        (_, unexpected) => Some(format!("unexpected typed outcome: {unexpected:?}")),
    };
    match expected_mismatch {
        Some(error) => Err(error),
        None => Ok(()),
    }
}

#[test]
fn initializes_schema_enables_wal_and_echoes_typed_completion_events() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut handler = SessionHandler::open(&path).unwrap();
    let fingerprint = RunFingerprint::from_bytes([3; 32]);

    let started = handler
        .begin(BeginSession {
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
            id: EffectId(1),
            run_id: "run-1".to_owned(),
            fingerprint,
        })
        .unwrap();
    assert_eq!(started.id, EffectId(1));
    assert_eq!(started.run_id, "run-1");

    let connection = Connection::open_with_flags(&path, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let stored_schema: i64 = connection
        .query_row("SELECT schema_version FROM fingerprints", [], |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(
        stored_schema,
        i64::from(hoimin_core::FINGERPRINT_SCHEMA_VERSION)
    );

    let persisted = handler.persist(&persist_request(2, "run-1", "m1")).unwrap();
    assert_eq!(persisted.id, EffectId(2));
    assert_eq!(persisted.mutant_id, "m1");

    let loaded = handler
        .load(&LoadSession {
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
            id: EffectId(3),
            fingerprint,
        })
        .unwrap();
    assert_eq!(loaded.id, EffectId(3));
    assert_eq!(resumed_run(loaded).run_id, "run-1");
    let stored = handler.lookup(&lookup_request(30, "run-1", "m1")).unwrap();
    assert_eq!(stored.id, EffectId(30));
    assert_eq!(stored.result.unwrap().status, MutationStatus::Killed);

    let finished = handler
        .finish(FinishSession {
            id: EffectId(4),
            run_id: "run-1".to_owned(),
            complete: true,
        })
        .unwrap();
    assert_eq!(finished.id, EffectId(4));
    assert!(finished.complete);

    let observer = Connection::open(&path).unwrap();
    assert_eq!(
        observer
            .query_row("PRAGMA user_version", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        5
    );
    assert_eq!(
        observer
            .query_row("PRAGMA journal_mode", [], |row| row.get::<_, String>(0))
            .unwrap(),
        "wal"
    );
    for table in [
        "fingerprints",
        "runs",
        "candidates",
        "results",
        "diagnostics",
    ] {
        let exists: i64 = observer
            .query_row(
                "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?1",
                [table],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(exists, 1, "missing table {table}");
    }
    assert_eq!(
        observer
            .query_row("SELECT count(*) FROM diagnostics", [], |row| row
                .get::<_, i64>(0))
            .unwrap(),
        1
    );
}

#[test]
fn timeout_can_be_replaced_then_resumed_and_completed_end_to_end() {
    let temp = tempfile::tempdir().unwrap();
    let mut handler = SessionHandler::open(temp.path().join("sessions.sqlite3")).unwrap();
    let fingerprint = RunFingerprint::from_bytes([1; 32]);
    handler.begin(begin_request(1, "run-1")).unwrap();
    handler
        .persist(&persist_with_status(
            2,
            "run-1",
            "m1",
            MutationStatus::Timeout,
        ))
        .unwrap();
    handler
        .finish(FinishSession {
            id: EffectId(3),
            run_id: "run-1".to_owned(),
            complete: false,
        })
        .unwrap();

    let loaded = handler
        .load(&LoadSession {
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
            id: EffectId(4),
            fingerprint,
        })
        .unwrap();
    assert_eq!(resumed_run(loaded).run_id, "run-1");
    let stored = handler.lookup(&lookup_request(5, "run-1", "m1")).unwrap();
    assert_eq!(resume_policy(stored.result.as_ref()), ResumeDecision::Rerun);

    handler
        .persist(&persist_with_status(
            6,
            "run-1",
            "m1",
            MutationStatus::Killed,
        ))
        .unwrap();
    let stored = handler.lookup(&lookup_request(7, "run-1", "m1")).unwrap();
    assert_eq!(
        resume_policy(stored.result.as_ref()),
        ResumeDecision::Reuse(ReusedMutationStatus::Killed)
    );
    handler.finish(finish_request(8, "run-1")).unwrap();
    assert!(matches!(
        handler
            .load(&LoadSession {
                max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
                id: EffectId(9),
                fingerprint,
            })
            .unwrap()
            .outcome,
        SessionLoadOutcome::Fresh(hoimin_core::ResumeFreshReason::MatchingRunComplete)
    ));

    let failed = handler
        .persist(&persist_with_status(
            10,
            "run-1",
            "m2",
            MutationStatus::Killed,
        ))
        .unwrap_err();
    assert_eq!(failed.id, EffectId(10));
    assert_eq!(failed.failure.code(), "session.persist.owner");
}

#[rstest::rstest]
#[case::exit(0, ProcessTermination::Exit(-7))]
#[case::timeout(1, ProcessTermination::Timeout)]
#[case::memory(2, ProcessTermination::OutOfMemory)]
#[case::processes(3, ProcessTermination::ProcessLimit)]
#[case::cancelled(4, ProcessTermination::Cancelled)]
fn persists_every_typed_process_termination_shape(
    #[case] index: usize,
    #[case] termination: ProcessTermination,
) {
    // Arrange
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut handler = SessionHandler::open(&path).unwrap();
    handler.begin(begin_request(1, "run-1")).unwrap();

    let mutant_id = format!("m{index}");
    let mut request = persist_request(index as u64 + 2, "run-1", &mutant_id);
    request.result.outcome = hoimin_core::MutationOutcome::Executed {
        termination,
        output_state: hoimin_core::ProcessOutputState::Complete,
        output: OutputSpoolRef {
            token: "spool".into(),
            retained: 3,
            observed: 8,
        },
        elapsed: Duration::from_millis(5),
    };
    // Act
    handler.persist(&request).unwrap();
    let encoded: String = Connection::open(&path)
        .unwrap()
        .query_row(
            "SELECT outcome_json FROM results WHERE run_id='run-1' AND mutant_id=?1",
            [&mutant_id],
            |row| row.get(0),
        )
        .unwrap();
    let stored: hoimin_core::MutationOutcome = serde_json::from_str(&encoded).unwrap();
    // Assert
    assert_eq!(stored, request.result.outcome);
}

#[test]
fn load_selects_only_the_newest_compatible_incomplete_run() {
    let temp = tempfile::tempdir().unwrap();
    let mut handler = SessionHandler::open(temp.path().join("sessions.sqlite3")).unwrap();
    let wanted = RunFingerprint::from_bytes([1; 32]);
    handler.begin(begin_request(1, "old")).unwrap();
    handler.begin(begin_request(2, "new")).unwrap();
    handler
        .begin(BeginSession {
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
            id: EffectId(3),
            run_id: "other".to_owned(),
            fingerprint: RunFingerprint::from_bytes([2; 32]),
        })
        .unwrap();
    handler.begin(begin_request(4, "complete")).unwrap();
    handler.finish(finish_request(5, "complete")).unwrap();

    let loaded = handler
        .load(&LoadSession {
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
            id: EffectId(6),
            fingerprint: wanted,
        })
        .unwrap();
    assert_eq!(loaded.id, EffectId(6));
    assert_eq!(resumed_run(loaded).run_id, "new");
    assert!(matches!(
        handler
            .load(&LoadSession {
                max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
                id: EffectId(7),
                fingerprint: RunFingerprint::from_bytes([9; 32]),
            })
            .unwrap()
            .outcome,
        SessionLoadOutcome::Fresh(hoimin_core::ResumeFreshReason::FingerprintMismatch)
    ));
}

#[test]
fn explicit_resume_rejects_the_previous_fingerprint_schema() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut handler = SessionHandler::open(&path).unwrap();
    handler.begin(begin_request(1, "legacy")).unwrap();
    let connection = Connection::open(&path).unwrap();
    connection
        .execute(
            "UPDATE fingerprints SET schema_version=?1",
            [hoimin_core::FINGERPRINT_SCHEMA_VERSION - 1],
        )
        .unwrap();
    drop(connection);

    let failed = handler
        .load(&LoadSession {
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
            id: EffectId(2),
            fingerprint: RunFingerprint::from_bytes([9; 32]),
        })
        .unwrap_err();

    assert_eq!(failed.id, EffectId(2));
    assert_eq!(failed.failure.code(), "session.resume.incompatible");
    assert!(failed.failure.message().contains("start a new session"));
    let connection = Connection::open(&path).unwrap();
    assert_eq!(user_version(&connection), 5);
    let (version, runs): (u8, i64) = connection
        .query_row(
            "SELECT schema_version, (SELECT count(*) FROM runs) FROM fingerprints",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    assert_eq!(version, hoimin_core::FINGERPRINT_SCHEMA_VERSION - 1);
    assert_eq!(runs, 1);
}

#[test]
fn a_live_run_cannot_be_resumed_by_another_handler() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut owner = SessionHandler::open(&path).unwrap();
    let mut contender = SessionHandler::open(&path).unwrap();
    let fingerprint = RunFingerprint::from_bytes([1; 32]);
    owner.begin(begin_request(1, "owned")).unwrap();

    let failed = contender
        .load(&LoadSession {
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
            id: EffectId(2),
            fingerprint,
        })
        .unwrap_err();

    assert_eq!(failed.id, EffectId(2));
    assert_eq!(failed.failure.code(), "session.resume.active");
}

#[test]
fn non_owner_finish_is_rejected_without_changing_run_state() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut owner = SessionHandler::open(&path).unwrap();
    let mut contender = SessionHandler::open(&path).unwrap();
    let fingerprint = RunFingerprint::from_bytes([1; 32]);
    owner.begin(begin_request(1, "owned")).unwrap();

    let failed = contender
        .finish(FinishSession {
            id: EffectId(2),
            run_id: "owned".to_owned(),
            complete: false,
        })
        .unwrap_err();

    assert_eq!(failed.id, EffectId(2));
    assert_eq!(failed.failure.code(), "session.finish.owner");
    let still_active = contender
        .load(&LoadSession {
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
            id: EffectId(3),
            fingerprint,
        })
        .unwrap_err();
    assert_eq!(still_active.failure.code(), "session.resume.active");

    drop(owner);
    let loaded = contender
        .load(&LoadSession {
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
            id: EffectId(4),
            fingerprint,
        })
        .unwrap();
    assert_eq!(resumed_run(loaded).run_id, "owned");
}

#[test]
fn non_owner_persist_cannot_insert_or_replace_results_in_another_run() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut owner = SessionHandler::open(&path).unwrap();
    let mut contender = SessionHandler::open(&path).unwrap();
    owner.begin(begin_request(1, "owned")).unwrap();
    owner
        .persist(&persist_with_status(
            2,
            "owned",
            "retry",
            MutationStatus::Timeout,
        ))
        .unwrap();
    contender.begin(begin_request(3, "other-run")).unwrap();
    let observer = Connection::open(&path).unwrap();
    // Unauthorized calls must fail before attempting a write transaction, even if SQLite's
    // writer slot is occupied. The owner's file lock is independent of this database lock.
    observer.execute_batch("BEGIN IMMEDIATE").unwrap();
    let before = logical_rows(&observer);

    for (id, mutant_id) in [(4, "new"), (5, "retry")] {
        let failed = contender
            .persist(&persist_request(id, "owned", mutant_id))
            .unwrap_err();
        assert_eq!(failed.id, EffectId(id));
        assert_eq!(failed.failure.code(), "session.persist.owner");
        assert_eq!(logical_rows(&observer), before);
    }
    observer.execute_batch("COMMIT").unwrap();
    owner
        .persist(&persist_request(6, "owned", "retry"))
        .unwrap();
}

#[test]
fn non_owner_lookup_requires_successful_load_for_the_requested_run() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut owner = SessionHandler::open(&path).unwrap();
    let mut contender = SessionHandler::open(&path).unwrap();
    owner.begin(begin_request(1, "owned")).unwrap();
    owner.persist(&persist_request(2, "owned", "m1")).unwrap();
    let mut other = begin_request(3, "other-run");
    other.fingerprint = RunFingerprint::from_bytes([2; 32]);
    contender.begin(other).unwrap();
    let load = LoadSession {
        max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
        id: EffectId(4),
        fingerprint: RunFingerprint::from_bytes([1; 32]),
    };
    assert_eq!(
        contender.load(&load).unwrap_err().failure.code(),
        "session.resume.active"
    );

    let failed = contender
        .lookup(&lookup_request(5, "owned", "m1"))
        .unwrap_err();
    assert_eq!(failed.id, EffectId(5));
    assert_eq!(failed.failure.code(), "session.lookup.owner");
    let failed = contender
        .persist(&persist_request(6, "owned", "new"))
        .unwrap_err();
    assert_eq!(failed.failure.code(), "session.persist.owner");

    drop(owner);
    assert_eq!(resumed_run(contender.load(&load).unwrap()).run_id, "owned");
    let stored = contender.lookup(&lookup_request(7, "owned", "m1")).unwrap();
    assert_eq!(stored.result.unwrap().status, MutationStatus::Killed);
    contender
        .persist(&persist_request(8, "owned", "new"))
        .unwrap();
}

#[test]
fn former_owner_result_operations_require_reacquisition_after_finish() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut former = SessionHandler::open(&path).unwrap();
    let mut resumer = SessionHandler::open(&path).unwrap();
    former.begin(begin_request(1, "partial")).unwrap();
    former
        .finish(FinishSession {
            id: EffectId(2),
            run_id: "partial".to_owned(),
            complete: false,
        })
        .unwrap();
    let load = LoadSession {
        max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
        id: EffectId(3),
        fingerprint: RunFingerprint::from_bytes([1; 32]),
    };
    // Finishing releases authority even before another handler acquires it.
    assert_eq!(
        former
            .persist(&persist_request(4, "partial", "m1"))
            .unwrap_err()
            .failure
            .code(),
        "session.persist.owner"
    );
    assert_eq!(
        former
            .lookup(&lookup_request(5, "partial", "m1"))
            .unwrap_err()
            .failure
            .code(),
        "session.lookup.owner"
    );
    resumed_run(resumer.load(&load).unwrap());
    let observer = Connection::open(&path).unwrap();
    let before = logical_rows(&observer);
    assert_eq!(
        former
            .persist(&persist_request(6, "partial", "m1"))
            .unwrap_err()
            .failure
            .code(),
        "session.persist.owner"
    );
    assert_eq!(
        former
            .lookup(&lookup_request(7, "partial", "m1"))
            .unwrap_err()
            .failure
            .code(),
        "session.lookup.owner"
    );
    assert_eq!(logical_rows(&observer), before);

    resumer
        .persist(&persist_request(8, "partial", "m1"))
        .unwrap();
    resumer
        .finish(FinishSession {
            id: EffectId(9),
            run_id: "partial".to_owned(),
            complete: false,
        })
        .unwrap();
    resumed_run(former.load(&load).unwrap());
    assert_eq!(
        former
            .lookup(&lookup_request(10, "partial", "m1"))
            .unwrap()
            .result
            .unwrap()
            .status,
        MutationStatus::Killed
    );
    former
        .persist(&persist_request(11, "partial", "m2"))
        .unwrap();
}

#[test]
fn incomplete_finish_releases_run_ownership_for_resume() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut owner = SessionHandler::open(&path).unwrap();
    let mut resumer = SessionHandler::open(&path).unwrap();
    let fingerprint = RunFingerprint::from_bytes([1; 32]);
    owner.begin(begin_request(1, "partial")).unwrap();

    owner
        .finish(FinishSession {
            id: EffectId(2),
            run_id: "partial".to_owned(),
            complete: false,
        })
        .unwrap();

    let loaded = resumer
        .load(&LoadSession {
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
            id: EffectId(3),
            fingerprint,
        })
        .unwrap();
    assert_eq!(resumed_run(loaded).run_id, "partial");
}

#[test]
fn dropping_handler_releases_run_ownership_for_resume() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let fingerprint = RunFingerprint::from_bytes([1; 32]);
    {
        let mut owner = SessionHandler::open(&path).unwrap();
        owner.begin(begin_request(1, "abandoned")).unwrap();
    }

    let mut resumer = SessionHandler::open(&path).unwrap();
    let loaded = resumer
        .load(&LoadSession {
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
            id: EffectId(2),
            fingerprint,
        })
        .unwrap();
    assert_eq!(resumed_run(loaded).run_id, "abandoned");
}

#[test]
fn completed_finish_releases_ownership_and_removes_run_from_resume() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut owner = SessionHandler::open(&path).unwrap();
    let mut observer = SessionHandler::open(&path).unwrap();
    let fingerprint = RunFingerprint::from_bytes([1; 32]);
    owner.begin(begin_request(1, "complete")).unwrap();

    owner.finish(finish_request(2, "complete")).unwrap();

    assert!(matches!(
        observer
            .load(&LoadSession {
                max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
                id: EffectId(3),
                fingerprint,
            })
            .unwrap()
            .outcome,
        SessionLoadOutcome::Fresh(hoimin_core::ResumeFreshReason::MatchingRunComplete)
    ));
}

#[test]
fn different_runs_can_be_owned_concurrently() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut first = SessionHandler::open(&path).unwrap();
    let mut second = SessionHandler::open(&path).unwrap();

    first.begin(begin_request(1, "first")).unwrap();
    second
        .begin(BeginSession {
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
            id: EffectId(2),
            run_id: "second".to_owned(),
            fingerprint: RunFingerprint::from_bytes([2; 32]),
        })
        .unwrap();

    let mut contender = SessionHandler::open(&path).unwrap();
    for (id, fingerprint) in [(3, [1; 32]), (4, [2; 32])] {
        let failed = contender
            .load(&LoadSession {
                max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
                id: EffectId(id),
                fingerprint: RunFingerprint::from_bytes(fingerprint),
            })
            .unwrap_err();
        assert_eq!(failed.failure.code(), "session.resume.active");
    }
}

fn await_ownership_child_ready(child: &mut std::process::Child, ready: &std::path::Path) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !ready.exists() && Instant::now() < deadline {
        assert!(
            child.try_wait().unwrap().is_none(),
            "ownership child exited"
        );
        thread::sleep(Duration::from_millis(10));
    }
    if !ready.exists() {
        child.kill().unwrap();
        child.wait().unwrap();
        panic!("ownership child did not become ready");
    }
}

#[test]
fn process_death_releases_run_ownership_for_immediate_resume() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let ready = temp.path().join("ready");
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args(["--ignored", "--exact", "ownership_child_fixture_holds_run"])
        .env("HOIMIN_OWNERSHIP_DATABASE", &path)
        .env("HOIMIN_OWNERSHIP_READY", &ready)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    await_ownership_child_ready(&mut child, &ready);

    let mut contender = SessionHandler::open(&path).unwrap();
    let contention = contender.load(&LoadSession {
        max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
        id: EffectId(2),
        fingerprint: RunFingerprint::from_bytes([1; 32]),
    });
    child.kill().unwrap();
    child.wait().unwrap();

    assert_eq!(
        contention.unwrap_err().failure.code(),
        "session.resume.active"
    );
    let resumed = contender
        .load(&LoadSession {
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
            id: EffectId(3),
            fingerprint: RunFingerprint::from_bytes([1; 32]),
        })
        .unwrap();
    assert_eq!(resumed_run(resumed).run_id, "crashed");
}

#[test]
#[ignore = "subprocess fixture for session ownership crash test"]
fn ownership_child_fixture_holds_run() {
    let path = std::env::var_os("HOIMIN_OWNERSHIP_DATABASE").unwrap();
    let ready = std::env::var_os("HOIMIN_OWNERSHIP_READY").unwrap();
    let mut handler = SessionHandler::open(path).unwrap();
    handler.begin(begin_request(1, "crashed")).unwrap();
    std::fs::write(ready, b"ready").unwrap();
    loop {
        thread::sleep(Duration::from_secs(60));
    }
}

#[test]
fn successful_finish_releases_the_handlers_finish_authority() {
    let temp = tempfile::tempdir().unwrap();
    let mut handler = SessionHandler::open(temp.path().join("sessions.sqlite3")).unwrap();
    handler.begin(begin_request(1, "partial")).unwrap();
    handler
        .finish(FinishSession {
            id: EffectId(2),
            run_id: "partial".to_owned(),
            complete: false,
        })
        .unwrap();
    assert_eq!(
        handler
            .finish(FinishSession {
                id: EffectId(3),
                run_id: "partial".to_owned(),
                complete: false,
            })
            .unwrap_err()
            .failure
            .code(),
        "session.finish.owner"
    );
    assert_eq!(
        handler
            .finish(finish_request(4, "partial"))
            .unwrap_err()
            .failure
            .code(),
        "session.finish.owner"
    );

    handler.begin(begin_request(5, "direct")).unwrap();
    handler.finish(finish_request(6, "direct")).unwrap();
    assert_eq!(
        handler
            .finish(finish_request(7, "direct"))
            .unwrap_err()
            .failure
            .code(),
        "session.finish.owner"
    );
}

#[test]
fn each_mutant_transaction_rolls_back_when_commit_fails() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut handler = SessionHandler::open(&path).unwrap();
    handler.begin(begin_request(1, "missing-run")).unwrap();
    // Keep ownership while removing the referenced row to exercise the deferred foreign-key
    // failure at commit, rather than the earlier ownership guard.
    Connection::open(&path)
        .unwrap()
        .execute("DELETE FROM runs", [])
        .unwrap();

    let failed = handler
        .persist(&persist_request(9, "missing-run", "m1"))
        .unwrap_err();
    assert_eq!(failed.id, EffectId(9));
    assert_eq!(failed.failure.code(), "session.commit");
    assert!(matches!(
        failed.failure,
        EffectFailure::SessionDatabase { .. }
    ));

    let observer = Connection::open(&path).unwrap();
    let candidates: i64 = observer
        .query_row("SELECT count(*) FROM candidates", [], |row| row.get(0))
        .unwrap();
    let results: i64 = observer
        .query_row("SELECT count(*) FROM results", [], |row| row.get(0))
        .unwrap();
    assert_eq!((candidates, results), (0, 0));
}

#[test]
fn failed_inconclusive_replacement_restores_the_previous_result() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut handler = SessionHandler::open(&path).unwrap();
    handler.begin(begin_request(1, "run-1")).unwrap();
    handler
        .persist(&persist_with_status(
            2,
            "run-1",
            "m1",
            MutationStatus::Timeout,
        ))
        .unwrap();

    let mut replacement = persist_with_status(3, "run-1", "m1", MutationStatus::Killed);
    replacement.result.diagnostics[0].mutant_id = "wrong-id".to_owned();
    let failed = handler.persist(&replacement).unwrap_err();
    assert_eq!(failed.id, EffectId(3));
    assert_eq!(failed.failure.code(), "session.persist.diagnostic");

    let stored = handler.lookup(&lookup_request(4, "run-1", "m1")).unwrap();
    assert_eq!(stored.result.unwrap().status, MutationStatus::Timeout);
    let observer = Connection::open(path).unwrap();
    assert_eq!(
        observer
            .query_row("SELECT count(*) FROM diagnostics", [], |row| row
                .get::<_, i64>(0))
            .unwrap(),
        1
    );
}

#[test]
fn determinate_results_cannot_be_replaced() {
    let temp = tempfile::tempdir().unwrap();
    let mut handler = SessionHandler::open(temp.path().join("sessions.sqlite3")).unwrap();
    for (index, status) in [MutationStatus::Killed, MutationStatus::Survived]
        .into_iter()
        .enumerate()
    {
        let run_id = format!("run-{index}");
        handler
            .begin(begin_request(10 * index as u64 + 1, &run_id))
            .unwrap();
        handler
            .persist(&persist_with_status(
                10 * index as u64 + 2,
                &run_id,
                "m1",
                status,
            ))
            .unwrap();

        let duplicate = handler
            .persist(&persist_request(10 * index as u64 + 3, &run_id, "m1"))
            .unwrap_err();
        assert_eq!(duplicate.id, EffectId(10 * index as u64 + 3));
        assert_eq!(duplicate.failure.code(), "session.duplicate_result");
    }
}

#[test]
fn every_inconclusive_result_can_be_replaced() {
    let temp = tempfile::tempdir().unwrap();
    let mut handler = SessionHandler::open(temp.path().join("sessions.sqlite3")).unwrap();
    for (index, status) in [
        MutationStatus::Timeout,
        MutationStatus::OutOfMemory,
        MutationStatus::ProcessLimit,
        MutationStatus::Error,
        MutationStatus::NotRun,
    ]
    .into_iter()
    .enumerate()
    {
        let run_id = format!("run-{index}");
        handler
            .begin(begin_request(10 * index as u64 + 1, &run_id))
            .unwrap();
        handler
            .persist(&persist_with_status(
                10 * index as u64 + 2,
                &run_id,
                "m1",
                status,
            ))
            .unwrap();
        handler
            .persist(&persist_request(10 * index as u64 + 3, &run_id, "m1"))
            .unwrap();
        assert_eq!(
            handler
                .lookup(&lookup_request(10 * index as u64 + 4, &run_id, "m1"))
                .unwrap()
                .result
                .unwrap()
                .status,
            MutationStatus::Killed
        );
    }
}

#[test]
fn session_preserves_every_canonical_status_and_its_reuse_decision() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut handler = SessionHandler::open(&path).unwrap();
    handler.begin(begin_request(1, "run-1")).unwrap();
    let observer = Connection::open(&path).unwrap();
    for (status, name, decision) in [
        (
            MutationStatus::Killed,
            "killed",
            ResumeDecision::Reuse(ReusedMutationStatus::Killed),
        ),
        (
            MutationStatus::Survived,
            "survived",
            ResumeDecision::Reuse(ReusedMutationStatus::Survived),
        ),
        (MutationStatus::Timeout, "timeout", ResumeDecision::Rerun),
        (
            MutationStatus::OutOfMemory,
            "out_of_memory",
            ResumeDecision::Rerun,
        ),
        (
            MutationStatus::ProcessLimit,
            "process_limit",
            ResumeDecision::Rerun,
        ),
        (MutationStatus::Error, "error", ResumeDecision::Rerun),
        (MutationStatus::NotRun, "not_run", ResumeDecision::Rerun),
    ] {
        handler
            .persist(&persist_with_status(2, "run-1", name, status))
            .unwrap();
        let stored_name: String = observer
            .query_row(
                "SELECT outcome_json FROM results WHERE run_id='run-1' AND mutant_id=?1",
                [name],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(
            serde_json::from_str::<hoimin_core::MutationOutcome>(&stored_name)
                .unwrap()
                .status()
                .as_str(),
            name
        );
        let loaded = handler.lookup(&lookup_request(3, "run-1", name)).unwrap();
        assert_eq!(
            loaded.result,
            Some(StoredResult {
                mutant_id: name.to_owned(),
                status,
            })
        );
        assert_eq!(resume_policy(loaded.result.as_ref()), decision);
    }
}

fn malformed_outcome_rows() -> [&'static str; 5] {
    [
        "bogus",
        "{\"status\":\"killed\"}",
        "{\"executed\":{\"termination\":{\"Exit\":0}}}",
        "{\"reused\":{\"status\":\"timeout\"}}",
        "{\"reused\":{\"status\":\"killed\",\"output\":null}}",
    ]
}

fn corrupted_outcome_fixture(encoded: &str) -> (tempfile::TempDir, SessionHandler, Connection) {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut handler = SessionHandler::open(&path).unwrap();
    handler.begin(begin_request(1, "run-1")).unwrap();
    handler.persist(&persist_request(2, "run-1", "m1")).unwrap();
    let observer = Connection::open(&path).unwrap();
    observer
        .execute("UPDATE results SET outcome_json=?1", [encoded])
        .unwrap();
    (temp, handler, observer)
}

fn invalid_outcome_failure() -> EffectFailure {
    EffectFailure::SessionDatabase {
        code: "session.corrupt".into(),
        operation: "decode session row".into(),
        message: "invalid mutation outcome".into(),
    }
}

#[rstest::rstest]
#[case::garbage(0)]
#[case::legacy_status(1)]
#[case::incomplete_execution(2)]
#[case::invalid_reuse_status(3)]
#[case::extraneous_reuse_output(4)]
fn lookup_rejects_malformed_stored_outcomes(#[case] index: usize) {
    let encoded = malformed_outcome_rows()[index];

    // Arrange
    let (_directory, mut handler, _observer) = corrupted_outcome_fixture(encoded);
    // Act
    let failed = handler
        .lookup(&lookup_request(7, "run-1", "m1"))
        .unwrap_err();
    // Assert
    assert_eq!(failed.failure, invalid_outcome_failure(), "{encoded}");
}

#[rstest::rstest]
#[case::garbage(0)]
#[case::legacy_status(1)]
#[case::incomplete_execution(2)]
#[case::invalid_reuse_status(3)]
#[case::extraneous_reuse_output(4)]
fn replacement_rejects_malformed_stored_outcomes(#[case] index: usize) {
    let encoded = malformed_outcome_rows()[index];

    // Arrange
    let (_directory, mut handler, _observer) = corrupted_outcome_fixture(encoded);
    // Act
    let failed = handler
        .persist(&persist_request(8, "run-1", "m1"))
        .unwrap_err();
    // Assert
    assert_eq!(failed.failure, invalid_outcome_failure(), "{encoded}");
}

#[rstest::rstest]
#[case::garbage(0)]
#[case::legacy_status(1)]
#[case::incomplete_execution(2)]
#[case::invalid_reuse_status(3)]
#[case::extraneous_reuse_output(4)]
fn rejected_replacement_preserves_malformed_outcome_rows(#[case] index: usize) {
    let encoded = malformed_outcome_rows()[index];

    // Arrange
    let (_directory, mut handler, observer) = corrupted_outcome_fixture(encoded);
    // Act
    handler
        .persist(&persist_request(8, "run-1", "m1"))
        .unwrap_err();
    let retained: String = observer
        .query_row("SELECT outcome_json FROM results", [], |row| row.get(0))
        .unwrap();
    // Assert
    assert_eq!(retained, encoded);
}

#[test]
fn lookup_rejects_corrupt_outcome_candidate_mismatch_and_completed_runs() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut handler = SessionHandler::open(&path).unwrap();
    handler.begin(begin_request(1, "run-1")).unwrap();
    handler.persist(&persist_request(2, "run-1", "m1")).unwrap();
    Connection::open(&path)
        .unwrap()
        .execute("UPDATE results SET outcome_json='bogus'", [])
        .unwrap();
    let failed = handler
        .lookup(&lookup_request(7, "run-1", "m1"))
        .unwrap_err();

    assert_eq!(failed.id, EffectId(7));
    assert_eq!(failed.failure.code(), "session.corrupt");

    drop(handler);
    let mismatch_path = temp.path().join("mismatch.sqlite3");
    let mut handler = SessionHandler::open(&mismatch_path).unwrap();
    handler.begin(begin_request(8, "run-mismatch")).unwrap();
    handler
        .persist(&persist_request(9, "run-mismatch", "m1"))
        .unwrap();
    let corrupter = Connection::open(&mismatch_path).unwrap();
    corrupter
        .pragma_update(None, "foreign_keys", "OFF")
        .unwrap();
    corrupter
        .execute("DELETE FROM candidates WHERE mutant_id='m1'", [])
        .unwrap();
    drop(corrupter);
    let failed = handler
        .lookup(&lookup_request(10, "run-mismatch", "m1"))
        .unwrap_err();
    assert_eq!(failed.id, EffectId(10));
    assert_eq!(failed.failure.code(), "session.corrupt");

    drop(handler);
    let complete_path = temp.path().join("complete.sqlite3");
    let mut handler = SessionHandler::open(&complete_path).unwrap();
    handler.begin(begin_request(11, "run-complete")).unwrap();
    // Corrupt the stored state without releasing this handler's ownership so the database
    // completion checks remain covered after adding the ownership guard.
    Connection::open(&complete_path)
        .unwrap()
        .execute("UPDATE runs SET complete=1", [])
        .unwrap();
    let failed = handler
        .persist(&persist_request(12, "run-complete", "m1"))
        .unwrap_err();
    assert_eq!(failed.failure.code(), "session.persist.complete");
    let failed = handler
        .lookup(&lookup_request(13, "run-complete", "m1"))
        .unwrap_err();
    assert_eq!(failed.id, EffectId(13));
    assert_eq!(failed.failure.code(), "session.lookup.complete");

    let null_path = temp.path().join("null.sqlite3");
    create_nullable_corrupt_database(&null_path);
    // A partial schema is rejected at admission before any runtime query can
    // mistake it for a supported session. Corrupt values in a supported schema
    // remain covered by the cases above.
    assert!(SessionHandler::open(&null_path).is_err());
}

#[test]
fn rejects_unknown_future_schema_and_releases_temporary_database_on_drop() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("future.sqlite3");
    let connection = Connection::open(&path).unwrap();
    connection.pragma_update(None, "user_version", 99).unwrap();
    drop(connection);

    assert!(SessionHandler::open(&path).is_err());

    let cleanup = tempfile::tempdir().unwrap();
    let cleanup_path = cleanup.path().join("session.sqlite3");
    let handler = SessionHandler::open(&cleanup_path).unwrap();
    drop(handler);
    cleanup.close().unwrap();
}

fn begin_request(id: u64, run_id: &str) -> BeginSession {
    BeginSession {
        max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
        id: EffectId(id),
        run_id: run_id.to_owned(),
        fingerprint: RunFingerprint::from_bytes([1; 32]),
    }
}

fn finish_request(id: u64, run_id: &str) -> FinishSession {
    FinishSession {
        id: EffectId(id),
        run_id: run_id.to_owned(),
        complete: true,
    }
}

fn persist_request(id: u64, run_id: &str, mutant_id: &str) -> PersistResult {
    persist_with_status(id, run_id, mutant_id, MutationStatus::Killed)
}

fn persist_with_status(
    id: u64,
    run_id: &str,
    mutant_id: &str,
    status: MutationStatus,
) -> PersistResult {
    PersistResult {
        id: EffectId(id),
        worker: 0,
        result: MutantResult {
            run_id: run_id.to_owned(),
            candidate: MutationCandidate {
                id: mutant_id.to_owned(),
                sequence: 0,
                path: "src/example.py".into(),
                span: ByteSpan {
                    start: 0,
                    length: 1,
                },
                original: "+".to_owned(),
                replacement: "-".to_owned(),
                operator: "binary".to_owned(),
                line: 1,
                column: 0,
                symbol: None,
                file_hash: "hash".to_owned(),
            },
            outcome: match status {
                hoimin_core::MutationStatus::Killed => hoimin_core::MutationOutcome::Reused {
                    status: hoimin_core::ReusedMutationStatus::Killed,
                },
                hoimin_core::MutationStatus::Survived => hoimin_core::MutationOutcome::Reused {
                    status: hoimin_core::ReusedMutationStatus::Survived,
                },
                hoimin_core::MutationStatus::NotRun => hoimin_core::MutationOutcome::NotRun,
                status => hoimin_core::MutationOutcome::Executed {
                    termination: match status {
                        hoimin_core::MutationStatus::Timeout => {
                            hoimin_core::ProcessTermination::Timeout
                        }
                        hoimin_core::MutationStatus::OutOfMemory => {
                            hoimin_core::ProcessTermination::OutOfMemory
                        }
                        hoimin_core::MutationStatus::ProcessLimit => {
                            hoimin_core::ProcessTermination::ProcessLimit
                        }
                        hoimin_core::MutationStatus::Error => {
                            hoimin_core::ProcessTermination::Exit(1)
                        }
                        _ => unreachable!(),
                    },
                    output_state: if status == hoimin_core::MutationStatus::Error {
                        hoimin_core::ProcessOutputState::CloseTimedOut
                    } else {
                        hoimin_core::ProcessOutputState::Complete
                    },
                    output: OutputSpoolRef {
                        token: "spool".to_owned(),
                        retained: 3,
                        observed: 8,
                    },
                    elapsed: Duration::from_millis(5),
                },
            },
            resource_mode: ResourceMode::Hard,
            diagnostics: vec![hoimin_core::SessionDiagnostic {
                mutant_id: mutant_id.to_owned(),
                level: "warning".to_owned(),
                code: "fixture.warning".to_owned(),
                message: "fixture diagnostic".to_owned(),
            }],
        },
    }
}

fn lookup_request(id: u64, run_id: &str, mutant_id: &str) -> LookupStoredResult {
    LookupStoredResult {
        id: EffectId(id),
        worker: 0,
        run_id: run_id.to_owned(),
        mutant_id: mutant_id.to_owned(),
    }
}

fn create_nullable_corrupt_database(path: &std::path::Path) {
    let db = Connection::open(path).unwrap();
    db.execute_batch(
        "PRAGMA user_version=5;
         CREATE TABLE runs (id INTEGER PRIMARY KEY, run_id TEXT, fingerprint BLOB, complete INTEGER, max_mutants BLOB);
         CREATE TABLE results (
             run_id TEXT, mutant_id TEXT, outcome_json TEXT, resource_mode TEXT
         );
         CREATE TABLE fingerprints (digest BLOB PRIMARY KEY, schema_version INTEGER);
         CREATE TABLE candidates (run_id TEXT, mutant_id TEXT);
         CREATE TABLE diagnostics (id INTEGER PRIMARY KEY, run_id TEXT, level TEXT, code TEXT, message TEXT);
         INSERT INTO runs(id, run_id, fingerprint, complete, max_mutants) VALUES (1, 'run-null', zeroblob(32), 0, x'0000000000000064');
         INSERT INTO results(run_id, mutant_id, outcome_json) VALUES ('run-null', 'm-null', NULL);",
    )
    .unwrap();
}

#[rstest::rstest]
#[case::sqlite("session.sqlite3")]
#[case::brackets("active[1].db")]
#[case::negation("!active.db")]
fn session_artifacts_resolve_without_creating_the_database(#[case] name: &str) {
    use hoimin_cli::session::SessionArtifacts;
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join(name);
    let canonical_parent = std::fs::canonicalize(directory.path()).unwrap();

    let artifacts = SessionArtifacts::resolve(&path).unwrap();
    let existed_before_open = path.exists();
    drop(SessionHandler::open(&path).unwrap());
    let reopened = SessionArtifacts::resolve(&path).unwrap();

    assert!(!existed_before_open);
    assert_eq!(artifacts.database(), canonical_parent.join(name));
    assert_eq!(
        artifacts.files(),
        [
            canonical_parent.join(name),
            canonical_parent.join(format!("{name}-wal")),
            canonical_parent.join(format!("{name}-shm")),
            canonical_parent.join(format!("{name}-journal"))
        ]
    );
    assert_eq!(
        artifacts.lock_directory(),
        canonical_parent.join(format!(".{name}.hoimin-locks"))
    );
    assert_eq!(reopened.database(), artifacts.database());
}

#[rstest::rstest]
#[case::directory("")]
#[case::missing_parent("missing/db")]
fn session_artifacts_reject_invalid_destinations_without_creating_parents(#[case] relative: &str) {
    use hoimin_cli::session::SessionArtifacts;
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join(relative);

    let result = SessionArtifacts::resolve(path);

    assert!(result.is_err());
    assert!(!directory.path().join("missing").exists());
}

#[cfg(unix)]
#[test]
fn session_artifacts_resolve_aliases_and_reject_dangling_leaf_without_side_effects() {
    use hoimin_cli::session::SessionArtifacts;
    use std::os::unix::fs::symlink;
    let directory = tempfile::tempdir().unwrap();
    let parent = directory.path().join("actual");
    std::fs::create_dir(&parent).unwrap();
    let alias = directory.path().join("alias");
    symlink(&parent, &alias).unwrap();
    let path = parent.join("active*?[1].db");
    let artifacts = SessionArtifacts::resolve(alias.join("active*?[1].db")).unwrap();

    assert!(!path.exists());
    drop(SessionHandler::open(&path).unwrap());
    let leaf_alias = directory.path().join("leaf.db");
    symlink(&path, &leaf_alias).unwrap();
    assert_eq!(
        SessionArtifacts::resolve(&leaf_alias).unwrap().database(),
        artifacts.database()
    );
    let missing = parent.join("absent.db");
    let dangling = directory.path().join("dangling.db");
    symlink(&missing, &dangling).unwrap();
    assert!(SessionArtifacts::resolve(&dangling).is_err());
    assert!(SessionHandler::open(&dangling).is_err());
    assert!(!missing.exists());
}

#[test]
fn session_lock_trees_do_not_create_artifacts_and_deduplicate_existing_directory() {
    use hoimin_cli::session::SessionArtifacts;
    let directory = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(directory.path()).unwrap();
    let database = root.join("session.db");
    let locks = root.join(".session.db.hoimin-locks");
    let artifacts = SessionArtifacts::resolve(&database).unwrap();

    assert_eq!(artifacts.lock_trees().unwrap(), vec![locks.clone()]);
    assert_eq!(std::fs::read_dir(&root).unwrap().count(), 0);
    std::fs::create_dir(&locks).unwrap();
    std::fs::write(locks.join("existing.lock"), b"owned").unwrap();
    assert_eq!(artifacts.lock_trees().unwrap(), vec![locks.clone()]);
    assert_eq!(
        std::fs::read(locks.join("existing.lock")).unwrap(),
        b"owned"
    );
    assert!(!database.exists());
}

#[cfg(unix)]
#[test]
fn session_lock_trees_retain_alias_and_actual_identity_without_creating_missing_targets() {
    use hoimin_cli::session::SessionArtifacts;
    let directory = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(directory.path()).unwrap();
    let database = root.join("session.db");

    let actual = root.join("actual");
    let alias = root.join(".session.db.hoimin-locks");
    std::os::unix::fs::symlink(&actual, &alias).unwrap();
    let artifacts = SessionArtifacts::resolve(&database).unwrap();

    assert_eq!(artifacts.lock_trees().unwrap(), vec![alias.clone()]);
    assert!(!actual.exists());
    std::fs::create_dir(&actual).unwrap();
    assert_eq!(
        artifacts.lock_trees().unwrap(),
        vec![alias.clone(), actual.clone()]
    );
    assert_eq!(std::fs::canonicalize(alias).unwrap(), actual);
    assert!(!database.exists());
    assert_eq!(std::fs::read_dir(actual).unwrap().count(), 0);
}

#[cfg(unix)]
#[test]
fn session_lock_trees_propagate_existing_alias_resolution_failure() {
    use hoimin_cli::session::SessionArtifacts;
    let directory = tempfile::tempdir().unwrap();
    let alias = directory.path().join(".session.db.hoimin-locks");
    std::os::unix::fs::symlink(&alias, &alias).unwrap();
    let native_error = std::fs::canonicalize(&alias).unwrap_err();

    assert_ne!(native_error.kind(), std::io::ErrorKind::NotFound);
    let artifacts = SessionArtifacts::resolve(directory.path().join("session.db")).unwrap();

    let error = artifacts.lock_trees().unwrap_err();

    assert_eq!(error.raw_os_error(), native_error.raw_os_error());
    assert!(!directory.path().join("session.db").exists());
}

#[test]
fn resume_budget_is_monotone_and_selects_latest_eligible_incomplete_run() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("budgets.sqlite");
    let mut handler = SessionHandler::open(&path).unwrap();
    for (name, budget) in [("older", 1), ("newer", 3)] {
        let mut request = begin_request(1, name);
        request.max_mutants = std::num::NonZeroUsize::new(budget).unwrap();
        handler.begin(request).unwrap();
    }
    let load = |budget| LoadSession {
        id: EffectId(2),
        fingerprint: RunFingerprint::from_bytes([1; 32]),
        max_mutants: std::num::NonZeroUsize::new(budget).unwrap(),
    };
    let initial = handler.load(&load(2)).unwrap();

    assert_eq!(resumed_run(initial).run_id, "older");
    assert!(matches!(
        handler.load(&load(1)).unwrap().outcome,
        SessionLoadOutcome::Fresh(hoimin_core::ResumeFreshReason::BudgetDecreased)
    ));
    assert_eq!(resumed_run(handler.load(&load(2)).unwrap()).run_id, "older");
    assert_eq!(resumed_run(handler.load(&load(3)).unwrap()).run_id, "newer");
    let connection = Connection::open(&path).unwrap();
    let budget: Vec<u8> = connection
        .query_row(
            "SELECT max_mutants FROM runs WHERE run_id='older'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(budget, 2_u64.to_be_bytes());
    handler
        .finish(FinishSession {
            id: EffectId(3),
            run_id: "newer".into(),
            complete: true,
        })
        .unwrap();
    assert_eq!(resumed_run(handler.load(&load(4)).unwrap()).run_id, "older");
}

#[test]
fn persisted_budget_preserves_unsigned_range() {
    // Arrange
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("budget-range.sqlite");
    let mut handler = SessionHandler::open(&path).unwrap();
    let mut begin = begin_request(1, "wide");
    begin.max_mutants = std::num::NonZeroUsize::new(usize::MAX / 2 + 1).unwrap();
    handler.begin(begin).unwrap();
    let request = LoadSession {
        id: EffectId(2),
        fingerprint: RunFingerprint::from_bytes([1; 32]),
        max_mutants: std::num::NonZeroUsize::new(usize::MAX).unwrap(),
    };
    // Act
    let resumed = handler.load(&request).unwrap();
    let connection = Connection::open(&path).unwrap();
    let budget: Vec<u8> = connection
        .query_row("SELECT max_mutants FROM runs", [], |row| row.get(0))
        .unwrap();
    // Assert
    assert_eq!(resumed_run(resumed).run_id, "wide");
    assert_eq!(budget, (usize::MAX as u64).to_be_bytes());
}

#[rstest::rstest]
#[case::false_1_update_runs_set_max_mutants_null_1(false, "UPDATE runs SET max_mutants=NULL")]
#[case::false_1_insert_into_runs_run_id_fingerprint_max_mutants_select_2(
    false,
    "INSERT INTO runs(run_id,fingerprint,max_mutants) SELECT 'invalid',fingerprint,NULL FROM runs"
)]
#[case::false_1_insert_into_runs_run_id_fingerprint_select_invalid_fing_3(
    false,
    "INSERT INTO runs(run_id,fingerprint) SELECT 'invalid',fingerprint FROM runs"
)]
#[case::true_2_update_runs_set_max_mutants_null_1(true, "UPDATE runs SET max_mutants=NULL")]
#[case::true_2_insert_into_runs_run_id_fingerprint_max_mutants_select_2(
    true,
    "INSERT INTO runs(run_id,fingerprint,max_mutants) SELECT 'invalid',fingerprint,NULL FROM runs"
)]
#[case::true_2_insert_into_runs_run_id_fingerprint_select_invalid_fing_3(
    true,
    "INSERT INTO runs(run_id,fingerprint) SELECT 'invalid',fingerprint FROM runs"
)]
fn new_session_rejects_null_budgets_even_when_checks_are_disabled(
    #[case] ignore_checks: bool,
    #[case] statement: &str,
) {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("required-budget.sqlite");
    let mut handler = SessionHandler::open(&path).unwrap();
    handler.begin(begin_request(1, "budget")).unwrap();
    let observer = Connection::open(&path).unwrap();
    observer
        .pragma_update(None, "ignore_check_constraints", ignore_checks)
        .unwrap();

    let result = observer.execute(statement, []);
    let rusqlite::Error::SqliteFailure(error, _) = result.unwrap_err() else {
        panic!("expected SQLite constraint violation");
    };

    assert_eq!(
        error.extended_code.get(),
        rusqlite::ffi::SQLITE_CONSTRAINT_NOTNULL,
        "ignore_checks={ignore_checks}, statement={statement}"
    );
}

#[rstest::rstest]
#[case::value_blob_vec_0_8_1(Value::Blob(vec![0; 8]))]
#[case::value_blob_vec_255_7_2(Value::Blob(vec![255; 7]))]
#[case::value_blob_vec_255_9_3(Value::Blob(vec![255; 9]))]
#[case::value_integer_1_4(Value::Integer(1))]
#[case::input_100_5(Value::Text("100".into()))]
#[case::value_real_1_5_6(Value::Real(1.5))]
fn new_session_rejects_malformed_non_null_budget_storage(
    #[case]
    #[by_ref]
    malformed: &Value,
) {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("constrained-budget.sqlite");
    let mut handler = SessionHandler::open(&path).unwrap();
    handler.begin(begin_request(1, "budget")).unwrap();
    let observer = Connection::open(&path).unwrap();
    let result = observer.execute("UPDATE runs SET max_mutants=?1", [malformed]);

    let rusqlite::Error::SqliteFailure(error, _) = result.unwrap_err() else {
        panic!("expected SQLite constraint violation");
    };

    assert_eq!(
        error.extended_code.get(),
        rusqlite::ffi::SQLITE_CONSTRAINT_CHECK,
        "malformed={malformed:?}"
    );
}

fn copy_nullable_budget_golden() -> (tempfile::TempDir, PathBuf) {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("previous-current.sqlite");
    std::fs::copy(
        repo_root().join("crates/hoimin-cli/tests/golden/sessions/schema-v5.sqlite3"),
        &path,
    )
    .unwrap();
    (directory, path)
}

fn previous_schema_with_null_budget() -> (tempfile::TempDir, PathBuf, Connection) {
    let (directory, path) = copy_nullable_budget_golden();
    let observer = Connection::open(&path).unwrap();
    observer
        .execute("UPDATE runs SET max_mutants=NULL", [])
        .unwrap();
    (directory, path, observer)
}

fn budget_load_request(budget: usize) -> LoadSession {
    LoadSession {
        id: EffectId(2),
        fingerprint: RunFingerprint::from_bytes([1; 32]),
        max_mutants: std::num::NonZeroUsize::new(budget).unwrap(),
    }
}

#[test]
fn previous_nullable_schema_is_rejected_at_admission() {
    let (_directory, path, _observer) = previous_schema_with_null_budget();

    assert!(matches!(
        SessionHandler::open(&path),
        Err(hoimin_cli::session::SessionError::Schema(
            hoimin_cli::session::SchemaError::InvalidIdentity
        ))
    ));
}

#[test]
fn previous_nullable_schema_rejection_preserves_stored_data() {
    let (_directory, path, observer) = previous_schema_with_null_budget();
    let before = logical_rows(&observer);
    let bytes_before = std::fs::read(&path).unwrap();

    assert!(SessionHandler::open(&path).is_err());
    assert_eq!(logical_rows(&observer), before);
    assert!(
        std::fs::read(&path).unwrap() == bytes_before,
        "rejected nullable schema changed database bytes"
    );
}

proptest::proptest! {
    #![proptest_config(proptest::test_runner::Config::with_cases(32))]
    #[test]
    fn positive_budget_persistence_survives_reopen(budget in 1usize..=usize::MAX) {
        // Arrange
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("budget.sqlite");
        let mut writer = SessionHandler::open(&path).unwrap();
        let mut begin = begin_request(1, "budget");
        begin.max_mutants = std::num::NonZeroUsize::new(budget).unwrap();
        writer.begin(begin).unwrap();
        drop(writer);
        // Act
        let mut reader = SessionHandler::open(&path).unwrap();
        let resumed = reader.load(&budget_load_request(budget)).unwrap();
        let observer = Connection::open(&path).unwrap();
        let stored: Vec<u8> = observer.query_row("SELECT max_mutants FROM runs", [], |row| row.get(0)).unwrap();
        // Assert
        proptest::prop_assert_eq!(resumed_run(resumed).run_id, "budget");
        proptest::prop_assert_eq!(stored, (budget as u64).to_be_bytes());
    }

    #[test]
    fn current_budget_resumes_without_schema_rewrite(budget in 100usize..=usize::MAX) {
        // Arrange
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("current.sqlite3");
        std::fs::copy(repo_root().join("crates/hoimin-cli/tests/golden/sessions/schema-v5-required-budget.sqlite3"), &path).unwrap();
        let observer = Connection::open(&path).unwrap();
        let before = schema_sql(&observer);
        // Act
        let mut handler = SessionHandler::open(&path).unwrap();
        let resumed = handler.load(&budget_load_request(budget)).unwrap();
        let stored: Vec<u8> = observer.query_row("SELECT max_mutants FROM runs", [], |row| row.get(0)).unwrap();
        // Assert
        proptest::prop_assert_eq!(resumed_run(resumed).run_id, "golden-run");
        proptest::prop_assert_eq!(stored, (budget as u64).to_be_bytes());
        proptest::prop_assert_eq!(schema_sql(&observer), before);
        proptest::prop_assert_eq!(user_version(&observer), 5);
    }
}

#[rstest::rstest]
#[case::value_blob_vec_1(Value::Blob(vec![]))]
#[case::value_blob_vec_0_2(Value::Blob(vec![0]))]
#[case::value_blob_vec_0_8_3(Value::Blob(vec![0; 8]))]
#[case::value_blob_vec_0_9_4(Value::Blob(vec![0; 9]))]
#[case::value_blob_vec_255_5(Value::Blob(vec![255]))]
#[case::value_blob_vec_255_9_6(Value::Blob(vec![255; 9]))]
#[case::value_integer_1_7(Value::Integer(1))]
#[case::input_100_8(Value::Text("100".into()))]
#[case::value_real_1_5_9(Value::Real(1.5))]
fn corrupt_persisted_budget_is_rejected_without_repair(
    #[case]
    #[by_ref]
    malformed: &Value,
) {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("corrupt-budget.sqlite");
    let mut handler = SessionHandler::open(&path).unwrap();
    handler.begin(begin_request(1, "corrupt-budget")).unwrap();
    let connection = Connection::open(&path).unwrap();
    connection
        .execute_batch("PRAGMA ignore_check_constraints=ON")
        .unwrap();
    connection
        .execute("UPDATE runs SET max_mutants=?1", [malformed])
        .unwrap();
    let request = LoadSession {
        id: EffectId(2),
        fingerprint: RunFingerprint::from_bytes([1; 32]),
        max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
    };

    let result = handler.load(&request);
    let after: Value = connection
        .query_row("SELECT max_mutants FROM runs", [], |row| row.get(0))
        .unwrap();

    assert_eq!(result.unwrap_err().failure.code(), "session.corrupt");
    assert_eq!(&after, malformed);
}

#[test]
fn lean_resume_budget_cases_match_persistent_selection_and_reuse() {
    #[derive(serde::Deserialize)]
    #[serde(deny_unknown_fields)]
    #[allow(clippy::struct_excessive_bools)] // Exact independent Lean wire contract.
    struct Case {
        schema: u8,
        id: String,
        mode: String,
        old_budget: usize,
        new_budget: usize,
        complete: bool,
        compatible: bool,
        status: String,
        eligible: bool,
        reuse: bool,
    }
    let cases = include_str!("../../../formal/HoiminOracle/corpus/resume-budget.jsonl")
        .lines()
        .map(|line| serde_json::from_str::<Case>(line).unwrap())
        .collect::<Vec<_>>();

    assert_eq!(cases.len(), 108);
    let mut ids = HashSet::new();
    for case in cases {
        assert_eq!(case.schema, 1);
        assert_eq!(
            case.id,
            format!(
                "{}-{}-{}-{}-{}",
                case.old_budget, case.new_budget, case.complete, case.compatible, case.status
            )
        );
        assert!(ids.insert(case.id.clone()));
        assert_eq!(case.mode, "strict");
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("oracle.sqlite");
        let mut handler = SessionHandler::open(&path).unwrap();
        let mut begin = begin_request(1, "oracle");
        begin.max_mutants = std::num::NonZeroUsize::new(case.old_budget).unwrap();
        handler.begin(begin).unwrap();
        let status = [
            ("killed", MutationStatus::Killed),
            ("survived", MutationStatus::Survived),
            ("timeout", MutationStatus::Timeout),
        ]
        .into_iter()
        .find(|(name, _)| *name == case.status)
        .unwrap()
        .1;
        handler
            .persist(&persist_with_status(2, "oracle", "mutant", status))
            .unwrap();
        handler
            .finish(FinishSession {
                id: EffectId(3),
                run_id: "oracle".into(),
                complete: case.complete,
            })
            .unwrap();
        drop(handler);
        let mut handler = SessionHandler::open(&path).unwrap();
        let resumed = handler
            .load(&LoadSession {
                id: EffectId(4),
                fingerprint: RunFingerprint::from_bytes([[2, 1][usize::from(case.compatible)]; 32]),
                max_mutants: std::num::NonZeroUsize::new(case.new_budget).unwrap(),
            })
            .unwrap()
            .outcome;
        let resumed = match resumed {
            SessionLoadOutcome::Resumed(reference) => Some(reference),
            SessionLoadOutcome::Fresh(_) => None,
        };
        assert_eq!(resumed.is_some(), case.eligible);
        let stored = resumed.map(|reference| {
            assert_eq!(reference.run_id, "oracle");
            handler
                .lookup(&lookup_request(5, &reference.run_id, "mutant"))
                .unwrap()
                .result
                .unwrap()
        });
        assert_eq!(
            matches!(resume_policy(stored.as_ref()), ResumeDecision::Reuse(_)),
            case.reuse
        );
        let db = Connection::open(&path).unwrap();
        let budget: Vec<u8> = db
            .query_row("SELECT max_mutants FROM runs", [], |row| row.get(0))
            .unwrap();
        let expected = [case.old_budget, case.new_budget][usize::from(case.eligible)];
        assert_eq!(budget, (expected as u64).to_be_bytes());
    }
}

proptest::proptest! {
    #![proptest_config(proptest::test_runner::Config::with_cases(32))]
    #[test]
    fn persisted_outcome_round_trip_preserves_generated_evidence(
        code in proptest::prelude::any::<i32>(), seconds in proptest::prelude::any::<u64>(),
        nanos in 0u32..1_000_000_000, retained in proptest::prelude::any::<u64>(),
        observed in proptest::prelude::any::<u64>(), close_timeout in proptest::prelude::any::<bool>()) {
        // Arrange
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("session.sqlite3");
        let mut handler = SessionHandler::open(&path).unwrap();
        handler.begin(begin_request(1, "run-1")).unwrap();
        let mut request = persist_request(2, "run-1", "m1");
        request.result.outcome = hoimin_core::MutationOutcome::Executed {
            termination: ProcessTermination::Exit(code),
            output_state: if close_timeout { hoimin_core::ProcessOutputState::CloseTimedOut } else { hoimin_core::ProcessOutputState::Complete },
            output: OutputSpoolRef { token: "property-output".into(), retained, observed },
            elapsed: Duration::new(seconds, nanos),
        };
        // Act
        handler.persist(&request).unwrap();
        let encoded: String = Connection::open(path).unwrap().query_row("SELECT outcome_json FROM results", [], |row| row.get(0)).unwrap();
        let stored: hoimin_core::MutationOutcome = serde_json::from_str(&encoded).unwrap();
        // Assert
        proptest::prop_assert_eq!(stored, request.result.outcome);
    }
}

// This input and its schema12 bytes were frozen before the restoration epoch change.
fn restoration_fingerprint_input() -> FingerprintInput {
    FingerprintInput {
        import_roots: Vec::new(),
        source_roots: Vec::new(),
        includes: Vec::new(),
        excludes: Vec::new(),
        sources: vec![
            SourceHash {
                path: "src/a.py".into(),
                hash: [1; 32],
            },
            SourceHash {
                path: "src/b.py".into(),
                hash: [2; 32],
            },
        ],
        targets: vec![
            TargetSlice {
                path: "src/a.py".into(),
                lines: vec![LineRange { start: 1, end: 3 }],
                symbols: vec!["alpha".to_owned()],
            },
            TargetSlice {
                path: "src/b.py".into(),
                lines: Vec::new(),
                symbols: Vec::new(),
            },
        ],
        operators: vec!["boolean".to_owned(), "binary".to_owned()],
        profile: MutationProfile::Full,
        test_argv: vec![CommandArg::Unix(vec![0xff, 0, b'x'])],
        limits: (&restoration_raw_limits()).try_into().unwrap(),
        resource_mode: ResourceMode::Hard,
        environment: hoimin_core::EnvironmentSnapshot::Untracked,
        worker_environment: None,
        fingerprint_inputs: vec![
            FingerprintInputFile {
                path: "pyproject.toml".into(),
                hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".to_owned(),
            },
            FingerprintInputFile {
                path: "fixtures/case.json".into(),
                hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb".to_owned(),
            },
        ],
    }
}

fn restoration_raw_limits() -> RawRunLimits {
    RawRunLimits {
        mutant_timeout: Some(Duration::from_secs(7)),
        ..RawRunLimits::default()
    }
}

fn frozen_schema_12_fingerprint() -> RunFingerprint {
    RunFingerprint::from_bytes([
        84, 66, 95, 225, 171, 2, 182, 209, 253, 154, 140, 151, 197, 165, 2, 54, 247, 234, 24, 14,
        3, 199, 197, 88, 6, 54, 215, 75, 92, 69, 10, 27,
    ])
}

#[test]
fn baseline_restoration_rejects_and_preserves_schema_12_conclusive_history() {
    // genuine pre-change identity, conclusive result, incomplete finished run.
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut handler = SessionHandler::open(&path).unwrap();
    let mut begin = begin_request(1, "contaminated");
    begin.fingerprint = frozen_schema_12_fingerprint();
    handler.begin(begin).unwrap();

    let mut result = persist_request(2, "contaminated", "false-killed");
    result.result.outcome = hoimin_core::MutationOutcome::Executed {
        termination: ProcessTermination::Exit(1),
        output_state: hoimin_core::ProcessOutputState::Complete,
        output: OutputSpoolRef {
            token: "old-process-output".into(),
            retained: 0,
            observed: 0,
        },
        elapsed: Duration::from_millis(5),
    };
    handler.persist(&result).unwrap();
    handler
        .finish(FinishSession {
            complete: false,
            ..finish_request(3, "contaminated")
        })
        .unwrap();
    let connection = Connection::open(&path).unwrap();
    connection
        .execute("UPDATE fingerprints SET schema_version=12", [])
        .unwrap();
    let before = logical_rows(&connection);

    let failed = handler
        .load(&LoadSession {
            id: EffectId(4),
            fingerprint: hoimin_core::fingerprint(&restoration_fingerprint_input()),
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
        })
        .unwrap_err();

    assert_eq!(failed.failure.code(), "session.resume.incompatible");
    assert_eq!(user_version(&connection), 5);
    assert_eq!(logical_rows(&connection), before);
}

#[test]
fn baseline_restoration_current_conclusive_history_remains_reusable() {
    // Arrange.
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut handler = SessionHandler::open(&path).unwrap();
    let fingerprint = hoimin_core::fingerprint(&restoration_fingerprint_input());
    let mut begin = begin_request(1, "current");
    begin.fingerprint = fingerprint;
    handler.begin(begin).unwrap();
    handler
        .persist(&persist_request(2, "current", "killed"))
        .unwrap();
    handler
        .finish(FinishSession {
            complete: false,
            ..finish_request(3, "current")
        })
        .unwrap();
    // Act.
    let loaded = handler
        .load(&LoadSession {
            id: EffectId(4),
            fingerprint,
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
        })
        .unwrap();
    let stored = handler
        .lookup(&LookupStoredResult {
            id: EffectId(5),
            worker: 0,
            run_id: "current".into(),
            mutant_id: "killed".into(),
        })
        .unwrap();
    // Assert.
    assert_eq!(resumed_run(loaded).run_id, "current");
    assert_eq!(stored.result.unwrap().status, MutationStatus::Killed);
}

#[test]
fn baseline_restoration_completed_schema_12_history_starts_fresh() {
    // Arrange.
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut handler = SessionHandler::open(&path).unwrap();
    let mut begin = begin_request(1, "completed-old");
    begin.fingerprint = frozen_schema_12_fingerprint();
    handler.begin(begin).unwrap();
    handler
        .persist(&persist_request(2, "completed-old", "killed"))
        .unwrap();
    handler.finish(finish_request(3, "completed-old")).unwrap();
    let connection = Connection::open(&path).unwrap();
    connection
        .execute("UPDATE fingerprints SET schema_version=12", [])
        .unwrap();
    let before = logical_rows(&connection);
    // Act.
    let loaded = handler
        .load(&LoadSession {
            id: EffectId(4),
            fingerprint: hoimin_core::fingerprint(&restoration_fingerprint_input()),
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
        })
        .unwrap();
    // Assert.
    assert!(matches!(loaded.outcome, SessionLoadOutcome::Fresh(_)));
    assert_eq!(logical_rows(&connection), before);
}

#[test]
fn baseline_restoration_compatible_current_run_wins_over_newer_old_history() {
    // Arrange.
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("sessions.sqlite3");
    let mut handler = SessionHandler::open(&path).unwrap();
    let fingerprint = hoimin_core::fingerprint(&restoration_fingerprint_input());
    let mut begin = begin_request(1, "current");
    begin.fingerprint = fingerprint;
    handler.begin(begin).unwrap();
    handler
        .persist(&persist_request(2, "current", "killed"))
        .unwrap();
    handler
        .finish(FinishSession {
            complete: false,
            ..finish_request(3, "current")
        })
        .unwrap();
    let mut begin = begin_request(4, "newer-old");
    begin.fingerprint = frozen_schema_12_fingerprint();
    handler.begin(begin).unwrap();
    handler
        .finish(FinishSession {
            complete: false,
            ..finish_request(5, "newer-old")
        })
        .unwrap();
    let connection = Connection::open(&path).unwrap();
    connection
        .execute(
            "UPDATE fingerprints SET schema_version=12 WHERE digest=?1",
            [frozen_schema_12_fingerprint().as_bytes().as_slice()],
        )
        .unwrap();
    // Act.
    let loaded = handler
        .load(&LoadSession {
            id: EffectId(6),
            fingerprint,
            max_mutants: std::num::NonZeroUsize::new(100).unwrap(),
        })
        .unwrap();
    // Assert.
    assert_eq!(resumed_run(loaded).run_id, "current");
}
