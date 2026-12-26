use std::io::Write as _;
use std::path::Path;
use std::time::Duration;

use hoimin_cli::progress::{ReportReadError, read_report};
use proptest::prelude::*;

const JSONL: &[u8] = include_bytes!("golden/events/schema-v10-current.jsonl");
const MIB: usize = 1024 * 1024;

// A single-segment frame with one raw block, independent of the production encoder.
fn raw_frame(bytes: &[u8]) -> Vec<u8> {
    let len = u32::try_from(bytes.len()).unwrap();
    assert!(len < 128 * 1024);
    let mut frame = vec![0x28, 0xb5, 0x2f, 0xfd, 0xa0];
    frame.extend_from_slice(&len.to_le_bytes());
    frame.extend_from_slice(&((len << 3) | 1).to_le_bytes()[..3]);
    frame.extend_from_slice(bytes);
    frame
}

fn write_report(directory: &Path, name: &str, bytes: &[u8]) -> std::path::PathBuf {
    let path = directory.join(name);
    std::fs::write(&path, bytes).unwrap();
    path
}

#[rstest::rstest]
#[case::normal_suffix("report.jsonl.zst")]
#[case::no_suffix("report")]
#[case::misleading_suffix("report.jsonl")]
fn progress_reads_saved_report_by_frame_magic(#[case] name: &str) {
    // Arrange.
    let directory = tempfile::tempdir().unwrap();
    let path = write_report(directory.path(), name, &raw_frame(JSONL));

    // Act.
    let result = read_report(&path);

    // Assert.
    assert!(result.is_ok(), "{result:?}");
}

#[test]
fn progress_rejects_plain_jsonl_with_a_zstandard_suffix() {
    // Arrange.
    let directory = tempfile::tempdir().unwrap();
    let path = write_report(directory.path(), "report.jsonl.zst", JSONL);

    // Act.
    let result = read_report(&path);

    // Assert.
    assert!(result.is_err(), "{result:?}");
}

#[test]
fn progress_requires_clean_end_after_all_frames() {
    // Arrange.
    let directory = tempfile::tempdir().unwrap();
    let mut archive = raw_frame(JSONL);
    archive.extend_from_slice(&[0x28, 0xb5, 0x2f, 0xfd]);
    let path = write_report(directory.path(), "report.zst", &archive);

    // Act.
    let result = read_report(&path);

    // Assert.
    assert!(result.is_err(), "{result:?}");
}

#[test]
fn progress_rejects_a_malformed_line_before_reading_a_later_header() {
    // Arrange.
    let directory = tempfile::tempdir().unwrap();
    let mut archive = raw_frame(b"x\n");
    archive.extend_from_slice(&[0; 4]);
    let path = write_report(directory.path(), "report.zst", &archive);

    // Act.
    let error = read_report(&path).unwrap_err();

    // Assert.
    assert!(matches!(error, ReportReadError::Parse { .. }), "{error:?}");
}

#[test]
fn progress_rejects_a_bad_checksum_after_the_final_event() {
    // Arrange.
    let directory = tempfile::tempdir().unwrap();
    let mut encoder = zstd::stream::write::Encoder::new(Vec::new(), 3).unwrap();
    encoder.include_checksum(true).unwrap();
    encoder.write_all(JSONL).unwrap();
    let mut archive = encoder.finish().unwrap();
    *archive.last_mut().unwrap() ^= 1;
    let path = write_report(directory.path(), "report.zst", &archive);

    // Act.
    let result = read_report(&path);

    // Assert.
    assert!(result.unwrap_err().to_string().contains("checksum"));
}

fn skippable_frame() -> [u8; 8] {
    [0x50, 0x2a, 0x4d, 0x18, 0, 0, 0, 0]
}

#[rstest::rstest]
#[case::exact_limit(4095, true)]
#[case::one_over(4096, false)]
fn progress_counts_skippable_frames(#[case] skippable: usize, #[case] accepted: bool) {
    // Arrange.
    let directory = tempfile::tempdir().unwrap();
    let mut archive = skippable_frame().repeat(skippable);
    archive.extend(raw_frame(JSONL));
    let path = write_report(directory.path(), "report.zst", &archive);

    // Act.
    let result = read_report(&path);

    // Assert.
    assert_eq!(result.is_ok(), accepted, "{result:?}");
}

