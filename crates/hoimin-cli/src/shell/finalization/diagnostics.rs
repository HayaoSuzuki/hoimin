//! Exercise the generated diagnostic cases through owned report writers.
#[cfg(unix)]
mod summary;

use std::io::{self, Write};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use super::{
    DisposalIssue, DisposalStatus, EnvironmentIssue, EnvironmentReport, FinalOutcome,
    ReportDelivery,
};
use crate::report::ReportHandler;
use crate::shell::{ExecutionFinalization, ShutdownBudget, ShutdownCause};
use hoimin_core::{
    CleanupFinished, Diagnostic, ENVIRONMENT_DESTROY_CODE, EffectId, EmitOutput, OutputEmitted,
    OutputEvent, RunEvent,
};
use serde_json::Value;

fn cases() -> impl Iterator<Item = Value> {
    include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../formal/HoiminOracle/corpus/environment-disposal.jsonl"
    ))
    .lines()
    .map(|line| serde_json::from_str::<Value>(line).unwrap())
    .filter(|row| row["mode"] == "internal-fixture")
}

#[derive(Default)]
struct Writer {
    response: String,
    events: Arc<Mutex<Vec<Value>>>,
    fail_flush: bool,
    gate: Option<(
        tokio::sync::oneshot::Sender<()>,
        std::sync::mpsc::Receiver<()>,
    )>,
}

impl Write for Writer {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let event: Value = serde_json::from_slice(bytes)?;
        let destroy = event["code"] == ENVIRONMENT_DESTROY_CODE;
        self.events.lock().unwrap().push(event);
        if destroy {
            self.fail_flush = self.response == "flush_error";
            if self.response == "write_error" {
                return Err(io::Error::other("diagnostic write rejected"));
            }
        }
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        if let Some((entered, release)) = self.gate.take() {
            entered.send(()).unwrap();
            release
                .recv_timeout(Duration::from_secs(5))
                .map_err(io::Error::other)?;
        }
        if std::mem::take(&mut self.fail_flush) {
            return Err(io::Error::other("diagnostic flush rejected"));
        }
        Ok(())
    }
}

#[cfg(unix)]
fn project(
    dir: &std::path::Path,
    row: &Value,
) -> hoimin_core::RunConfig<hoimin_core::EnvironmentRequest> {
    let root = dir.join("project");
    std::fs::create_dir(&root).unwrap();
    std::fs::write(root.join("calc.py"), "def add(a, b): return a + b\n").unwrap();
    std::fs::write(
        root.join("destroy.sh"),
        format!(
            "echo \"$HOIMIN_ENVIRONMENT_ID\" >> ../destroyed\nexit {}\n",
            row["destroy"]
        ),
    )
    .unwrap();
    let reset = if row["cancel"] == true {
        "touch ../resetting\nexec sleep 30\n"
    } else {
        "exit 0\n"
    };
    std::fs::write(root.join("reset.sh"), reset).unwrap();
    std::fs::write(
        root.join("pyproject.toml"),
        r#"
[tool.hoimin.environments.database]
inputs = ["destroy.sh", "reset.sh"]
timeout = "10s"
create = ["/usr/bin/true"]
reset = ["/bin/sh", "reset.sh"]
destroy = ["/bin/sh", "destroy.sh"]
"#,
    )
    .unwrap();
    crate::cli::parse_config_from([
        "hoimin",
        "run",
        "--root",
        root.to_str().unwrap(),
        "--file",
        "calc.py",
        "--operators",
        "binary_add_sub",
        "--jobs",
        "1",
        "--allow-best-effort-memory",
        "--environment",
        "database",
        "--",
        "/usr/bin/true",
    ])
    .unwrap()
}

