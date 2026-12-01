#![cfg_attr(coverage_nightly, feature(coverage_attribute))]
#[path = "support/collecting_writer.rs"]
mod collecting_writer;
#[path = "support/jsonl_report.rs"]
mod jsonl_report;
use collecting_writer::CollectingWriter;

use hoimin_cli::run_with_writers;
use serde_json::Value;

async fn run(args: Vec<String>) -> (i32, Vec<u8>, Vec<u8>) {
    let out = CollectingWriter::default();
    let err = CollectingWriter::default();
    let code = run_with_writers(args, out.clone(), err.clone()).await;
    (code, out.snapshot(), err.snapshot())
}

async fn fixture() -> (tempfile::TempDir, Vec<String>) {
    fixture_named("sample.py").await
}

async fn fixture_named(name: &str) -> (tempfile::TempDir, Vec<String>) {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join(name), "value = 1\n").unwrap();
    let (code, out, err) = run(vec![
        "hoimin".into(),
        "plan".into(),
        "--root".into(),
        dir.path().to_str().unwrap().into(),
        "--file".into(),
        name.into(),
        "--allow-best-effort-memory".into(),
        "--min-free-space".into(),
        "1B".into(),
        "--".into(),
        "must-not-execute".into(),
    ])
    .await;
    assert_eq!(code, 0, "{}", String::from_utf8_lossy(&err));
    let plan = dir.path().join("plan.json");
    std::fs::write(&plan, out).unwrap();
    let args = vec![
        "hoimin".into(),
        "review".into(),
        "list".into(),
        plan.to_str().unwrap().into(),
        "--store".into(),
        dir.path().join("reviews.sqlite3").to_str().unwrap().into(),
    ];
    (dir, args)
}

fn record_args(args: &[String]) -> Vec<String> {
    let plan: Value = serde_json::from_slice(&std::fs::read(&args[3]).unwrap()).unwrap();
    let id = plan["candidates"][0]["id"].as_str().unwrap();
    let mut record = args.to_vec();
    record[2] = "record".into();
    record.extend([
        "--candidate".into(),
        id.into(),
        "--assessment".into(),
        "not_useful".into(),
        "--reason".into(),
        "allowed reorder".into(),
        "--expected-revision".into(),
        "0".into(),
    ]);
    record
}

#[tokio::test]
async fn review_rejects_a_wal_alias_before_decoding_the_report() {
    let (directory, mut args) = fixture().await;
    let report = directory.path().join("malformed.jsonl");
    let wal = directory.path().join("reviews.sqlite3-wal");
    let bytes = jsonl_report::saved_bytes(b"not a JSONL report\n");
    std::fs::write(&report, &bytes).unwrap();
    std::fs::hard_link(&report, &wal).unwrap();
    args.extend(["--report".into(), report.to_str().unwrap().into()]);

    let (alias_code, alias_stdout, alias_stderr) = run(args.clone()).await;
    std::fs::remove_file(wal).unwrap();
    let (parse_code, parse_stdout, parse_stderr) = run(args).await;

    assert_eq!((alias_code, parse_code), (2, 2));
    assert!(alias_stdout.is_empty() && parse_stdout.is_empty());
    assert!(String::from_utf8_lossy(&alias_stderr).contains("store aliases a protected input"));
    assert!(String::from_utf8_lossy(&parse_stderr).contains("could not parse report"));
    assert_eq!(std::fs::read(report).unwrap(), bytes);
    assert!(!directory.path().join("reviews.sqlite3").exists());
}

#[tokio::test]
async fn agent_output_review_defaults_to_json() {
    let (_dir, args) = fixture().await;

    let (code, out, err) = run(args).await;

    assert_eq!(code, 0, "{}", String::from_utf8_lossy(&err));
    let document: Value = serde_json::from_slice(&out).unwrap();
    assert_eq!(document["schema_version"], 2);
    assert!(
        document["candidates"]
            .as_array()
            .unwrap()
            .iter()
            .all(|row| {
                row["applicability"] == "current" && row["execution"]["state"] == "not_loaded"
            })
    );
    assert_ne!(document["candidates"].as_array().unwrap().len(), 0);
}