#[rstest::rstest]
#[case::window_descriptor(vec![0x28, 0xb5, 0x2f, 0xfd, 0, 0x70])]
#[case::single_segment(vec![0x28, 0xb5, 0x2f, 0xfd, 0xa0, 1, 0, 0x80, 0])]
fn progress_checks_a_later_frame_window_before_decoding(#[case] header: Vec<u8>) {
    // Arrange.
    let directory = tempfile::tempdir().unwrap();
    let mut archive = raw_frame(JSONL);
    archive.extend(header);
    let path = write_report(directory.path(), "report.zst", &archive);

    // Act.
    let result = read_report(&path);

    // Assert.
    assert!(result.unwrap_err().to_string().contains("window limit"));
}

proptest! {
    #[test]
    fn progress_accepts_arbitrary_frame_boundaries(
        first in 0..JSONL.len(),
        second in 0..JSONL.len(),
        skip_between in any::<bool>(),
    ) {
        // Arrange.
        let directory = tempfile::tempdir().unwrap();
        let (first, second) = (first.min(second), first.max(second));
        let mut archive = raw_frame(&JSONL[..first]);
        if skip_between { archive.extend(skippable_frame()); }
        archive.extend(raw_frame(&JSONL[first..second]));
        archive.extend(raw_frame(&JSONL[second..]));
        let path = write_report(directory.path(), "report.zst", &archive);

        // Act.
        let result = read_report(&path);

        // Assert.
        prop_assert!(result.is_ok(), "{result:?}");
    }
}

#[test]
fn whitespace_only_physical_line_counts_towards_line_limit() {
    // Arrange.
    let directory = tempfile::tempdir().unwrap();
    let mut bytes = vec![b' '; 16 * MIB + 1];
    bytes.push(b'\n');
    bytes.extend_from_slice(JSONL);
    let archive = zstd::stream::encode_all(bytes.as_slice(), 0).unwrap();
    let path = write_report(directory.path(), "report.zst", &archive);

    // Act.
    let result = read_report(&path);

    // Assert.
    assert!(
        result
            .unwrap_err()
            .to_string()
            .contains("JSONL line byte limit")
    );
}

#[rstest::rstest]
#[case::exact(62, true)]
#[case::over(63, false)]
fn opaque_config_is_subject_to_nesting_limit(#[case] nested: usize, #[case] accepted: bool) {
    // Arrange.
    let directory = tempfile::tempdir().unwrap();
    let report = std::str::from_utf8(JSONL).unwrap();
    let field = format!("\"opaque\":{}0{},", "[".repeat(nested), "]".repeat(nested));
    let report = report.replacen(
        "\"normalized_config\":{",
        &format!("\"normalized_config\":{{{field}"),
        1,
    );
    let path = write_report(
        directory.path(),
        "report.zst",
        &raw_frame(report.as_bytes()),
    );

    // Act.
    let result = read_report(&path);

    // Assert.
    assert_eq!(result.is_ok(), accepted, "{result:?}");
}

#[test]
fn verify_preview_rejects_report_out_as_an_argument_conflict() {
    // Arrange.
    let args = [
        "hoimin",
        "verify",
        "plan.json",
        "--top",
        "1",
        "--dry-run",
        "--report-out",
        "run.zst",
    ];

    // Act.
    let result = hoimin_cli::cli::parse_from(args);

    // Assert.
    assert!(matches!(
        result,
        Err(hoimin_cli::cli::CliError::Clap(error))
            if error.kind() == clap::error::ErrorKind::ArgumentConflict
    ));
}

fn run_project(root: &Path, report: &Path) -> tokio::process::Command {
    run_project_with_script(root, report, "from calc import add; assert add(2, 3) == 5")
}

fn run_project_with_script(root: &Path, report: &Path, script: &str) -> tokio::process::Command {
    std::fs::write(root.join("calc.py"), "def add(a, b):\n    return a + b\n").unwrap();
    let mut command = project_command(root, "run");
    command.arg("--report-out").arg(report);
    test_argv(&mut command, script);
    command
}

fn test_argv(command: &mut tokio::process::Command, script: &str) {
    let repository = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let python = repository.join(if cfg!(windows) {
        ".venv/Scripts/python.exe"
    } else {
        ".venv/bin/python"
    });
    command.arg("--").arg(python).args(["-c", script]);
}