#[cfg(unix)]
async fn execute(
    row: &Value,
    dir: &std::path::Path,
    control: &crate::shell::RunControl,
    stdout: impl Write + Send + 'static,
    writer: Writer,
) -> super::RunCompletion {
    let config = project(dir, row);
    let archive = (row["archive"] == true).then(|| dir.join("run.jsonl.zst"));
    let mut run = Box::pin(crate::shell::run_loop_with_report_control(
        config,
        stdout,
        writer,
        control.clone(),
        archive,
    ));
    if row["cancel"] == true {
        let ready = dir.join("resetting");
        tokio::select! {
            result = &mut run => panic!("run ended before reset: {result:?}"),
            () = async {
                while !ready.exists() {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            } => control.cancel(),
        }
    }
    run.await
}

#[cfg(unix)]
async fn observe_run(row: &Value) -> i32 {
    let dir = tempfile::tempdir().unwrap();
    let control = crate::shell::RunControl::new();
    let archive = (row["archive"] == true).then(|| dir.path().join("run.jsonl.zst"));
    let writer = Writer {
        response: row["writer"].as_str().unwrap().into(),
        ..Writer::default()
    };
    let observed = Arc::clone(&writer.events);
    let completion = execute(row, dir.path(), &control, io::sink(), writer).await;
    let code = completion.exit_code;
    let result = completion.into_result();
    assert_eq!(row["libraryError"], result.is_err(), "{row}");
    let ids = std::fs::read_to_string(dir.path().join("destroyed")).unwrap();
    assert_eq!(ids.lines().count(), 1);
    let message = format!(
        "environment.destroy for {}: Exit(75), output Complete",
        ids.trim()
    );
    let events = observed.lock().unwrap();
    let attempts: Vec<_> = events
        .iter()
        .filter(|e| e["code"] == ENVIRONMENT_DESTROY_CODE)
        .collect();
    assert_eq!(row["writes"], attempts.len());
    if let Some(event) = attempts.first() {
        assert_eq!(event["message"], message);
    }
    let failures: Vec<_> = events
        .iter()
        .filter(|e| e["code"] == "run.finalization.failed")
        .collect();
    if row["retained"] == true {
        assert_eq!(failures.len(), 1, "{row}: {events:?}");
        assert_eq!(failures[0]["message"], message);
        assert_eq!(result.as_ref().unwrap_err(), &message);
    } else {
        assert_eq!(failures, [] as [&Value; 0]);
    }
    if let Some(path) = archive {
        assert_eq!(
            path.exists(),
            row["cancel"] == false && row["retained"] == false,
            "{row}: {events:?}"
        );
    }
    code
}

#[cfg(unix)]
#[tokio::test]
async fn cancellation_and_disposal_match_lean() {
    let mut mismatches = Vec::new();
    let mut count = 0;
    for row in cases().filter(|r| r["finalization"] == "shell") {
        let code = tokio::time::timeout(Duration::from_secs(20), observe_run(&row))
            .await
            .expect("fixture did not reach shutdown");
        if row["exit"] != code {
            mismatches.push((row, code));
        }
        count += 1;
    }
    assert_eq!(count, 16);
    assert_eq!(mismatches, [] as [(Value, i32); 0]);
}

fn budget(grace: Duration) -> ShutdownBudget {
    ShutdownBudget::after_observation_with_grace(
        ShutdownCause::Failure,
        tokio::time::Instant::now(),
        grace,
    )
}

fn issues() -> Vec<EnvironmentIssue> {
    vec![EnvironmentIssue {
        id: "h1".into(),
        kind: DisposalIssue::Failed(75),
    }]
}

// Feed the three locked observations before the first write. Worker
// order is h2, h1. A successful peer disappears from later snapshots.
fn refreshed_batch(row: &Value) -> EnvironmentReport {
    let issue = |id: &str, kind| EnvironmentIssue {
        id: id.to_owned(),
        kind,
    };
    let inputs = [
        vec![
            issue("h2", DisposalIssue::AwaitingReceipt),
            issue("h1", DisposalIssue::AwaitingReceipt),
        ],
        vec![issue("h1", DisposalIssue::Deferred)],
        if row["pending"] == true {
            issues()
        } else {
            vec![]
        },
    ];
    let messages = row["snapshots"].as_array().unwrap();
    assert_eq!(messages.len(), inputs.len());
    let mut batch = EnvironmentReport::default();
    for (snapshot, expected) in inputs.into_iter().zip(messages) {
        batch.snapshot(snapshot);
        match &batch {
            EnvironmentReport::Empty => assert!(expected.is_null(), "{row}"),
            EnvironmentReport::Pending(text) => assert_eq!(expected, text.as_str(), "{row}"),
            _ => panic!("snapshot dispatched before begin: {row}"),
        }
    }
    batch
}

fn diagnostic(id: EffectId, message: &str) -> EmitOutput {
    EmitOutput {
        id,
        event: OutputEvent::Diagnostic(Diagnostic::new(
            "run",
            id.0,
            "error",
            ENVIRONMENT_DESTROY_CODE,
            message,
        )),
    }
}

#[tokio::test]
async fn disposal_routing_matches_lean() {
    let mut count = 0;
    for row in cases().filter(|r| r["route"].is_string()) {
        let mut batch = refreshed_batch(&row);
        let response = row["response"].as_str().unwrap();
        let lost = matches!(response, "unrelated" | "dropped");
        let (entered, ready) = tokio::sync::oneshot::channel();
        let (release, wait) = std::sync::mpsc::channel();
        let writer = Writer {
            response: response.to_owned(),
            gate: lost.then_some((entered, wait)),
            ..Writer::default()
        };
        let observed = Arc::clone(&writer.events);
        let mut report = ReportDelivery::new(ReportHandler::new(io::sink(), writer), Arc::new(()));
        let inner = row["receipt"] == true;
        let id = EffectId(if inner { 1 } else { u64::MAX });
        let message = "environment.destroy for h1: Exit(75), output Complete";
        let prepared = if inner {
            match batch.cleanup_event(RunEvent::CleanupFinished(CleanupFinished {
                id: EffectId(0),
                released_reservations: vec![],
            })) {
                RunEvent::EnvironmentCleanupFailed { message, .. } => Some(message),
                RunEvent::CleanupFinished(_) => None,
                _ => unreachable!(),
            }
        } else {
            None
        };
        let dispatch = async {
            if let Some(text) = prepared {
                let request = diagnostic(id, &text);
                let delivered = batch.emit(&mut report, request).await;
                assert_eq!(delivered.is_ok(), response == "success");
                batch.snapshot(issues());
            } else if lost {
                let mut output =
                    report.final_diagnostics("run", budget(Duration::from_secs(5)).deadline());
                batch.finish(&mut output).await;
            }
        };
        if lost {
            // Drop the actual waiter during flush, then join the writer.
            // A subsequent flush has no receipt for the original effect.
            tokio::select! {
                () = dispatch => panic!("returned before flush was released"),
                entered = ready => entered.unwrap(),
            }
            release.send(()).unwrap();
            report.flush().await.unwrap();
            if response == "unrelated" {
                batch.acknowledge(&OutputEmitted { id: EffectId(3) });
            }
            batch.snapshot(vec![]);
        } else {
            dispatch.await;
        }
        let mut output = report.final_diagnostics("run", budget(Duration::from_secs(5)).deadline());
        let result = batch.finish(&mut output).await;
        output.finish().await;
        if row["pending"] == true {
            let duplicate = diagnostic(EffectId(2), message);
            assert!(batch.emit(&mut report, duplicate).await.is_err());
        }
        let attempts = observed.lock().unwrap();
        assert_eq!(row["writes"], attempts.len(), "{row}");
        if let Some(event) = attempts.first() {
            assert_eq!(event["code"], ENVIRONMENT_DESTROY_CODE);
            assert_eq!(event["message"], message);
        }
        let actual = match result {
            DisposalStatus::Clean => "silent",
            DisposalStatus::Reported if inner => "inner",
            DisposalStatus::Reported => "outer",
            DisposalStatus::Unconfirmed(details) => {
                assert_eq!(details, message);
                "retained"
            }
        };
        assert_eq!(row["route"], actual, "{row}");
        count += 1;
    }
    assert_eq!(count, 12);
}

#[tokio::test]
async fn expired_budget_preserves_primary_and_unsent_ids() {
    let mut batch = EnvironmentReport::default();
    batch.snapshot(issues());
    let mut report = ReportDelivery::new(ReportHandler::new(io::sink(), io::sink()), Arc::new(()));
    let mut outcome = FinalOutcome::default();
    outcome.fail("primary".into());
    let mut output = report.final_diagnostics("run", budget(Duration::ZERO).deadline());
    outcome.disposal(batch.finish(&mut output).await);
    output.finish().await;
    assert_eq!(
        outcome.complete().into_result().unwrap_err(),
        "primary; environment.destroy for h1: Exit(75), output Complete"
    );
}

#[test]
fn deferral_counts_match_lean() {
    let mut count = 0;
    for row in cases().filter(|r| r["deferrals"].is_number()) {
        let mut progress = ExecutionFinalization::new().unwrap();
        if row["cleaned"] == true {
            use hoimin_core::disk::{DiskCleanupOutcome, DiskLifecycleEvent, DiskRootId};
            for event in [
                DiskLifecycleEvent::ProcessDrainSucceeded,
                DiskLifecycleEvent::OutputDrainSucceeded,
                DiskLifecycleEvent::MonitorJoinSucceeded,
                DiskLifecycleEvent::ReportSucceeded,
                DiskLifecycleEvent::CleanupRequested {
                    root: DiskRootId::Delivery,
                },
                DiskLifecycleEvent::CleanupCompleted {
                    root: DiskRootId::Delivery,
                    outcome: DiskCleanupOutcome::Clean,
                },
            ] {
                assert!(progress.apply(event));
            }
        }
        let reasons: Vec<_> = ["inner", "outer"]
            .into_iter()
            .filter(|&key| row[key] == true)
            .filter_map(|_| progress.defer_for_quiescence())
            .collect();
        assert_eq!(row["deferrals"], reasons.len(), "{row}");
        count += 1;
    }
    assert_eq!(count, 6);
}

#[test]
fn final_outcome_matches_lean() {
    let mut differences = Vec::new();
    let mut count = 0;
    for row in cases().filter(|r| r["finalization"] == "composition") {
        let policy = hoimin_core::ExitPolicy {
            interrupted: row["primary"] == 130,
            infrastructure_error: row["primary"] == 2,
            incomplete: row["primary"] == 4,
            baseline_failed: row["primary"] == 3,
        };
        for refresh in row["refresh"].as_array().unwrap() {
            let mut outcome = FinalOutcome::default();
            outcome.observe_machine(policy);
            let archive: Option<i32> = serde_json::from_value(row["archive"].clone()).unwrap();
            outcome.archive(archive.map(super::ArchiveFailure::from_expected_exit));
            if row["close"] == true {
                outcome.fail("close".into());
            }
            if row["lost"] == true {
                outcome.disposal(DisposalStatus::Unconfirmed("id".into()));
            }
            if row["reported"] == true {
                outcome.disposal(DisposalStatus::Reported);
            }
            if refresh.as_bool().unwrap() {
                outcome.observe_machine(policy);
            }
            assert_eq!(row["details"], serde_json::json!(outcome.errors), "{row}");
            let completion = outcome.complete();
            if row["exit"] != completion.exit_code {
                differences.push((row.clone(), refresh.clone(), completion.exit_code));
            }
            assert_eq!(
                row["libraryError"],
                completion.into_result().is_err(),
                "{row}"
            );
            count += 1;
        }
    }
    assert_eq!(count, 160);
    assert!(
        differences.is_empty(),
        "{} mismatches, first: {:?}",
        differences.len(),
        differences.first()
    );
}
