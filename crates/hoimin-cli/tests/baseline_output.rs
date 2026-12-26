#![cfg_attr(coverage_nightly, feature(coverage_attribute))]
#[path = "support/jsonl_report.rs"]
mod jsonl_report;
use std::path::{Path, PathBuf};
use std::time::Duration;

fn python() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .join(if cfg!(windows) {
            ".venv/Scripts/python.exe"
        } else {
            ".venv/bin/python"
        })
}

async fn run(root: &Path, script: &str, extra: &[&str]) -> std::process::Output {
    tokio::time::timeout(
        Duration::from_secs(20),
        tokio::process::Command::new(env!("CARGO_BIN_EXE_hoimin"))
            .args(["run", "--root"])
            .arg(root)
            .args([
                "--file",
                "case.py",
                "--allow-best-effort-memory",
                "--min-free-space",
                "1B",
                "--total-timeout",
                "5000",
            ])
            .args(extra)
            .arg("--")
            .arg(python())
            .args(["-B", "-c", script])
            .kill_on_drop(true)
            .output(),
    )
    .await
    .expect("CLI deadline")
    .unwrap()
}

fn diagnostics(output: &std::process::Output) -> String {
    let stderr = String::from_utf8(output.stderr.clone()).unwrap();
    stderr
        .lines()
        .map(|line| {
            let event: serde_json::Value = serde_json::from_str(line).unwrap();
            assert_eq!(event["kind"], "diagnostic");
            assert!(event["run_id"].as_str().is_some_and(|id| !id.is_empty()));
            event["message"].as_str().unwrap().to_owned()
        })
        .collect::<Vec<_>>()
        .join("\n")
}

#[tokio::test]
async fn failed_baseline_logs_reach_jsonl_before_clean_cleanup() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("case.py"), "value = 1 + 2\n").unwrap();
    let script = "import sys; print('AUDIT_BASELINE_STDOUT', flush=True); print('AUDIT_BASELINE_STDERR', file=sys.stderr, flush=True); raise SystemExit(7)";
    let output = run(root.path(), script, &[]).await;
    assert_eq!(
        output.status.code(),
        Some(3),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let logs = diagnostics(&output);
    assert!(logs.contains("AUDIT_BASELINE_STDOUT"), "{logs}");
    assert!(logs.contains("AUDIT_BASELINE_STDERR"), "{logs}");
    assert!(logs.contains("truncated=false"), "{logs}");
    let report: serde_json::Value = jsonl_report::from_slice(&output.stdout).unwrap();
    assert_eq!(report["baseline"]["termination"]["Exit"], 7);
    assert!(
        report["summary"]["disk"]["cleanup"]
            .as_array()
            .unwrap()
            .iter()
            .any(|record| record["root_id"] == "execution" && record["status"] == "clean")
    );
    let last: serde_json::Value = serde_json::from_slice(
        output
            .stdout
            .split(|byte| *byte == b'\n')
            .rfind(|line| !line.is_empty())
            .unwrap(),
    )
    .unwrap();
    assert_eq!(last["kind"], "run_finished");
}

#[tokio::test]
async fn baseline_output_retains_tail_and_decodes_split_unicode_and_invalid_bytes() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("case.py"), "value = 1 + 2\n").unwrap();
    let output = run(
        root.path(),
        "import os; os.write(1, b'PREFIX12345678'); raise SystemExit(1)",
        &["--max-output", "8B"],
    )
    .await;
    assert_eq!(output.status.code(), Some(3));
    let logs = diagnostics(&output);
    assert!(
        logs.contains("retained=8 observed=14 truncated=true"),
        "{logs}"
    );
    assert!(logs.contains("12345678"));
    assert!(!logs.contains("PREFIX"));
    let output = run(root.path(), "import os; os.write(1, b'x'*16383 + '🦀'.encode() + b'TAIL\\xff\\x1b\\xf0\\x9f'); raise SystemExit(1)", &["--max-output", "64KiB"]).await;
    assert_eq!(output.status.code(), Some(3));
    let logs = diagnostics(&output);
    assert_eq!(logs.matches('\u{1f980}').count(), 1);
    assert_eq!(
        logs.matches('\u{fffd}').count(),
        2,
        "invalid byte and incomplete EOF scalar should be replaced"
    );
    assert!(logs.contains("TAIL"));
    assert!(
        !logs.contains('\u{1b}'),
        "terminal controls must be escaped"
    );
    assert!(logs.contains("\\u{1b}"));
}