#[tokio::test]
async fn review_list_without_store_has_no_review_or_execution() {
    let (dir, args) = fixture().await;

    let (code, out, err) = run(args).await;
    let list: Value = serde_json::from_slice(&out).unwrap();

    assert_eq!(code, 0, "{}", String::from_utf8_lossy(&err));
    assert!(!dir.path().join("reviews.sqlite3").exists());
    assert!(list["candidates"][0]["review"].is_null());
    assert_eq!(list["candidates"][0]["execution"]["state"], "not_loaded");
}

#[tokio::test]
async fn review_records_revisions_and_rejects_duplicate_expected_revision() {
    let (_dir, args) = fixture().await;
    let mut record = record_args(&args);
    let before = std::fs::read(&args[3]).unwrap();

    let (record_code, out, err) = run(record.clone()).await;
    let recorded: Value = serde_json::from_slice(&out).unwrap();
    let duplicate_code = run(record.clone()).await.0;
    *record.last_mut().unwrap() = "1".into();
    let next_code = run(record).await.0;
    let (list_code, out, _) = run(args.clone()).await;
    let list: Value = serde_json::from_slice(&out).unwrap();

    assert_eq!(record_code, 0, "{}", String::from_utf8_lossy(&err));
    assert_eq!(recorded["candidates"][0]["review"]["revision"], 1);
    assert_eq!(
        recorded["candidates"][0]["review"]["draft"]["assessment"],
        "not_useful"
    );
    assert_eq!(duplicate_code, 2);
    assert_eq!(next_code, 0);
    assert_eq!(list_code, 0);
    assert_eq!(
        list["candidates"][0]["history"].as_array().unwrap().len(),
        2
    );
    assert_eq!(std::fs::read(&args[3]).unwrap(), before);
}

#[tokio::test]
async fn review_list_excludes_stale_reviews_from_operator_counts() {
    let (dir, args) = fixture().await;
    let (code, _, err) = run(record_args(&args)).await;
    assert_eq!(code, 0, "{}", String::from_utf8_lossy(&err));
    std::fs::write(dir.path().join("sample.py"), "value = 9\n").unwrap();

    let (code, out, err) = run(args).await;
    let stale: Value = serde_json::from_slice(&out).unwrap();

    assert_eq!(code, 0, "{}", String::from_utf8_lossy(&err));
    assert_eq!(stale["candidates"][0]["applicability"], "stale");
    assert!(stale["candidates"][0]["review"].is_null());
    assert!(
        stale["operators"]
            .as_array()
            .unwrap()
            .iter()
            .all(|operator| operator["reviewed"] == 0)
    );
}

#[tokio::test]
async fn review_show_rejects_unknown_candidate() {
    let (_dir, mut args) = fixture().await;
    args[2] = "show".into();
    args.extend(["--candidate".into(), "0".repeat(64)]);

    let (code, _, _) = run(args).await;

    assert_eq!(code, 2);
}