fn project_command(root: &Path, route: &str) -> tokio::process::Command {
    let mut command = tokio::process::Command::new(env!("CARGO_BIN_EXE_hoimin"));
    command.current_dir(root).args([
        route,
        "--root",
        ".",
        "--file",
        "calc.py",
        "--fingerprint-include",
        "**",
        "--operators",
        "binary_add_sub",
        "--allow-best-effort-memory",
        "--min-free-space",
        "1B",
        "--total-timeout",
        "20000",
    ]);
    command.kill_on_drop(true);
    command
}

async fn execute(command: &mut tokio::process::Command) -> std::process::Output {
    tokio::time::timeout(Duration::from_secs(30), command.output())
        .await
        .unwrap()
        .unwrap()
}

#[tokio::test]
async fn run_saves_the_exact_live_stdout_inside_the_project() {
    // Arrange.
    let root = tempfile::tempdir().unwrap();
    let report = root.path().join("report.zst");
    let mut command = run_project(root.path(), &report);

    // Act.
    let output = tokio::time::timeout(Duration::from_secs(30), command.output())
        .await
        .unwrap()
        .unwrap();

    // Assert.
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        zstd::stream::decode_all(std::fs::File::open(report).unwrap()).unwrap(),
        output.stdout
    );
}

#[tokio::test]
async fn run_rejects_an_existing_report_before_emitting_run_events() {
    // Arrange.
    let root = tempfile::tempdir().unwrap();
    let report = root.path().join("report.zst");
    std::fs::write(&report, b"existing artifact").unwrap();
    let mut command = run_project(root.path(), &report);

    // Act.
    let output = tokio::time::timeout(Duration::from_secs(30), command.output())
        .await
        .unwrap()
        .unwrap();

    // Assert.
    assert_eq!(output.status.code(), Some(2));
    assert_eq!(output.stdout, [] as [u8; 0]);
    assert!(String::from_utf8_lossy(&output.stderr).contains("report destination"));
    assert_eq!(std::fs::read(report).unwrap(), b"existing artifact");
}

