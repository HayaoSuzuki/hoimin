//! Interrupt a real failed baseline during a diagnostic or the outer event.
use std::ffi::OsString;

use super::*;
use crate::shell::tests::{
    RunControl, advance_test_clock, coverage_tests::wait_for_finalization_event,
    parse_host_independent_shell_test_config, run_loop_with_control,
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
enum Timing {
    Normal,
    CancelEarly,
    CancelLate,
    DeadlineEarly,
    DeadlineLate,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Scenario {
    schema: u8,
    site: Site,
    flush: bool,
    timing: Timing,
    exit: Option<i32>,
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
        if self.exit.is_some() {
            let (stdout, line) = lines.next().unwrap();
            assert!(*stdout);
            assert_eq!(line["kind"], "run_finished");
            assert_eq!(line["run_id"], first["run_id"]);
        }
        assert_eq!(lines.next(), None, "{self:?}");
    }
}

async fn stop(
    c: &Scenario,
    control: &RunControl,
    timeout: Duration,
    run: &mut (impl Future<Output = Result<i32, String>> + Unpin),
) {
    let marker = match c.timing {
        Timing::Normal => return,
        Timing::CancelEarly | Timing::CancelLate => {
            control.cancel();
            "serial_stop_observed"
        }
        Timing::DeadlineEarly | Timing::DeadlineLate => {
            advance_test_clock(timeout).await;
            "serial_report_deadline_observed"
        }
    };
    tokio::select! {
        result = run => panic!("returned before stop {c:?}: {result:?}"),
        () = wait_for_finalization_event(control, marker) => {}
    }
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

async fn run_case(c: &Scenario) {
    let project = tempfile::tempdir().unwrap();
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
        OsString::from("60s"),
        OsString::from("--"),
    ];
    #[cfg(unix)]
    args.extend(["/bin/sh", "-c", "printf A; exit 7"].map(OsString::from));
    #[cfg(windows)]
    args.extend(["cmd.exe", "/C", "<nul set /p =A& exit 7"].map(OsString::from));
    let config = parse_host_independent_shell_test_config(args);
    let timeout = config.limits.total_timeout.get();
    let mut control = RunControl::new();
    let grace = Duration::from_secs(5);
    control.shutdown_grace = grace;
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
    stop(c, &observed, timeout, &mut run).await;
    let mut release = Some(release);
    if matches!(c.timing, Timing::CancelLate | Timing::DeadlineLate) {
        advance_test_clock(grace + Duration::from_millis(1)).await;
    } else {
        release.take().unwrap().send(()).unwrap();
    }
    let result = tokio::time::timeout(Duration::from_secs(5), run)
        .await
        .unwrap();
    if let Some(code) = c.exit {
        assert_eq!(result, Ok(code), "{c:?}");
    } else {
        let error = result.unwrap_err();
        assert!(error.contains("shutdown grace expired"), "{c:?}: {error}");
    }
    assert_eq!(
        observed
            .finalization_events()
            .contains(&"output_acknowledged"),
        c.exit.is_some()
    );
    assert_eq!(observed.managed_root_paths()[1].exists(), c.exit.is_none());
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
}

#[tokio::test(flavor = "current_thread")]
async fn failed_baseline_output_across_shutdown_grace_matches_lean() {
    let mut seen = std::collections::BTreeSet::new();
    for line in
        include_str!("../../../../../../formal/HoiminOracle/corpus/baseline-serial.jsonl").lines()
    {
        let case: Scenario = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 1);
        assert!(seen.insert((case.site, case.flush, case.timing)));
        run_case(&case).await;
    }
    assert_eq!(seen.len(), 30);
}
