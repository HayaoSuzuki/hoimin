#![cfg_attr(coverage_nightly, feature(coverage_attribute))]
#[path = "support/collecting_writer.rs"]
mod collecting_writer;
#[path = "support/jsonl_report.rs"]
mod jsonl_report;
use collecting_writer::CollectingWriter;
use std::ffi::OsString;
use std::path::Path;
use std::time::Duration;

fn run_args(root: &Path, fixed: Option<&str>, code: &str) -> Vec<OsString> {
    let mut args: Vec<OsString> = ["hoimin", "run", "--root"]
        .into_iter()
        .map(Into::into)
        .collect();
    args.push(root.into());
    args.extend(
        [
            "--file",
            "sample.py",
            "--operators",
            "boolean_literal",
            "--max-mutants",
            "1",
            "--min-free-space",
            "1B",
            "--allow-best-effort-memory",
        ]
        .into_iter()
        .map(OsString::from),
    );
    if let Some(value) = fixed {
        args.extend(["--mutant-timeout".into(), value.into()]);
    }
    let python = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .join(if cfg!(windows) {
            ".venv/Scripts/python.exe"
        } else {
            ".venv/bin/python"
        });
    args.extend([
        "--".into(),
        python.into_os_string(),
        "-c".into(),
        code.into(),
    ]);
    args
}

async fn invoke(args: Vec<OsString>) -> (i32, String) {
    let stdout = CollectingWriter::default();
    let stderr = CollectingWriter::default();
    let exit = tokio::time::timeout(
        Duration::from_secs(30),
        hoimin_cli::run_with_writers(args, stdout.clone(), stderr.clone()),
    )
    .await
    .expect("CLI test deadline");
    assert!(
        !stdout.snapshot().is_empty(),
        "{}",
        String::from_utf8_lossy(&stderr.snapshot())
    );
    (exit, String::from_utf8(stdout.snapshot()).unwrap())
}

#[tokio::test]
async fn auto_timeout_is_reported_by_the_public_json_command() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("sample.py"), "x = True\n").unwrap();
    let (exit, text) = invoke(run_args(root.path(), None, "pass")).await;
    let report: serde_json::Value = jsonl_report::from_slice(text.as_bytes()).unwrap();
    assert_eq!(exit, 0);
    assert_eq!(
        report["summary"]["resolved_mutant_timeout"],
        serde_json::json!({"secs":5,"nanos":0})
    );
}

#[tokio::test]
async fn fixed_timeout_is_reported_by_the_public_jsonl_command() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("sample.py"), "x = True\n").unwrap();
    let (exit, text) = invoke(run_args(root.path(), Some("1234"), "pass")).await;
    let report: serde_json::Value = serde_json::from_str(text.lines().last().unwrap()).unwrap();
    assert_eq!(exit, 0);
    assert_eq!(
        report["resolved_mutant_timeout"],
        serde_json::json!({"secs":1,"nanos":234_000_000})
    );
}

async fn assert_failed_baseline_leaves_timeout_unresolved(policy: Option<&str>) {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("sample.py"), "x = True\n").unwrap();
    let (exit, text) = invoke(run_args(root.path(), policy, "raise SystemExit(1)")).await;
    let report: serde_json::Value = jsonl_report::from_slice(text.as_bytes()).unwrap();
    assert_eq!(exit, 3);
    assert_eq!(
        report["baseline"]["termination"],
        serde_json::json!({"Exit":1})
    );
    assert_eq!(
        report["summary"].get("resolved_mutant_timeout"),
        Some(&serde_json::Value::Null)
    );
    assert_eq!(report["mutants"], serde_json::json!([]));
}

#[tokio::test]
async fn failed_baseline_does_not_report_an_auto_timeout_as_resolved() {
    assert_failed_baseline_leaves_timeout_unresolved(None).await;
}

#[tokio::test]
async fn failed_baseline_does_not_report_a_fixed_timeout_as_resolved() {
    assert_failed_baseline_leaves_timeout_unresolved(Some("1234")).await;
}

#[tokio::test]
async fn verify_preserves_sub_millisecond_precision_in_a_saved_fixed_timeout() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("sample.py"), "x = True\n").unwrap();
    let mut args = run_args(root.path(), Some("1234"), "pass");
    args[1] = "plan".into();
    let index = args.iter().position(|arg| arg == "--max-mutants").unwrap();
    args.drain(index..index + 2);
    let (exit, text) = invoke(args).await;
    assert_eq!(exit, 0);
    let manifest = root.path().join("plan.json");
    let mut plan: serde_json::Value = serde_json::from_str(&text).unwrap();
    plan["normalized_config"]["limits"]["mutant_timeout"]["fixed"]["nanos"] = 234_567_891.into();
    std::fs::write(&manifest, serde_json::to_vec(&plan).unwrap()).unwrap();
    let (exit, text) = invoke(vec![
        "hoimin".into(),
        "verify".into(),
        manifest.into_os_string(),
        "--top".into(),
        "1".into(),
    ])
    .await;
    let report: serde_json::Value = jsonl_report::from_slice(text.as_bytes()).unwrap();
    assert_eq!(exit, 0);
    assert_eq!(
        report["summary"]["resolved_mutant_timeout"],
        serde_json::json!({"secs":1,"nanos":234_567_891})
    );
}