#[tokio::test]
async fn late_save_conflict_preserves_the_completed_run_summary() {
    // Arrange. A trusted fixture baseline creates the final entry after admission.
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().join("project");
    std::fs::create_dir(&root).unwrap();
    let report = directory.path().join("report.zst");
    let script = format!(
        "from pathlib import Path; Path({:?}).write_bytes(b'competing file'); from calc import add; assert add(2, 3) == 5",
        report.to_str().unwrap(),
    );
    let mut command = run_project_with_script(&root, &report, &script);

    // Act.
    let output = tokio::time::timeout(Duration::from_secs(30), command.output())
        .await
        .unwrap()
        .unwrap();

    // Assert.
    assert_eq!(output.status.code(), Some(2));
    let summary: serde_json::Value = serde_json::from_str(
        String::from_utf8_lossy(&output.stdout)
            .lines()
            .last()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(summary["kind"], "run_finished");
    assert_eq!(
        summary["exit_code"],
        0,
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(String::from_utf8_lossy(&output.stderr).contains("report.archive.save_failed"));
    assert_eq!(std::fs::read(report).unwrap(), b"competing file");
}

#[rstest::rstest]
#[case::stdout_only(None)]
#[case::archive_requested(Some("close frame"))]
#[tokio::test]
async fn footer_capacity_failure_preserves_the_live_run_summary(#[case] failure: Option<&str>) {
    verify_report_capacity_failure(256, failure).await;
}

#[cfg(unix)]
#[tokio::test]
async fn archive_write_failure_at_run_start_keeps_running_tests() {
    verify_report_capacity_failure(768, Some("write")).await;
}

async fn verify_report_capacity_failure(comment_lines: u32, failure: Option<&str>) {
    use std::fmt::Write as _;

    let root = tempfile::tempdir().unwrap();
    let report = root.path().join("report.zst");
    std::fs::write(
        root.path().join("calc.py"),
        "def add(a, b):\n    return a + b\n",
    )
    .unwrap();
    let mut script = String::from("import sys; sys.dont_write_bytecode = True\n");
    let observe_failed_write = failure == Some("write");
    if observe_failed_write {
        // The first staged write has already been refused when the baseline starts.
        script.push_str(concat!(
            "from pathlib import Path\n",
            "staged = Path(sys.argv[1]).glob('.hoimin-report-*/report.zst')\n",
            "assert [path.stat().st_size for path in staged] == [0]\n",
        ));
    }
    script.push_str("from calc import add; assert add(2, 3) == 5\n");
    // The argument is recorded in the report. Comments grow that record without
    // adding files to the workspace or changing the test outcome.
    for index in 0..comment_lines {
        writeln!(script, "# {}", blake3::hash(&index.to_le_bytes())).unwrap();
    }
    let mut command = project_command(root.path(), "run");
    command.args(["--max-workspace-size", "8KiB"]);
    if failure.is_some() {
        command.arg("--report-out").arg(&report);
    }
    test_argv(&mut command, &script);
    if observe_failed_write {
        command.arg(root.path());
    }

    let output = execute(&mut command).await;

    let stderr = String::from_utf8_lossy(&output.stderr);
    let expected_exit = if failure.is_some() { 2 } else { 0 };
    assert_eq!(output.status.code(), Some(expected_exit), "{stderr}");
    let stdout = String::from_utf8_lossy(&output.stdout);
    if observe_failed_write {
        let first = stdout.lines().next().unwrap();
        assert!(first.len() > 128 * 1024);
        let started: serde_json::Value = serde_json::from_str(first).unwrap();
        assert_eq!(started["kind"], "run_started");
    }
    let summary: serde_json::Value = serde_json::from_str(stdout.lines().last().unwrap()).unwrap();
    assert_eq!(summary["kind"], "run_finished");
    assert_eq!(summary["complete"], true);
    assert_eq!(summary["exit_code"], 0);
    assert_eq!(summary["counts"]["killed"], 1);

    let diagnostic = archive_save_diagnostic(&stderr);
    if let Some(phase) = failure {
        let diagnostic = diagnostic.unwrap_or_else(|| panic!("missing save failure: {stderr}"));
        assert_eq!(diagnostic["run_id"], summary["run_id"]);
        let message = diagnostic["message"].as_str().unwrap();
        assert!(
            message.starts_with(&format!("{phase}: planned owned workspace reaches ")),
            "{message}"
        );
    } else {
        assert!(diagnostic.is_none(), "{stderr}");
    }
    assert!(!report.exists());
    assert!(!std::fs::read_dir(root.path()).unwrap().any(|entry| {
        entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with(".hoimin-report-")
    }));
}

fn archive_save_diagnostic(stderr: &str) -> Option<serde_json::Value> {
    stderr
        .lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .find(|event| event["code"] == "report.archive.save_failed")
}

#[tokio::test]
async fn exhausted_duplicate_attempts_keep_required_comparisons() {
    // Arrange.
    let directory = tempfile::tempdir().unwrap();
    let archive = raw_frame(JSONL);
    let inputs = (0..67)
        .map(|index| write_report(directory.path(), &format!("{index}.zst"), &archive))
        .collect::<Vec<_>>();
    let mut command = tokio::process::Command::new(env!("CARGO_BIN_EXE_hoimin"));
    command.arg("progress").args(inputs).kill_on_drop(true);

    // Act.
    let output = tokio::time::timeout(Duration::from_secs(20), command.output())
        .await
        .unwrap()
        .unwrap();

    // Assert.
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let progress: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(progress["inputs"].as_array().unwrap().len(), 67);
    assert_eq!(
        String::from_utf8_lossy(&output.stderr)
            .matches("identical bytes")
            .count(),
        64
    );
}

async fn verify_and_save_report(
    root: &Path,
    plan_path: &Path,
    report: &Path,
) -> std::process::Output {
    std::fs::create_dir(root).unwrap();
    std::fs::write(root.join("calc.py"), "def add(a, b):\n    return a + b\n").unwrap();
    let mut plan = project_command(root, "plan");
    test_argv(&mut plan, "from calc import add; assert add(2, 3) == 5");
    let planned = execute(&mut plan).await;
    assert!(
        planned.status.success(),
        "{}",
        String::from_utf8_lossy(&planned.stderr)
    );
    std::fs::write(plan_path, planned.stdout).unwrap();
    let mut command = tokio::process::Command::new(env!("CARGO_BIN_EXE_hoimin"));
    command
        .current_dir(root)
        .arg("verify")
        .arg(plan_path)
        .args(["--top", "1", "--report-out"])
        .arg(report)
        .kill_on_drop(true);

    let output = execute(&mut command).await;
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    output
}

#[tokio::test]
async fn verify_publishes_stdout_from_a_trusted_plan() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().join("project");
    let plan = directory.path().join("plan.json");
    let report = directory.path().join("verified.zst");
    let output = verify_and_save_report(&root, &plan, &report).await;

    assert_eq!(
        zstd::stream::decode_all(std::fs::File::open(report).unwrap()).unwrap(),
        output.stdout
    );
}

#[tokio::test]
async fn progress_confirms_decoded_duplicates_and_review_records_stored_bytes() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().join("project");
    let plan_path = directory.path().join("plan.json");
    let report = directory.path().join("verified.zst");
    let output = verify_and_save_report(&root, &plan_path, &report).await;
    let (first, second) = output.stdout.split_at(output.stdout.len() / 2);
    let alternate_bytes = [raw_frame(first), raw_frame(second)].concat();
    let alternate = write_report(directory.path(), "reencoded.zst", &alternate_bytes);
    let original_bytes = std::fs::read(&report).unwrap();
    let paths = [&report, &alternate];
    assert_ne!(original_bytes, alternate_bytes);
    for path in paths {
        assert_eq!(
            zstd::stream::decode_all(std::fs::File::open(path).unwrap()).unwrap(),
            output.stdout
        );
    }

    let mut progress = tokio::process::Command::new(env!("CARGO_BIN_EXE_hoimin"));
    progress.arg("progress").args(paths).kill_on_drop(true);
    let comparison = execute(&mut progress).await;
    let progress_stderr = String::from_utf8_lossy(&comparison.stderr);
    assert!(comparison.status.success(), "{progress_stderr}");
    assert!(
        progress_stderr.contains("identical bytes"),
        "{progress_stderr}"
    );
    let document: serde_json::Value = serde_json::from_slice(&comparison.stdout).unwrap();
    assert_eq!(document["comparisons"][0]["common"], 1);

    let plan: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&plan_path).unwrap()).unwrap();
    let candidate = plan["candidates"][0]["id"].as_str().unwrap();
    let stdout = String::from_utf8_lossy(&output.stdout);
    let started: serde_json::Value = serde_json::from_str(stdout.lines().next().unwrap()).unwrap();
    let store = directory.path().join("reviews.sqlite3");
    for (revision, path) in paths.into_iter().enumerate() {
        let mut record = tokio::process::Command::new(env!("CARGO_BIN_EXE_hoimin"));
        record
            .current_dir(&root)
            .args(["review", "record"])
            .arg(&plan_path)
            .arg("--store")
            .arg(&store)
            .arg("--report")
            .arg(path)
            .args(["--candidate", candidate, "--assessment", "not_useful"])
            .args(["--reason", "checked result", "--expected-revision"])
            .arg(revision.to_string())
            .kill_on_drop(true);
        let recorded = execute(&mut record).await;
        assert!(
            recorded.status.success(),
            "{}",
            String::from_utf8_lossy(&recorded.stderr)
        );
    }

    let mut show = tokio::process::Command::new(env!("CARGO_BIN_EXE_hoimin"));
    show.current_dir(&root)
        .args(["review", "show"])
        .arg(&plan_path)
        .arg("--store")
        .arg(store)
        .args(["--candidate", candidate])
        .kill_on_drop(true);
    let shown = execute(&mut show).await;
    assert!(
        shown.status.success(),
        "{}",
        String::from_utf8_lossy(&shown.stderr)
    );
    let review: serde_json::Value = serde_json::from_slice(&shown.stdout).unwrap();
    let history = review["candidates"][0]["history"].as_array().unwrap();
    assert_eq!(history.len(), 2);
    for (entry, (path, bytes)) in history
        .iter()
        .zip(paths.into_iter().zip([original_bytes, alternate_bytes]))
    {
        let reference = &entry["draft"]["report"];
        assert_eq!(reference["run_id"], started["run_id"]);
        assert_eq!(reference["artifact"]["path"], path.to_str().unwrap());
        assert_eq!(
            reference["artifact"]["content_hash"],
            blake3::hash(&bytes).to_hex().to_string()
        );
    }
    assert_ne!(
        history[0]["draft"]["report"]["artifact"]["content_hash"],
        history[1]["draft"]["report"]["artifact"]["content_hash"]
    );
}

