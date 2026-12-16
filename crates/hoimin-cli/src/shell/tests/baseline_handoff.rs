//! Replay the shell's entire baseline output effect, including errors
//! before the file opens and the outer acknowledgement on stdout.
use std::io::{self, Write};
use std::sync::{Arc, Mutex, mpsc};
use std::time::Duration;

use hoimin_core::{BaselineFinished, EffectFailure, OutputSpoolRef, ProcessTermination};
use serde::Deserialize;
use serde_json::Value;
use tokio::sync::oneshot;

use super::{
    EffectId, EmitOutput, OutputEvent, ReportDelivery, ReportHandler, RunEffect, RunEvent,
    ShellContext, ShutdownBudget, ShutdownCause, Utf8PathBuf, execute_effect,
    output_failure_test_config,
};

pub(in crate::shell) mod serial;

const REQUEST: EffectId = EffectId(42);
const TOKEN: &str = "00000000-0000-0000-0000-000000000007";

#[derive(Debug, Clone, Copy, Eq, PartialEq, Ord, PartialOrd, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Attempt {
    Ok,
    WriteError,
    FlushError,
    Panic,
    Expire,
    DropWrite,
    DropFlush,
}

impl Attempt {
    fn gated(self) -> bool {
        matches!(self, Self::Expire | Self::DropWrite | Self::DropFlush)
    }
}

#[derive(Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Reply {
    Acknowledged,
    IoFailure,
    Unavailable,
    Refused,
    Dropped,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
#[allow(clippy::struct_excessive_bools)] // Independent observations at return and after recovery.
struct Case {
    schema: u8,
    termination: String,
    file: String,
    bytes: Vec<u8>,
    retained: u64,
    target: Option<usize>,
    diagnostic: Attempt,
    output: Attempt,
    stderr: Vec<Value>,
    stdout: bool,
    late: Option<Value>,
    settled_output: bool,
    reply: Reply,
    quiescent: bool,
    can_flush: bool,
}

impl Case {
    fn prepare(&self, context: &ShellContext) -> BaselineFinished {
        let output = OutputSpoolRef {
            token: if self.file == "invalid_token" {
                "bad-token".into()
            } else if self.file == "missing" {
                "00000000-0000-0000-0000-000000000008".into()
            } else {
                TOKEN.into()
            },
            retained: self.retained,
            observed: self.retained,
        };
        if output.token == TOKEN {
            let path = context.process.spool_path(&output).unwrap();
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, &self.bytes).unwrap();
        }
        BaselineFinished {
            schema_version: hoimin_core::REPORT_SCHEMA_VERSION,
            sequence: 7,
            run_id: "handoff".into(),
            termination: match self.termination.as_str() {
                "exit_success" => ProcessTermination::Exit(0),
                "exit_failure" => ProcessTermination::Exit(7),
                "timeout" => ProcessTermination::Timeout,
                "out_of_memory" => ProcessTermination::OutOfMemory,
                "process_limit" => ProcessTermination::ProcessLimit,
                "cancelled" => ProcessTermination::Cancelled,
                other => panic!("unknown termination {other}"),
            },
            elapsed_ms: 1,
            resource_mode: context.process.mode(),
            output,
        }
    }

    fn check_notice(&self, actual: &Value, expected: &Value) {
        assert_eq!(actual["kind"], "diagnostic");
        assert_eq!(actual["sequence"], u64::MAX);
        assert_eq!(actual["level"], "warning");
        assert_eq!(actual["run_id"], "handoff");
        let message = actual["message"].as_str().unwrap();
        if expected == "warning" {
            assert_eq!(actual["code"], "baseline.output.read");
            match self.file.as_str() {
                "invalid_token" => assert_eq!(message, "invalid output spool token: bad-token"),
                "missing" => assert_ne!(message, ""),
                _ => assert_eq!(
                    message,
                    format!(
                        "baseline spool ended with {} retained bytes missing",
                        self.retained - self.bytes.len() as u64
                    )
                ),
            }
            return;
        }
        assert_eq!(actual["code"], "baseline.output");
        if expected == "header" {
            let n = self.retained;
            assert_eq!(
                message,
                format!(
                    "captured baseline stdout/stderr token={TOKEN} retained={n} observed={n} truncated=false encoding=utf-8-lossy"
                )
            );
        } else {
            let offset = expected["offset"].as_u64().unwrap();
            let text: String = expected["rendered"]
                .as_array()
                .unwrap()
                .iter()
                .map(|v| char::from_u32(u32::try_from(v.as_u64().unwrap()).unwrap()).unwrap())
                .collect();
            assert_eq!(
                message,
                format!("baseline token={TOKEN} offset={offset}:\n{text}")
            );
        }
    }

    fn check_log(&self, log: &Log, event: &OutputEvent, settled: bool) {
        let records = log.lock().unwrap();
        let mut lines = records.iter();
        for expected in self
            .stderr
            .iter()
            .chain(self.late.iter().filter(|_| settled))
        {
            let (stdout, actual) = lines.next().unwrap();
            assert!(!stdout);
            self.check_notice(actual, expected);
        }
        let has_output = if settled {
            self.settled_output
        } else {
            self.stdout
        };
        if has_output {
            assert_eq!(
                lines.next(),
                Some(&(true, serde_json::to_value(event).unwrap()))
            );
        }
        assert_eq!(lines.next(), None);
    }
}

type Log = Arc<Mutex<Vec<(bool, Value)>>>;

struct Gate {
    entered: oneshot::Sender<()>,
    hold: mpsc::Receiver<()>,
}