#[tokio::test]
async fn truncated_baseline_reports_raw_offsets_across_lossy_and_split_scalars() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("case.py"), "value = 1 + 2\n").unwrap();
    let marker = "\n[... hoimin output truncated ...]\n";
    let filler = 16 * 1024 - 3 - marker.len() - 2;
    // The marker overwrites the lead of a valid two-byte scalar. The crab
    // straddles the normal 16 KiB read boundary and EOF ends mid-scalar.
    let script = format!(
        r"import sys; sys.stdout.buffer.write(b'DISCARD' + b'!'*{} + b'\xc2\x80\x1b' + b'x'*{filler} + b'\xf0\x9f\xa6\x80TAIL\xe2\x82'); raise SystemExit(1)",
        marker.len() - 1
    );
    let output = run(root.path(), &script, &["--max-output", "16391B"]).await;
    assert_eq!(output.status.code(), Some(3));
    let report: serde_json::Value = jsonl_report::from_slice(&output.stdout).unwrap();
    let spool = &report["baseline"]["output"];
    assert_eq!(spool["observed"], 16398);
    assert_eq!(spool["retained"], 16391);
    let token = spool["token"].as_str().unwrap();
    let mut messages = Vec::new();
    for line in std::str::from_utf8(&output.stderr).unwrap().lines() {
        let item: serde_json::Value = serde_json::from_str(line).unwrap();
        if item["code"] == "baseline.output" {
            messages.push(item["message"].as_str().unwrap().to_owned());
        }
    }
    assert!(messages[0].contains("retained=16391 observed=16398 truncated=true"));
    assert!(messages.len() >= 3);
    // Short reads may move record boundaries. Each displayed unit is
    // charged its width in the retained file, including both replacements.
    let mut units = marker
        .as_bytes()
        .chunks(1)
        .map(|byte| (std::str::from_utf8(byte).unwrap(), 1))
        .chain([("\u{fffd}", 1), ("\\u{1b}", 1)])
        .chain(std::iter::repeat_n(("x", 1), filler))
        .chain([
            ("🦀", 4),
            ("T", 1),
            ("A", 1),
            ("I", 1),
            ("L", 1),
            ("\u{fffd}", 2),
        ]);
    let mut offset = 0;
    for message in &messages[1..] {
        let mut body = message
            .strip_prefix(&format!("baseline token={token} offset={offset}:\n"))
            .unwrap();
        assert_ne!(body, "");
        while !body.is_empty() {
            let (unit, width) = units.next().unwrap();
            body = body
                .strip_prefix(unit)
                .unwrap_or_else(|| panic!("unexpected byte at {offset}"));
            offset += width;
        }
    }
    assert_eq!(offset, 16391);
    assert_eq!(units.next(), None);
}

#[tokio::test]
async fn timed_out_baseline_exports_logs_and_success_is_quiet() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("case.py"), "value = 1 + 2\n").unwrap();
    let output = run(
        root.path(),
        "import time; print('BASELINE_TIMEOUT_LOG', flush=True); time.sleep(20)",
        &["--baseline-timeout", "1000"],
    )
    .await;
    assert_eq!(
        output.status.code(),
        Some(3),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(diagnostics(&output).contains("BASELINE_TIMEOUT_LOG"));
    let report: serde_json::Value = jsonl_report::from_slice(&output.stdout).unwrap();
    assert_eq!(report["baseline"]["termination"], "Timeout");
    let output = run(root.path(), "print('SUCCESS_LOG')", &[]).await;
    assert_eq!(output.status.code(), Some(0));
    assert!(!diagnostics(&output).contains("baseline.output"));
    assert!(!String::from_utf8_lossy(&output.stderr).contains("SUCCESS_LOG"));
}

#[tokio::test]
async fn verify_failed_baseline_exports_logs_before_cleanup() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("case.py"), "value = 1 + 2\n").unwrap();
    let plan = tokio::time::timeout(
        Duration::from_secs(20),
        tokio::process::Command::new(env!("CARGO_BIN_EXE_hoimin"))
            .args(["plan", "--root"])
            .arg(root.path())
            .args([
                "--file",
                "case.py",
                "--allow-best-effort-memory",
                "--min-free-space",
                "1B",
                "--total-timeout",
                "5000",
                "--",
            ])
            .arg(python())
            .args([
                "-B",
                "-c",
                "print('VERIFY_BASELINE_LOG'); raise SystemExit(7)",
            ])
            .kill_on_drop(true)
            .output(),
    )
    .await
    .expect("plan deadline")
    .unwrap();
    assert!(
        plan.status.success(),
        "{}",
        String::from_utf8_lossy(&plan.stderr)
    );
    let path = root.path().join("plan.json");
    std::fs::write(&path, plan.stdout).unwrap();
    let output = tokio::time::timeout(
        Duration::from_secs(20),
        tokio::process::Command::new(env!("CARGO_BIN_EXE_hoimin"))
            .arg("verify")
            .arg(path)
            .args(["--top", "1"])
            .kill_on_drop(true)
            .output(),
    )
    .await
    .expect("verify deadline")
    .unwrap();
    assert_eq!(output.status.code(), Some(3));
    assert!(diagnostics(&output).contains("VERIFY_BASELINE_LOG"));
    let report: serde_json::Value = jsonl_report::from_slice(&output.stdout).unwrap();
    assert_eq!(report["baseline"]["termination"]["Exit"], 7);
}