#[rstest::rstest]
#[case::stdout_only(false, 4)]
#[case::archive_save_failed(true, 2)]
#[tokio::test]
async fn resume_saves_the_invocations_complete_emitted_stream(
    #[case] fail_initial_save: bool,
    #[case] initial_exit: i32,
) {
    // Arrange.
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().join("project");
    std::fs::create_dir(&root).unwrap();
    std::fs::write(root.join("calc.py"), "first = 2 + 3\nsecond = 4 + 5\n").unwrap();
    let session = directory.path().join("session.sqlite3");
    let observation = directory.path().join("executed.txt");
    let conflicting_report = directory.path().join("initial.zst");
    let script = concat!(
        "import sys\n",
        "sys.dont_write_bytecode = True\n",
        "from pathlib import Path\n",
        "from calc import first, second\n",
        "with Path(sys.argv[1]).open('a') as observed:\n",
        "    print(first, second, file=observed)\n",
        "if len(sys.argv) > 2:\n",
        "    Path(sys.argv[2]).write_bytes(b'competing report')\n",
        "assert (first, second) == (5, 9)\n",
    );
    let add_test_argv = |command: &mut tokio::process::Command| {
        test_argv(command, script);
        command.arg(&observation);
        if fail_initial_save {
            command.arg(&conflicting_report);
        }
    };
    let mut first = project_command(&root, "run");
    first
        .arg("--session")
        .arg(&session)
        .args(["--max-mutants", "1"]);
    if fail_initial_save {
        first.arg("--report-out").arg(&conflicting_report);
    }
    add_test_argv(&mut first);
    let incomplete = execute(&mut first).await;
    let initial_stderr = String::from_utf8_lossy(&incomplete.stderr);
    assert_eq!(
        incomplete.status.code(),
        Some(initial_exit),
        "{initial_stderr}"
    );
    if fail_initial_save {
        let diagnostic = archive_save_diagnostic(&initial_stderr).unwrap();
        let message = diagnostic["message"].as_str().unwrap();
        assert!(message.starts_with("publish: "), "{message}");
        assert_eq!(
            std::fs::read(&conflicting_report).unwrap(),
            b"competing report"
        );
    }
    let initial_stdout = String::from_utf8_lossy(&incomplete.stdout);
    let initial_summary: serde_json::Value =
        serde_json::from_str(initial_stdout.lines().last().unwrap()).unwrap();
    assert_eq!(initial_summary["kind"], "run_finished");
    assert_eq!(initial_summary["exit_code"], 4);
    assert_eq!(initial_summary["complete"], false);
    let run_id = initial_summary["run_id"].as_str().unwrap();
    assert_eq!(session_run_state(&session, run_id), (1, false, 1));
    assert_eq!(
        std::fs::read_to_string(&observation)
            .unwrap()
            .lines()
            .count(),
        2
    );

    let report = directory.path().join("resumed.zst");
    let mut resumed = project_command(&root, "run");
    resumed
        .arg("--session")
        .arg(&session)
        .args(["--resume", "--max-mutants", "2", "--report-out"])
        .arg(&report);
    add_test_argv(&mut resumed);

    // Act.
    let output = execute(&mut resumed).await;

    // Assert.
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout = String::from_utf8_lossy(&output.stdout);
    let first: serde_json::Value = serde_json::from_str(stdout.lines().next().unwrap()).unwrap();
    assert_eq!(first["resume"]["status"], "resumed");
    assert_eq!(first["run_id"], run_id);
    assert_eq!(session_run_state(&session, run_id), (1, true, 2));
    let executions = std::fs::read_to_string(observation).unwrap();
    let mut executions: Vec<_> = executions.lines().collect();
    executions.sort_unstable();
    assert_eq!(executions, ["-1 9", "5 -1", "5 9", "5 9"]);
    assert_eq!(
        zstd::stream::decode_all(std::fs::File::open(report).unwrap()).unwrap(),
        output.stdout
    );
}

fn session_run_state(session: &Path, run_id: &str) -> (i64, bool, usize) {
    let database =
        rusqlite::Connection::open_with_flags(session, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
            .unwrap();
    let (run_count, complete) = database
        .query_row(
            "SELECT (SELECT COUNT(*) FROM runs), complete FROM runs WHERE run_id = ?1",
            [run_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    let killed = database
        .prepare("SELECT outcome_json FROM results WHERE run_id = ?1")
        .unwrap()
        .query_map([run_id], |row| row.get::<_, String>(0))
        .unwrap()
        .map(|json| serde_json::from_str::<hoimin_core::MutationOutcome>(&json.unwrap()).unwrap())
        .filter(|outcome| outcome.status() == hoimin_core::MutationStatus::Killed)
        .count();
    (run_count, complete, killed)
}