#[tokio::test]
async fn review_output_failure_is_not_duplicate_write() {
    struct BrokenOutput;
    impl std::io::Write for BrokenOutput {
        fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
            Err(std::io::Error::other("blocked output"))
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let (_dir, mut args) = fixture().await;
    let plan: Value = serde_json::from_slice(&std::fs::read(&args[3]).unwrap()).unwrap();
    let id = plan["candidates"][0]["id"].as_str().unwrap();
    args[2] = "record".into();
    args.extend([
        "--candidate".into(),
        id.into(),
        "--assessment".into(),
        "actionable".into(),
        "--reason".into(),
        "missing field".into(),
        "--expected-revision".into(),
        "0".into(),
    ]);
    let errors = CollectingWriter::default();

    let output_failure_code = run_with_writers(args.clone(), BrokenOutput, errors.clone()).await;
    let retry_code = run(args.clone()).await.0;
    args[2] = "show".into();
    args.truncate(8);
    let (_, out, _) = run(args).await;
    let value: Value = serde_json::from_slice(&out).unwrap();

    assert_eq!(output_failure_code, 2);
    assert!(String::from_utf8_lossy(&errors.snapshot()).contains("saved at revision 1"));
    assert_eq!(retry_code, 2);
    assert_eq!(
        value["candidates"][0]["history"].as_array().unwrap().len(),
        1
    );
}

#[rstest::rstest]
#[case::timeout_1("/normalized_config/limits/mutant_timeout", serde_json::json!("Auto"))]
#[case::timeout_2("/normalized_config/limits/mutant_timeout", serde_json::json!({"Fixed": {"secs": 7, "nanos": 0}}))]
#[case::argv_3("/normalized_config/test_argv", serde_json::json!([{"Unix": [112, 121]}]))]
#[case::argv_4("/normalized_config/test_argv", serde_json::json!([{"Windows": [112, 121]}]))]
#[case::operator_5("/normalized_config/operators", serde_json::json!(["type_mapping"]))]
#[tokio::test]
async fn review_rejects_old_enum_names_before_project_work(
    #[case] pointer: &str,
    #[case] old: Value,
) {
    let (dir, args) = fixture().await;
    let mut plan: Value = serde_json::from_slice(&std::fs::read(&args[3]).unwrap()).unwrap();
    *plan.pointer_mut(pointer).unwrap() = old;

    std::fs::write(&args[3], serde_json::to_vec(&plan).unwrap()).unwrap();
    std::fs::remove_file(dir.path().join("sample.py")).unwrap();
    let (code, out, err) = run(args).await;
    assert_eq!(code, 2, "{pointer}");
    assert!(out.is_empty(), "{pointer}");
    let error = String::from_utf8(err).unwrap();
    assert!(error.contains("unknown variant"), "{pointer}: {error}");
    assert!(!dir.path().join("reviews.sqlite3").exists());
}

#[tokio::test]
async fn review_rejects_zero_timeout_before_reading_source_or_creating_store() {
    let (dir, args) = fixture().await;
    let mut plan: Value = serde_json::from_slice(&std::fs::read(&args[3]).unwrap()).unwrap();
    plan["normalized_config"]["limits"]["total_timeout"] =
        serde_json::json!({"secs": 0, "nanos": 0});
    std::fs::write(&args[3], serde_json::to_vec(&plan).unwrap()).unwrap();
    std::fs::remove_file(dir.path().join("sample.py")).unwrap();

    let (code, out, err) = run(args).await;

    assert_eq!(code, 2);
    assert_eq!(out, [] as [u8; 0]);
    let error = String::from_utf8(err).unwrap();
    assert!(
        error.contains("invalid zero or overflowing limit: duration"),
        "{error}"
    );
    assert!(!dir.path().join("reviews.sqlite3").exists());
}

#[tokio::test]
async fn review_record_plan_reference_has_no_run_identity() {
    // Arrange
    let (_dir, args) = fixture().await;

    // Act
    let (code, out, err) = run(record_args(&args)).await;
    let recorded: Value = serde_json::from_slice(&out).unwrap();

    // Assert
    assert_eq!(code, 0, "{}", String::from_utf8_lossy(&err));
    // Assert
    assert!(
        recorded["candidates"][0]["review"]["draft"]["plan"]
            .get("run_id")
            .is_none()
    );
}

#[cfg(unix)]
fn replace_with_fifo(path: &std::path::Path) {
    if path.exists() {
        std::fs::remove_file(path).unwrap();
    }
    let c_path = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()).unwrap();
    // SAFETY: c_path is a valid NUL-terminated fixture path; mkfifo retains no pointer.
    assert_eq!(unsafe { libc::mkfifo(c_path.as_ptr(), 0o600) }, 0);
}

#[cfg(unix)]
struct ReviewChild(Option<std::process::Child>);

