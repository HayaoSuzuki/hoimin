//! Interrupt a real failed baseline during a diagnostic or the outer event.
use std::ffi::OsString;
use std::sync::atomic::{AtomicBool, Ordering};

use super::*;
use crate::shell::tests::cancellation_gate::Caller;
use crate::shell::tests::{
    RunControl, SwitchingDiskMeter, advance_test_clock,
    coverage_tests::wait_for_finalization_event, parse_host_independent_shell_test_config,
    run_loop_with_control,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Site {
    Header,
    Body,
    Primary,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Trigger {
    Normal,
    Cancel,
    Deadline,
    Disk,
    LateCancel,
    Overtaken,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Sample {
    Early,
    Waiting,
    Exact,
    After,
}

#[derive(Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum Step {
    Baseline,
    Cancel,
    Deadline,
    Disk,
}

#[derive(Debug, Default)]
struct History {
    request: Option<EffectId>,
    returned_due: Option<tokio::time::Instant>,
    steps: Vec<Step>,
}

#[derive(Debug)]
pub(in crate::shell) struct Probe {
    history: Mutex<History>,
    sample: Sample,
}

impl Probe {
    // The wait has returned. Delay only the driver's fresh clock sample,
    // without changing the reply, the deadline, or the comparison.
    pub(in crate::shell) async fn before_sample(
        &self,
        event: &RunEvent,
        due: tokio::time::Instant,
    ) {
        let RunEvent::OutputEmitted(ack) = event else {
            panic!("unexpected serial reply {event:?}");
        };
        {
            let mut history = self.history.lock().unwrap();
            assert_eq!(Some(ack.id), history.request);
            assert!(history.returned_due.replace(due).is_none());
        }
        let target = match self.sample {
            Sample::Early => return,
            Sample::Waiting => panic!("held writer returned before expiry"),
            Sample::Exact => due,
            Sample::After => due + Duration::from_nanos(1),
        };
        tokio::time::pause();
        let now = tokio::time::Instant::now();
        assert!(now < due);
        tokio::time::advance(target - now).await;
        assert_eq!(tokio::time::Instant::now(), target);
    }

    // Called after a successful transition. Match the baseline by effect
    // ID so the start, disk diagnostic and final report cannot stand in for it.
    pub(in crate::shell) fn record(&self, event: &RunEvent, produced: &[RunEffect]) {
        let mut history = self.history.lock().unwrap();
        match event {
            RunEvent::OutputEmitted(ack) if Some(ack.id) == history.request => {
                history.steps.push(Step::Baseline);
            }
            RunEvent::CancellationRequested => history.steps.push(Step::Cancel),
            RunEvent::DeadlineReached => history.steps.push(Step::Deadline),
            RunEvent::DiskStopRequested(_) => history.steps.push(Step::Disk),
            _ => {}
        }
        for effect in produced {
            if let RunEffect::EmitOutput(output) = effect
                && matches!(&output.event, OutputEvent::BaselineFinished(_))
            {
                assert!(history.request.replace(output.id).is_none());
            }
        }
    }
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Scenario {
    schema: u8,
    site: Site,
    flush: bool,
    trigger: Trigger,
    grace: u64,
    sample: Sample,
    expiry: Option<String>,
    exit: Option<i32>,
    disk_code: Option<String>,
    steps: Vec<Step>,
    diagnostics: usize,
    baseline: bool,
    settled_diagnostics: usize,
    settled_baseline: bool,
}

impl Scenario {
    fn check(&self, log: &Log, settled: bool) {
        let (count, baseline) = if settled {
            (self.settled_diagnostics, self.settled_baseline)
        } else {
            (self.diagnostics, self.baseline)
        };
        let records = log.lock().unwrap();
        let mut lines = records.iter();
        let (stdout, first) = lines.next().unwrap();
        assert!(*stdout);
        assert_eq!(first["kind"], "run_started");
        for i in 0..count {
            let (stdout, line) = lines.next().unwrap();
            assert!(!stdout);
            assert_eq!(line["code"], "baseline.output");
            assert_eq!(line["run_id"], first["run_id"]);
            let message = line["message"].as_str().unwrap();
            if i == 0 {
                assert!(message.contains("retained=1 observed=1 truncated=false"));
            } else {
                assert!(message.ends_with("offset=0:\nA"));
            }
        }
        if baseline {
            let (stdout, line) = lines.next().unwrap();
            assert!(*stdout);
            assert_eq!(line["kind"], "baseline_finished");
            assert_eq!(line["termination"]["Exit"], 7);
            assert_eq!(line["run_id"], first["run_id"]);
        }
        if let Some(code) = &self.disk_code {
            let (stdout, line) = lines.next().unwrap();
            assert!(!stdout, "{self:?}: {line}");
            assert_eq!(line["kind"], "diagnostic");
            assert_eq!(line["run_id"], first["run_id"]);
            assert_eq!(line["level"], "error");
            assert_eq!(line["code"], code.as_str());
        }
        if self.exit.is_some() {
            let (stdout, line) = lines.next().unwrap();
            assert!(*stdout);
            assert_eq!(line["kind"], "run_finished");
            assert_eq!(
                line["disk"]["stop"]["code"].as_str(),
                self.disk_code.as_deref(),
                "{line}"
            );
            assert_eq!(line["run_id"], first["run_id"]);
        }
        assert_eq!(lines.next(), None, "{self:?}");
    }
}

async fn stop(
    c: &Scenario,
    control: &RunControl,
    timeout: Duration,
    disk: &AtomicBool,
    run: &mut (impl Future<Output = Result<i32, String>> + Unpin),
) -> Option<(Caller, tokio::time::Instant)> {
    let mut pending = None;
    let marker = match c.trigger {
        Trigger::Normal => return None,
        Trigger::Overtaken => {
            // Establish an independent reference for the expected cutoff.
            tokio::time::pause();
            let recorded = tokio::time::Instant::now();
            let first = Caller::start(control.clone(), tokio::runtime::Handle::current());
            tokio::time::resume();
            assert!(!control.is_cancelled());
            advance_test_clock(timeout + Duration::from_secs(1)).await;
            control.cancel();
            assert!(control.is_cancelled());
            pending = Some((first, recorded));
            if c.sample == Sample::Waiting {
                // The first request's short grace has already elapsed.
                // The run can return on the same poll that observes the stop.
                return pending;
            }
            "serial_stop_observed"
        }
        Trigger::Cancel | Trigger::LateCancel => {
            if c.trigger == Trigger::LateCancel {
                // Make both branches ready before the next poll.
                advance_test_clock(timeout + Duration::from_secs(1)).await;
            }
            control.cancel();
            "serial_stop_observed"
        }
        Trigger::Disk => {
            disk.store(true, Ordering::Release);
            "serial_disk_stop_observed"
        }
        Trigger::Deadline => {
            advance_test_clock(timeout).await;
            "serial_report_deadline_observed"
        }
    };
    tokio::select! {
        result = run => panic!("returned before stop {c:?}: {result:?}"),
        () = wait_for_finalization_event(control, marker) => {}
    }
    pending
}

// Wait for both writers to be dropped, including a worker that returns
// after the shell. This avoids inferring settlement from a sleep.
struct Watched(Writer, Option<oneshot::Sender<()>>);

impl Write for Watched {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.0.write(bytes)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.0.flush()
    }
}

impl Drop for Watched {
    fn drop(&mut self) {
        if let Some(done) = self.1.take() {
            let _ = done.send(());
        }
    }
}

fn failed_baseline_config(
    project: &tempfile::TempDir,
) -> hoimin_core::RunConfig<hoimin_core::EnvironmentRequest> {
    std::fs::write(project.path().join("target.py"), b"pass\n").unwrap();
    let mut args = vec![
        OsString::from("hoimin"),
        OsString::from("run"),
        OsString::from("--root"),
        project.path().as_os_str().to_owned(),
        OsString::from("--file"),
        OsString::from("target.py"),
        OsString::from("--allow-best-effort-memory"),
        OsString::from("--total-timeout"),
        OsString::from("60000"),
        OsString::from("--"),
    ];
    #[cfg(unix)]
    args.extend(["/bin/sh", "-c", "printf A; exit 7"].map(OsString::from));
    #[cfg(windows)]
    args.extend(["cmd.exe", "/C", "<nul set /p =A& exit 7"].map(OsString::from));
    parse_host_independent_shell_test_config(args)
}

async fn run_case(c: &Scenario) {
    let project = tempfile::tempdir().unwrap();
    let config = failed_baseline_config(&project);
    let timeout = config.limits.total_timeout.get();
    let disk = Arc::new(AtomicBool::new(false));
    let mut control = RunControl::with_disk_meter_and_interval(
        SwitchingDiskMeter {
            stop: Arc::clone(&disk),
        },
        Duration::from_millis(5),
    );
    let grace = Duration::from_secs(c.grace);
    control.shutdown_grace = grace;
    let probe = Arc::new(Probe {
        history: Mutex::default(),
        sample: c.sample,
    });
    control.baseline_probe = Some(probe.clone());
    let observed = control.clone();
    let log = Log::default();
    let (entered, ready) = oneshot::channel();
    let (release, hold) = mpsc::channel();
    let mut gate = Some(Gate { entered, hold });
    let mut writer = |stdout: bool| {
        let selected = stdout == (c.site == Site::Primary);
        let (finished, wait) = oneshot::channel();
        let inner = Writer {
            log: log.clone(),
            stdout,
            target: selected.then_some(usize::from(c.site != Site::Header)),
            attempt: if c.flush {
                Attempt::DropFlush
            } else {
                Attempt::DropWrite
            },
            gate: if selected { gate.take() } else { None },
            index: 0,
            bytes: Vec::new(),
        };
        (Watched(inner, Some(finished)), wait)
    };
    let (stdout, out_done) = writer(true);
    let (stderr, err_done) = writer(false);
    let mut run = Box::pin(run_loop_with_control(config, stdout, stderr, control));
    tokio::select! {
        result = &mut run => panic!("missed barrier {c:?}: {result:?}, {:?}", log.lock().unwrap()),
        reached = tokio::time::timeout(Duration::from_secs(10), ready) => reached.unwrap().unwrap(),
    }
    let pending = stop(c, &observed, timeout, &disk, &mut run).await;
    let mut release = Some(release);
    if c.sample == Sample::Waiting {
        if pending.is_none() {
            advance_test_clock(grace + Duration::from_millis(1)).await;
        }
    } else {
        release.take().unwrap().send(()).unwrap();
    }
    let result = tokio::time::timeout(grace + Duration::from_secs(12), run)
        .await
        .unwrap();
    if matches!(c.sample, Sample::Exact | Sample::After) {
        tokio::time::resume();
    }
    if let Some((caller, first)) = pending {
        check_overtaking(c, &observed, &probe, first);
        caller.publish();
    }
    check_result(c, &observed, result);
    c.check(&log, false);
    if let Some(tx) = release {
        tx.send(()).unwrap();
    }
    tokio::time::timeout(Duration::from_secs(5), async {
        out_done.await.unwrap();
        err_done.await.unwrap();
    })
    .await
    .unwrap();
    c.check(&log, true);
    let history = probe.history.lock().unwrap();
    assert!(history.request.is_some());
    assert_eq!(
        history.returned_due.is_some(),
        c.trigger != Trigger::Normal && c.sample != Sample::Waiting,
        "{c:?}"
    );
    assert_eq!(history.steps, c.steps, "{c:?}");
}

fn check_overtaking(
    c: &Scenario,
    control: &RunControl,
    probe: &Probe,
    first: tokio::time::Instant,
) {
    assert!(
        control
            .finalization_events()
            .contains(&"serial_stop_observed")
    );
    let due = first + Duration::from_secs(c.grace);
    let history = probe.history.lock().unwrap();
    if c.sample == Sample::Waiting {
        assert!(due < tokio::time::Instant::now());
    } else {
        assert_eq!(history.returned_due, Some(due), "{c:?}");
    }
}

fn check_result(c: &Scenario, observed: &RunControl, result: Result<i32, String>) {
    if let Some(code) = c.exit {
        assert_eq!(result, Ok(code), "{c:?}");
    } else {
        let error = result.unwrap_err();
        let cause = c.expiry.as_ref().unwrap();
        assert!(
            error.contains(&format!("{cause}: shutdown grace expired")),
            "{c:?}: {error}"
        );
    }
    assert_eq!(
        observed
            .finalization_events()
            .contains(&"output_acknowledged"),
        c.exit.is_some()
    );
    assert_eq!(observed.managed_root_paths()[1].exists(), c.exit.is_none());
}

#[tokio::test(flavor = "current_thread")]
async fn failed_baseline_output_across_shutdown_grace_matches_lean() {
    let mut seen = std::collections::BTreeSet::new();
    for line in
        include_str!("../../../../../../formal/HoiminOracle/corpus/baseline-serial.jsonl").lines()
    {
        let case: Scenario = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 3);
        assert_ne!(case.exit.is_some(), case.expiry.is_some());
        assert!(case.trigger != Trigger::Normal || case.sample == Sample::Early);
        assert!(seen.insert((case.site, case.flush, case.trigger, case.sample)));
        run_case(&case).await;
    }
    assert_eq!(seen.len(), 126);
}
