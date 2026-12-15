//! Exercise the dispatch loop, including a stop already selected while a
//! serial write or commit is outstanding. Test hooks observe accepted
//! transitions and synchronize the real disk monitor before the next poll.
use super::*;
use std::sync::Mutex;

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum Site {
    Start,
    Finish,
    Persist,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum Queued {
    None,
    Cancel,
    Deadline,
    Disk,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum Trigger {
    Quiet,
    Cancel,
    Disk,
    AfterVerify,
}

#[derive(Debug, PartialEq, Eq, serde::Deserialize)]
struct Step(String, String, i32, bool, bool);

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
    site: Site,
    queued: Queued,
    trigger: Trigger,
    defer_cleanup: bool,
    #[serde(default)]
    late_cancel: bool,
    #[serde(default)]
    hold: bool,
    expiry: Option<String>,
    steps: Vec<Step>,
}

#[derive(Default, Debug)]
struct History {
    armed: bool,
    previous: Option<EffectId>,
    steps: Vec<Step>,
}

#[derive(Debug)]
pub(in crate::shell) struct Probe {
    history: Mutex<History>,
    low_space: Arc<AtomicBool>,
    trigger: Trigger,
}

fn request(effects: &[RunEffect]) -> &str {
    match effects {
        [] => "done",
        [RunEffect::EmitOutput(output)] => match &output.event {
            OutputEvent::Diagnostic(d) => &d.code,
            OutputEvent::MutantFinished(_) => "finish",
            OutputEvent::RunFinished(_) => "report",
            other => panic!("unexpected recovery output {other:?}"),
        },
        [RunEffect::VerifyOriginals(v)] => {
            assert_eq!(v.checkpoint, IntegrityCheckpoint::PreFinalReport);
            "verify"
        }
        [RunEffect::Cleanup(_)] => "cleanup",
        [RunEffect::FinishSession(s)] => {
            assert!(!s.complete);
            "close"
        }
        other => panic!("unexpected recovery effects {other:?}"),
    }
}

impl Probe {
    fn record(&self, event: &RunEvent, state: &RunState, effects: &[RunEffect]) -> Trigger {
        let mut h = self.history.lock().unwrap();
        let first = h.steps.is_empty();
        if !h.armed && !matches!(event, RunEvent::EffectFailed(_)) {
            assert!(
                !matches!(
                    event,
                    RunEvent::CancellationRequested
                        | RunEvent::DeadlineReached
                        | RunEvent::DiskStopRequested(_)
                ),
                "stop delivered ahead of failed completion: {event:?}"
            );
            return Trigger::Quiet;
        }
        let name = match event {
            RunEvent::EffectFailed(e) => e.failure.code(),
            RunEvent::CancellationRequested => "cancel",
            RunEvent::DeadlineReached => "deadline",
            RunEvent::DiskStopRequested(_) => "disk",
            RunEvent::OutputEmitted(_) => "emitted",
            RunEvent::OriginalsVerified(_) => "verified",
            RunEvent::CleanupFinished(_) => "cleaned",
            RunEvent::SessionFinished(_) => "closed",
            other => panic!("unexpected recovery event {other:?}"),
        };
        assert_eq!(state.pending_count(), effects.len());
        assert_eq!(state.phase() == RunPhase::Finished, effects.is_empty());
        let retired = h.previous.is_some_and(|id| {
            assert!(!state.is_effect_pending(id));
            state.is_effect_retired(id)
        });
        h.previous = effects.first().map(RunEffect::id);
        if let Some(id) = h.previous {
            assert!(state.is_effect_pending(id));
        }
        h.steps.push(Step(
            name.into(),
            request(effects).into(),
            state.exit_code(),
            retired,
            state.disk_summary().stop.is_some(),
        ));
        match self.trigger {
            Trigger::AfterVerify
                if matches!(event, RunEvent::EffectFailed(e)
                if matches!(e.failure, hoimin_core::EffectFailure::OriginalChanged { .. }))
                    && !self.low_space.load(Ordering::Acquire) =>
            {
                Trigger::Disk
            }
            Trigger::Disk | Trigger::Cancel if first => self.trigger,
            _ => Trigger::Quiet,
        }
    }

    pub(in crate::shell) async fn observe(
        &self,
        control: &RunControl,
        event: &RunEvent,
        state: &RunState,
        effects: &[RunEffect],
        monitor: &tokio::sync::watch::Receiver<Option<hoimin_core::DiskFailure>>,
    ) {
        match self.record(event, state, effects) {
            Trigger::Cancel => control.cancel(),
            Trigger::Disk => {
                let mut observed = monitor.clone();
                self.low_space.store(true, Ordering::Release);
                let _sample = tokio::time::timeout(
                    Duration::from_secs(3),
                    observed.wait_for(Option::is_some),
                )
                .await
                .expect("monitor did not publish")
                .expect("monitor closed");
            }
            Trigger::Quiet => {}
            Trigger::AfterVerify => unreachable!(),
        }
    }
}

struct Meter(Arc<AtomicBool>);

impl DiskMeasurement for Meter {
    fn measure(&self) -> std::io::Result<MeterReading> {
        let available = if self.0.load(Ordering::Acquire) {
            0
        } else {
            1_000
        };
        Ok(MeterReading {
            owned_bytes: 0,
            available_by_filesystem: BTreeMap::from([(FilesystemKey(7), available)]),
            conservative_entries: false,
            elapsed: Duration::from_millis(1),
        })
    }
}

// Fail only the selected candidate write. Diagnostic delivery uses the
// ordinary stderr handler. Flushes after recovery must still succeed.
struct Reject(PausedReportWriter);

impl Write for Reject {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        let armed = self.0.entered.is_some();
        let len = self.0.write(bytes)?;
        if armed && self.0.entered.is_none() {
            return Err(std::io::Error::other("injected candidate write failure"));
        }
        Ok(len)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.0.flush()
    }
}