#[cfg(unix)]
impl Drop for ReviewChild {
    fn drop(&mut self) {
        if let Some(child) = self.0.as_mut() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

#[cfg(unix)]
fn run_without_fifo_wait(args: &[String], fifo: &std::path::Path) -> (i32, Vec<u8>, Vec<u8>) {
    use std::io::{Read, Seek};
    use std::os::unix::fs::OpenOptionsExt;
    use std::process::Command;
    use std::time::{Duration, Instant};

    // File-backed capture cannot block a successful JSON response on pipe capacity.
    let mut stdout = tempfile::tempfile().unwrap();
    let mut stderr = tempfile::tempfile().unwrap();
    let mut child = ReviewChild(Some(
        Command::new(env!("CARGO_BIN_EXE_hoimin"))
            .args(&args[1..])
            .stdout(stdout.try_clone().unwrap())
            .stderr(stderr.try_clone().unwrap())
            .spawn()
            .unwrap(),
    ));
    let deadline = Instant::now() + Duration::from_secs(2);
    let timed_out = loop {
        if child.0.as_mut().unwrap().try_wait().unwrap().is_some() {
            break false;
        }
        if Instant::now() >= deadline {
            break true;
        }
        std::thread::sleep(Duration::from_millis(10));
    };
    // Release a broken blocking opener, then terminate and reap the process
    // before asserting the deadline. Drop also reaps on an unexpected panic.
    let _rescue = timed_out.then(|| {
        std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(libc::O_NONBLOCK)
            .open(fifo)
            .unwrap()
    });
    if timed_out {
        let _ = child.0.as_mut().unwrap().kill();
    }
    let status = child.0.as_mut().unwrap().wait().unwrap();
    child.0 = None;
    let mut out = Vec::new();
    let mut err = Vec::new();
    stdout.rewind().unwrap();
    stderr.rewind().unwrap();
    stdout.read_to_end(&mut out).unwrap();
    stderr.read_to_end(&mut err).unwrap();
    assert!(
        !timed_out,
        "review waited for a FIFO writer: {}; stdout={}; stderr={}",
        fifo.display(),
        String::from_utf8_lossy(&out),
        String::from_utf8_lossy(&err),
    );
    (status.code().unwrap(), out, err)
}

#[cfg(unix)]
#[tokio::test]
async fn review_fifo_plan_is_rejected_without_waiting_for_a_writer() {
    // Arrange
    let (dir, args) = fixture().await;
    let path = std::path::Path::new(&args[3]);
    replace_with_fifo(path);

    // Act
    let (code, out, err) = run_without_fifo_wait(&args, path);

    // Assert
    assert_eq!(code, 2);
    assert_eq!(out, [] as [u8; 0]);
    assert!(String::from_utf8_lossy(&err).contains("not a file"));
    assert!(!dir.path().join("reviews.sqlite3").exists());
}

#[cfg(unix)]
#[tokio::test]
async fn review_fifo_report_is_rejected_without_waiting_for_a_writer() {
    // Arrange
    let (dir, mut args) = fixture().await;
    let path = dir.path().join("report.json");
    replace_with_fifo(&path);
    args.extend(["--report".into(), path.to_str().unwrap().into()]);

    // Act
    let (code, out, err) = run_without_fifo_wait(&args, &path);

    // Assert
    assert_eq!(code, 2);
    assert_eq!(out, [] as [u8; 0]);
    assert!(String::from_utf8_lossy(&err).contains("not a regular file"));
    assert!(!dir.path().join("reviews.sqlite3").exists());
}

#[cfg(unix)]
#[tokio::test]
async fn review_fifo_source_without_store_is_unavailable_without_waiting() {
    // Arrange
    let (dir, args) = fixture().await;
    let path = dir.path().join("sample.py");
    replace_with_fifo(&path);

    // Act
    let (code, out, err) = run_without_fifo_wait(&args, &path);

    // Assert
    assert_eq!(code, 0, "{}", String::from_utf8_lossy(&err));
    let list: Value = serde_json::from_slice(&out).unwrap();
    assert_eq!(list["candidates"][0]["applicability"], "source_unavailable");
    assert!(!dir.path().join("reviews.sqlite3").exists());
}

#[cfg(unix)]
#[tokio::test]
async fn review_fifo_source_with_store_is_unavailable_without_waiting() {
    // Arrange
    let (dir, args) = fixture().await;
    assert_eq!(run(record_args(&args)).await.0, 0);
    let path = dir.path().join("sample.py");
    replace_with_fifo(&path);

    // Act
    let (code, out, err) = run_without_fifo_wait(&args, &path);

    // Assert
    assert_eq!(code, 0, "{}", String::from_utf8_lossy(&err));
    let list: Value = serde_json::from_slice(&out).unwrap();
    assert_eq!(list["candidates"][0]["applicability"], "source_unavailable");
    assert!(list["candidates"][0]["review"].is_null());
    assert_eq!(
        list["candidates"][0]["history"].as_array().unwrap().len(),
        1
    );
}

#[cfg(unix)]
#[tokio::test]
async fn review_fifo_fingerprint_with_store_does_not_wait_for_a_writer() {
    // Arrange
    let (dir, args) = fixture().await;
    assert_eq!(run(record_args(&args)).await.0, 0);
    let path = dir.path().join("config.toml");
    replace_with_fifo(&path);
    let mut plan: Value = serde_json::from_slice(&std::fs::read(&args[3]).unwrap()).unwrap();
    plan["normalized_config"]["fingerprint_inputs"] = serde_json::json!([{
        "path": "config.toml", "hash": "a".repeat(64)
    }]);
    std::fs::write(&args[3], serde_json::to_vec(&plan).unwrap()).unwrap();

    // Act
    let (code, out, err) = run_without_fifo_wait(&args, &path);

    // Assert
    assert_eq!(code, 0, "{}", String::from_utf8_lossy(&err));
    let list: Value = serde_json::from_slice(&out).unwrap();
    assert_eq!(list["candidates"][0]["applicability"], "current");
    assert_eq!(list["candidates"][0]["review"]["revision"], 1);
}

#[cfg(unix)]
#[tokio::test]
async fn review_accepts_a_symlink_to_a_regular_plan() {
    // Arrange
    let (dir, mut args) = fixture().await;
    let alias = dir.path().join("plan-link.json");
    std::os::unix::fs::symlink(&args[3], &alias).unwrap();
    args[3] = alias.to_str().unwrap().into();

    // Act
    let (code, out, err) = run(args).await;

    // Assert
    assert_eq!(code, 0, "{}", String::from_utf8_lossy(&err));
    let list: Value = serde_json::from_slice(&out).unwrap();
    assert_eq!(list["candidates"][0]["applicability"], "current");
}

#[cfg(unix)]
#[tokio::test]
async fn review_source_symlink_is_unavailable_and_preserves_saved_history() {
    // Arrange
    let (dir, args) = fixture().await;
    assert_eq!(run(record_args(&args)).await.0, 0);
    let source = dir.path().join("sample.py");
    let target = dir.path().join("source-target.py");
    std::fs::rename(&source, &target).unwrap();
    std::os::unix::fs::symlink(&target, &source).unwrap();

    // Act: the symlink cannot authorize a new assessment, even at the right revision.
    let database = dir.path().join("reviews.sqlite3");
    let before = std::fs::read(&database).unwrap();
    let mut record = record_args(&args);
    let revision = record
        .iter()
        .position(|arg| arg == "--expected-revision")
        .unwrap()
        + 1;
    record[revision] = "1".into();
    assert_eq!(run(record).await.0, 2);
    assert_eq!(std::fs::read(&database).unwrap(), before);
    let (code, out, err) = run(args).await;

    // Assert
    assert_eq!(code, 0, "{}", String::from_utf8_lossy(&err));
    let list: Value = serde_json::from_slice(&out).unwrap();
    assert_eq!(list["candidates"][0]["applicability"], "source_unavailable");
    assert_eq!(list["candidates"][0]["review"], Value::Null);
    assert_eq!(list["candidates"][0]["history"][0]["revision"], 1);
}

#[cfg(unix)]
#[tokio::test]
async fn review_store_symlink_is_rejected() {
    // Arrange
    let (dir, args) = fixture().await;
    assert_eq!(run(record_args(&args)).await.0, 0);
    let store = dir.path().join("reviews.sqlite3");
    let target = dir.path().join("store-target.sqlite3");
    std::fs::rename(&store, &target).unwrap();
    std::os::unix::fs::symlink(&target, &store).unwrap();

    // Act
    let (code, out, err) = run(args).await;

    // Assert
    assert_eq!(code, 2);
    assert_eq!(out, [] as [u8; 0]);
    assert!(String::from_utf8_lossy(&err).contains("store must be a regular file, not a symlink"));
}

#[tokio::test]
async fn review_missing_source_with_store_is_unavailable() {
    // Arrange
    let (dir, args) = fixture().await;
    assert_eq!(run(record_args(&args)).await.0, 0);
    std::fs::remove_file(dir.path().join("sample.py")).unwrap();

    // Act
    let (code, out, err) = run(args).await;

    // Assert
    assert_eq!(code, 0, "{}", String::from_utf8_lossy(&err));
    let list: Value = serde_json::from_slice(&out).unwrap();
    assert_eq!(list["candidates"][0]["applicability"], "source_unavailable");
    assert!(list["candidates"][0]["review"].is_null());
    assert_eq!(
        list["candidates"][0]["history"].as_array().unwrap().len(),
        1
    );
}

#[cfg(unix)]
async fn assert_review_projection(name: &str) {
    // Arrange: record one review and derive its ID from the saved plan.
    let (_dir, args) = fixture_named(name).await;
    let plan: Value = serde_json::from_slice(&std::fs::read(&args[3]).unwrap()).unwrap();
    let id = plan["candidates"][0]["id"].as_str().unwrap();
    let mut record = record_args(&args);
    let reason = record.iter().position(|value| value == "--reason").unwrap() + 1;
    record[reason] = "理由\n\t\"quoted\" \\literal".into();
    record.extend(["--evidence".into(), "証拠\n\tsecond".into()]);
    let (code, _, err) = run(record).await;
    assert_eq!(code, 0, "{}", String::from_utf8_lossy(&err));

    let (code, out, err) = run(args).await;

    assert_eq!(code, 0, "{}", String::from_utf8_lossy(&err));
    let document: Value = serde_json::from_slice(&out).unwrap();
    let candidate = &document["candidates"][0];
    assert_eq!(candidate["candidate"]["id"], id);
    assert_eq!(candidate["candidate"]["path"], name);
    assert_eq!(
        candidate["history"][0]["draft"]["reason"],
        "理由\n\t\"quoted\" \\literal"
    );
    assert_eq!(
        candidate["history"][0]["draft"]["evidence"][0],
        "証拠\n\tsecond"
    );
    // JSON escapes external control characters while preserving decoded values.
    let text = String::from_utf8(out).unwrap();
    assert!(
        !text.chars().any(|c| c.is_control() && c != '\n'),
        "{text:?}"
    );
}

#[cfg(unix)]
macro_rules! review_projection_case {
    ($case:ident, $name:expr) => {
        #[tokio::test]
        async fn $case() {
            assert_review_projection($name).await;
        }
    };
}

#[cfg(unix)]
mod review_external_field_projection {
    use super::assert_review_projection;
    review_projection_case!(esc, "sample\x1b[31m.py");
    review_projection_case!(line_controls, "sample\r\n\t.py");
    review_projection_case!(unicode, "日本語🦀.py");
}

macro_rules! closed_report_review {
    ($name:ident, $pointer:literal) => {
        #[tokio::test]
        async fn $name() {
            // Arrange.
            let (dir, mut args) = fixture().await;
            let mut value: Value =
                serde_json::from_str(include_str!("golden/reports/schema-v10-current.json"))
                    .unwrap();
            value["run"]["normalized_config"]["selection"]["root"] = serde_json::json!(dir.path());
            value.pointer_mut($pointer).unwrap()["unexpected"] = 123.into();
            let report = dir.path().join("report.json");
            jsonl_report::write_saved(&report, jsonl_report::to_vec(&value));
            args.extend(["--report".into(), report.to_str().unwrap().into()]);

            // Act.
            let (code, out, err) = run(args).await;

            // Assert.
            assert_eq!(code, 2, "{}", String::from_utf8_lossy(&err));
            assert!(out.is_empty());
            assert!(String::from_utf8_lossy(&err).contains("unknown field `unexpected`"));
        }
    };
}

closed_report_review!(review_rejects_unknown_run, "/run");
closed_report_review!(review_rejects_unknown_baseline, "/baseline");
closed_report_review!(review_rejects_unknown_mutant, "/mutants/0");
closed_report_review!(review_rejects_unknown_summary, "/summary");
closed_report_review!(review_rejects_unknown_candidate, "/mutants/0/candidate");