impl Gate {
    fn wait(self) {
        self.entered.send(()).unwrap();
        self.hold.recv_timeout(Duration::from_secs(5)).unwrap();
    }
}

struct Writer {
    log: Log,
    stdout: bool,
    target: Option<usize>,
    attempt: Attempt,
    gate: Option<Gate>,
    index: usize,
    bytes: Vec<u8>,
}

impl Write for Writer {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if self.target == Some(self.index) {
            match self.attempt {
                Attempt::WriteError => return Err(io::Error::other("rejected write")),
                Attempt::Panic => panic!("injected writer panic"),
                Attempt::Expire | Attempt::DropWrite => {
                    if let Some(gate) = self.gate.take() {
                        gate.wait();
                    }
                }
                _ => {}
            }
        }
        self.bytes.extend_from_slice(bytes);
        if self.bytes.last() == Some(&b'\n') {
            let record = serde_json::from_slice(&self.bytes).unwrap();
            self.log.lock().unwrap().push((self.stdout, record));
            self.bytes.clear();
        }
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        let target = self.target == Some(self.index);
        self.index += 1;
        if target && self.attempt == Attempt::FlushError {
            return Err(io::Error::other("rejected flush"));
        }
        if target && self.attempt == Attempt::DropFlush {
            self.gate.take().unwrap().wait();
        }
        Ok(())
    }
}

fn classify(event: RunEvent) -> Reply {
    match event {
        RunEvent::OutputEmitted(ack) => {
            assert_eq!(ack.id, REQUEST);
            Reply::Acknowledged
        }
        RunEvent::EffectFailed(failure) => {
            assert_eq!(failure.id, REQUEST);
            match failure.failure {
                EffectFailure::ReportIo { .. } => Reply::IoFailure,
                EffectFailure::ReportState { message } if message.contains("deadline expired") => {
                    Reply::Refused
                }
                EffectFailure::ReportState { message } => {
                    assert!(
                        message.contains("unavailable") || message.contains("panicked"),
                        "{message}"
                    );
                    Reply::Unavailable
                }
                other => panic!("unexpected failure {other:?}"),
            }
        }
        other => panic!("unexpected reply {other:?}"),
    }
}

async fn replay(context: &mut ShellContext, case: &Case) {
    let event = OutputEvent::BaselineFinished(case.prepare(context));
    let log = Log::default();
    let (entered, ready) = oneshot::channel();
    let (release, hold) = mpsc::channel();
    let mut gate = Some(Gate { entered, hold });
    let mut writer = |stdout, target, attempt: Attempt| Writer {
        log: log.clone(),
        stdout,
        target,
        attempt,
        gate: if attempt.gated() { gate.take() } else { None },
        index: 0,
        bytes: Vec::new(),
    };
    let handler = ReportHandler::new(
        writer(true, Some(0), case.output),
        writer(false, case.target, case.diagnostic),
    );
    context.report = ReportDelivery::new(handler, Arc::new(()));
    let admission = context.report.admission();
    let effect = RunEffect::EmitOutput(EmitOutput {
        id: REQUEST,
        event: event.clone(),
    });
    let mut task = Box::pin(execute_effect(context, effect));
    let mut signal = Some(release);
    let reply = if case.diagnostic.gated() || case.output.gated() {
        tokio::select! {
            reached = ready => reached.unwrap(),
            e = &mut task => panic!("missed barrier {case:?}: {e:?}"),
        }
        let budget = ShutdownBudget::after_observation_with_grace(
            ShutdownCause::Cancellation,
            tokio::time::Instant::now(),
            Duration::ZERO,
        );
        admission.restrict_to(budget.deadline());
        if [case.output, case.diagnostic].contains(&Attempt::Expire) {
            // The current worker has already passed admission.
            signal.take().unwrap().send(()).unwrap();
            classify(task.await)
        } else {
            assert!(budget.wait(&mut task).await.is_err());
            drop(task);
            Reply::Dropped
        }
    } else {
        classify(task.await)
    };
    assert_eq!(reply, case.reply, "{case:?}");
    assert_eq!(context.report.is_quiescent(), case.quiescent, "{case:?}");
    case.check_log(&log, &event, false);
    if reply == Reply::Dropped {
        signal.take().unwrap().send(()).unwrap();
    }
    let flushed = context.report.flush().await;
    assert_eq!(flushed.is_ok(), case.can_flush, "{case:?}: {flushed:?}");
    assert_eq!(context.report.is_quiescent(), reply != Reply::Unavailable);
    case.check_log(&log, &event, true);
}

#[tokio::test(flavor = "current_thread")]
async fn baseline_output_effect_and_recovery_match_lean() {
    let project = tempfile::tempdir().unwrap();
    let parent = tempfile::tempdir().unwrap();
    let config = output_failure_test_config(&project)
        .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
        .unwrap();
    let mut context = ShellContext::new_in(
        &config,
        io::sink(),
        io::sink(),
        Utf8PathBuf::from_path_buf(parent.path().to_owned()).unwrap(),
    )
    .await
    .unwrap();
    let mut seen = std::collections::BTreeSet::new();
    for line in
        include_str!("../../../../../formal/HoiminOracle/corpus/baseline-handoff.jsonl").lines()
    {
        let case: Case = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 1);
        assert!(seen.insert((
            case.termination.clone(),
            case.file.clone(),
            case.target,
            case.diagnostic,
            case.output
        )));
        tokio::time::timeout(Duration::from_secs(10), replay(&mut context, &case))
            .await
            .unwrap_or_else(|_| panic!("stalled: {case:?}"));
    }
    assert_eq!(seen.len(), 198);
}