async fn queue_stop(
    case: &Case,
    observed: &RunControl,
    meter: &AtomicBool,
    timeout: Duration,
    run: &mut (impl Future<Output = Result<i32, String>> + Unpin),
) {
    if case.late_cancel {
        advance_test_clock(timeout + Duration::from_secs(1)).await;
    }
    let gate = match case.queued {
        Queued::None => None,
        Queued::Cancel => {
            observed.cancel();
            Some("serial_stop_observed")
        }
        Queued::Deadline => {
            advance_test_clock(timeout).await;
            Some("serial_report_deadline_observed")
        }
        Queued::Disk => {
            meter.store(true, Ordering::Release);
            Some("serial_disk_stop_observed")
        }
    };
    // Timeouts on either side are separate because advancing the test
    // clock for a deadline would expire a timeout around the entire run.
    if let Some(gate) = gate {
        tokio::select! {
            result = run => panic!("returned before {gate}: {result:?}"),
            () = coverage_tests::wait_for_finalization_event(observed, gate) => {}
        }
    }
}

async fn finish(
    case: &Case,
    run: impl Future<Output = Result<i32, String>>,
    grace: Duration,
    release: std::sync::mpsc::Sender<()>,
    worker: Option<crate::session::SessionWorkerWitness>,
) -> Result<i32, String> {
    if case.hold {
        advance_test_clock(grace).await;
    } else {
        release.send(()).unwrap();
    }
    let result = tokio::time::timeout(Duration::from_secs(10), run).await;
    if case.hold {
        release.send(()).unwrap();
        if let Some(worker) = worker {
            worker.wait_for_close().await;
        }
    }
    result.expect("recovery timed out")
}

async fn replay(case: Case) {
    assert_eq!(case.schema, 1);
    let project = tempfile::tempdir().unwrap();
    let artifacts = tempfile::tempdir().unwrap();
    let session = Utf8PathBuf::from_path_buf(artifacts.path().join("session.sqlite3")).unwrap();
    let config = delivery_session_test_config(&project, &session, false);
    let timeout = config.limits.total_timeout.get();
    let meter = Arc::new(AtomicBool::new(false));
    let probe = Arc::new(Probe {
        history: Mutex::default(),
        low_space: meter.clone(),
        trigger: case.trigger,
    });
    let mut control =
        RunControl::with_disk_meter_and_interval(Meter(meter.clone()), Duration::from_millis(5));
    control.override_end_available(Ok(BTreeMap::from([(FilesystemKey(7), 500)])));
    control.shutdown_grace = Duration::from_secs(5);
    control.recovery_probe = Some(probe.clone());
    if case.defer_cleanup {
        control.inject_execution_cleanup_deferred();
    }
    let (release, hold) = std::sync::mpsc::channel();
    let (write, writing) = tokio::sync::oneshot::channel();
    let (entered, committing) = tokio::sync::oneshot::channel();
    let writer: Box<dyn Write + Send> = match case.site {
        Site::Persist => {
            *control.session_persist_pause.lock().unwrap() = Some((
                crate::session::SessionCommitPause {
                    entered,
                    release: hold,
                },
                true,
            ));
            Box::new(Vec::new())
        }
        Site::Start | Site::Finish => Box::new(Reject(PausedReportWriter {
            entered: Some(write),
            release: hold,
            pause_flush: false,
            marker: if case.site == Site::Start {
                b"mutant_started"
            } else {
                b"mutant_finished"
            },
            record: Vec::new(),
            target_seen: false,
        })),
    };
    let observed = control.clone();
    let mut run = Box::pin(run_loop_with_control(config, writer, Vec::new(), control));
    let ready = async {
        match case.site {
            Site::Persist => Some(committing.await.unwrap()),
            Site::Start | Site::Finish => {
                writing.await.unwrap();
                None
            }
        }
    };
    let worker = tokio::select! {
        result = &mut run => panic!("returned before serial operation: {result:?}"),
        entered = tokio::time::timeout(Duration::from_secs(10), ready) => entered.expect("serial operation did not start")
    };
    probe.history.lock().unwrap().armed = true;
    if case.trigger == Trigger::AfterVerify {
        std::fs::write(project.path().join("target.py"), "pass\n").unwrap();
    }
    queue_stop(&case, &observed, &meter, timeout, &mut run).await;
    let result = finish(&case, run, observed.shutdown_grace, release, worker).await;
    let history = probe.history.lock().unwrap();
    assert_eq!(history.steps, case.steps, "{case:?} returned {result:?}");
    if let Some(cause) = &case.expiry {
        let error = result.expect_err("held operation must exhaust shutdown grace");
        assert!(
            error.contains(&format!("{cause}: shutdown grace expired")),
            "{case:?}: {error}"
        );
    } else if case.defer_cleanup {
        let error = result.expect_err("deferred cleanup must leave the run incomplete");
        assert!(
            error.contains("workspace.cleanup.deferred"),
            "{case:?}: {error}"
        );
    } else {
        assert_eq!(result, Ok(case.steps.last().unwrap().2), "{case:?}");
    }
}

#[tokio::test(flavor = "current_thread")]
async fn serial_recovery_matches_lean() {
    let corpus = include_str!("../../../../../formal/HoiminOracle/corpus/worker-scheduler.jsonl");
    let mut coverage = (0, 0);
    for line in corpus.lines() {
        let case: Case = serde_json::from_str(line).unwrap();
        coverage.0 += 1;
        coverage.1 += case.steps.len();
        replay(case).await;
    }
    assert_eq!(coverage, (43, 183));
}
