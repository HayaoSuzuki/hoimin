//! Exercise the generated diagnostic cases through owned report writers.
use std::io::{self, Write};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use super::{DisposalIssue, EnvironmentIssue, EnvironmentReport, ReportDelivery};
use crate::report::ReportHandler;
use crate::shell::{CleanupProgress, ShutdownBudget, ShutdownCause};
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
#[tokio::test]
async fn run_loop_retains_ids_until_destroy_output_is_acknowledged() {
    let mut count = 0;
    for row in cases().filter(|r| {
        r["pending"] == true
            && r["receipt"] == true
            && matches!(
                r["response"].as_str(),
                Some("success" | "write_error" | "flush_error")
            )
    }) {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("project");
        std::fs::create_dir(&root).unwrap();
        std::fs::write(root.join("calc.py"), "def add(a, b): return a + b\n").unwrap();
        std::fs::write(
            root.join("destroy.sh"),
            "echo \"$HOIMIN_ENVIRONMENT_ID\" >> ../destroyed\nexit 75\n",
        )
        .unwrap();
        std::fs::write(
            root.join("pyproject.toml"),
            r#"
[tool.hoimin.environments.database]
inputs = ["destroy.sh"]
timeout = "5s"
create = ["/usr/bin/true"]
reset = ["/usr/bin/true"]
destroy = ["/bin/sh", "destroy.sh"]
"#,
        )
        .unwrap();
        let config = crate::cli::parse_config_from([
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
        .unwrap();
        let writer = Writer {
            response: row["response"].as_str().unwrap().into(),
            ..Writer::default()
        };
        let observed = Arc::clone(&writer.events);
        let result = crate::shell::run_loop(config, io::sink(), writer).await;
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
        assert_eq!(attempts[0]["message"], message);
        let failures: Vec<_> = events
            .iter()
            .filter(|e| e["code"] == "run.finalization.failed")
            .collect();
        if row["route"] == "retained" {
            let error = result.expect_err("missing acknowledgement must retain the environment ID");
            assert_eq!(error.matches(&message).count(), 1);
            assert_eq!(failures.len(), 1);
            assert_eq!(failures[0]["message"], error);
        } else {
            assert_eq!(result, Ok(2));
            assert_eq!(failures, [] as [&Value; 0]);
        }
        count += 1;
    }
    assert_eq!(count, 3);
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
        let mut batch = EnvironmentReport::default();
        if row["pending"] == true {
            batch.snapshot(issues());
        }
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
        let mut primary = Ok(0);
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
                primary = Ok(2);
                batch.snapshot(issues());
            } else if lost {
                let _ = batch
                    .finish(&mut report, "run", budget(Duration::from_secs(5)), Ok(0))
                    .await;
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
        let (result, outer) = batch
            .finish(&mut report, "run", budget(Duration::from_secs(5)), primary)
            .await;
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
            Ok(0) => "silent",
            Ok(2) if outer => "outer",
            Ok(2) => "inner",
            Err(details) => {
                assert_eq!(details, message);
                "retained"
            }
            _ => panic!("{row}"),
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
    let (result, emitted) = batch
        .finish(
            &mut report,
            "run",
            budget(Duration::ZERO),
            Err("primary".into()),
        )
        .await;
    assert!(!emitted);
    assert_eq!(
        result.unwrap_err(),
        "primary; environment.destroy for h1: Exit(75), output Complete"
    );
}

#[test]
fn deferral_counts_match_lean() {
    let mut count = 0;
    for row in cases().filter(|r| r["deferrals"].is_number()) {
        let mut progress = CleanupProgress::Attempted;
        let reasons: Vec<_> = ["inner", "outer"]
            .into_iter()
            .filter(|&key| row[key] == true)
            .filter_map(|_| progress.defer_for_quiescence())
            .collect();
        assert_eq!(row["deferrals"], reasons.len(), "{row}");
        count += 1;
    }
    assert_eq!(count, 4);
}
