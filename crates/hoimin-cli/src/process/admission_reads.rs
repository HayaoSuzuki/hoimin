//! Step the real admission code while it holds synchronous spawn locks.
//! A separate thread advances the paused clock without yielding a guard.
use std::collections::BTreeSet;
use std::sync::{TryLockError, mpsc};
use std::thread;

use serde::Deserialize;
use tokio::runtime::Runtime;
use tokio::time::Instant as Tick;

use super::coverage_tests::{handler, request};
use super::tests::native_test_arg;
use super::{Duration, Mutex, ProcessCancellation, ProcessHandler, ProcessStartGate};

mod lifecycle;
mod shared;

const WAIT: Duration = Duration::from_secs(10);

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq)]
#[serde(rename_all = "snake_case")]
pub(super) enum Point {
    EntryToken,
    EntryClock,
    ExternalLock,
    TokenLock,
    FinalClock,
    Spawn,
    #[serde(skip)]
    Child(Stage),
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Stage {
    Spawned,
    Attaching,
    Outer,
    Attached,
    Watching,
    Cancelled,
    Timeout,
    Exited,
    Output,
    Joined,
}

#[derive(Debug)]
enum Command {
    Resume(Tick),
    Cleanup(Tick),
    CancelOutput,
    Inspect(ProcessStartGate, mpsc::Sender<bool>),
}

type Checkpoint = (Point, mpsc::Sender<Command>);

#[derive(Clone, Debug)]
pub(super) struct Probe(mpsc::Sender<Checkpoint>);

impl ProcessHandler {
    pub(super) fn observe_admission(&self, point: Point) {
        self.observe_with_output(point, None);
    }

    pub(super) fn observe_child(&self, stage: Stage) {
        self.observe_admission(Point::Child(stage));
    }

    pub(super) fn observe_watch(&self, output: &ProcessCancellation) {
        self.observe_with_output(Point::Child(Stage::Watching), Some(output));
    }

    fn observe_with_output(&self, point: Point, output: Option<&ProcessCancellation>) {
        let Some(probe) = &self.admission_probe else {
            return;
        };
        let (resume, next) = mpsc::channel();
        if probe.0.send((point, resume)).is_ok() {
            loop {
                match next.recv_timeout(WAIT) {
                    Ok(Command::Resume(now)) => {
                        assert_eq!(Tick::now(), now, "{point:?}");
                        break;
                    }
                    Ok(Command::Cleanup(cutoff)) => {
                        assert!(Tick::now() >= cutoff);
                        break;
                    }
                    Ok(Command::CancelOutput) => output.expect("not watching output").cancel(),
                    Ok(Command::Inspect(gate, reply)) => {
                        assert_eq!(point, Point::ExternalLock);
                        let _ = reply.send(held(&gate.state.spawn_gate));
                    }
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                    Err(mpsc::RecvTimeoutError::Timeout) => panic!("driver stalled at {point:?}"),
                }
            }
        }
    }
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Row {
    point: Point,
    held: [bool; 2],
    flags: [bool; 2],
    expired: bool,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
    external: usize,
    token: usize,
    deadline: u64,
    rows: Vec<Row>,
    result: String,
}

fn held(lock: &Mutex<()>) -> bool {
    match lock.try_lock() {
        Ok(_) => false,
        Err(TryLockError::WouldBlock) => true,
        Err(TryLockError::Poisoned(_)) => panic!("poisoned spawn lock"),
    }
}

struct Signals {
    external: ProcessStartGate,
    token: ProcessCancellation,
    callers: Vec<thread::JoinHandle<()>>,
}

// Make the competing caller observe contention before resuming the
// lifecycle. Thread creation alone does not guarantee it ran in time.
fn contend(cancel: impl FnOnce(mpsc::Sender<()>) + Send + 'static) -> thread::JoinHandle<()> {
    let (started, observed) = mpsc::channel();
    let caller = thread::spawn(move || cancel(started));
    observed.recv_timeout(WAIT).unwrap();
    caller
}

impl Signals {
    fn locks(&self) -> [bool; 2] {
        [
            held(&self.external.state.spawn_gate),
            held(&self.token.state.spawn_gate),
        ]
    }

    fn flags(&self) -> [bool; 2] {
        [self.external.is_cancelled(), self.token.is_cancelled()]
    }

    fn contend_external(&self) -> thread::JoinHandle<()> {
        let gate = self.external.clone();
        contend(move |started| {
            assert!(held(&gate.state.spawn_gate));
            started.send(()).unwrap();
            gate.cancel();
        })
    }

    fn contend_token(&self) -> thread::JoinHandle<()> {
        let token = self.token.clone();
        contend(move |started| {
            assert!(held(&token.state.spawn_gate));
            started.send(()).unwrap();
            token.cancel();
        })
    }

    fn inject(&mut self, case: &Case, index: usize, row: &Row) {
        assert_eq!(self.locks(), row.held, "{case:?}");
        if case.external == index {
            if row.held[0] {
                self.callers.push(self.contend_external());
            } else {
                self.external.cancel();
            }
        }
        if case.token == index {
            if row.held[1] {
                self.callers.push(self.contend_token());
            } else {
                self.token.cancel();
            }
        }
        assert_eq!(self.flags(), row.flags, "{case:?}");
    }

    fn finish(mut self, case: &Case) {
        for caller in self.callers.drain(..) {
            caller.join().unwrap();
        }
        assert_eq!(self.locks(), [false; 2]);
        let reached = 1..=case.rows.len();
        assert_eq!(
            self.flags(),
            [
                reached.contains(&case.external),
                reached.contains(&case.token)
            ]
        );
    }
}

fn replay(runtime: &Runtime, case: &Case) {
    let dir = tempfile::tempdir().unwrap();
    let output = dir.path().join("spool");
    let missing = dir.path().join("missing-fixture-executable");
    let mut handler = handler(&output);
    let (events, observations) = mpsc::channel();
    handler.admission_probe = Some(Probe(events));
    let gate = ProcessStartGate::new();
    let mut signals = Signals {
        external: gate.clone(),
        token: ProcessCancellation::new(),
        callers: Vec::new(),
    };
    let origin = runtime.block_on(async { Tick::now() });
    let deadline = origin + Duration::from_nanos(2 * case.deadline);
    let request = request(vec![native_test_arg(missing.as_os_str())])
        .with_start_gate(gate)
        .with_cancellation(signals.token.clone())
        .with_run_deadline(deadline);
    let error = thread::scope(move |scope| {
        let process =
            scope.spawn(move || runtime.block_on(async move { handler.run(request).await }));
        let mut now = origin;
        for (offset, row) in case.rows.iter().enumerate() {
            let (point, resume) = observations.recv_timeout(WAIT).unwrap();
            assert_eq!(point, row.point, "{case:?}");
            // Deliver signals strictly between reads, even when the next
            // clock sample is the first one at the deadline.
            let advance = || {
                runtime.handle().block_on(async {
                    tokio::time::advance(Duration::from_nanos(1)).await;
                    Tick::now()
                })
            };
            assert_eq!(advance(), now + Duration::from_nanos(1));
            signals.inject(case, offset + 1, row);
            now += Duration::from_nanos(2);
            assert_eq!(advance(), now);
            assert_eq!(now >= deadline, row.expired);
            resume.send(Command::Resume(now)).unwrap();
        }
        assert!(
            matches!(
                observations.recv_timeout(WAIT),
                Err(mpsc::RecvTimeoutError::Disconnected)
            ),
            "{case:?}"
        );
        let error = process.join().unwrap().unwrap_err();
        signals.finish(case);
        error
    });
    assert_eq!(error.id.0, 80);
    let expected = match case.result.as_str() {
        "entry_cancelled" | "cancelled" => "process.cancelled.before_spawn",
        "entry_expired" | "expired" => "process.deadline.before_spawn",
        "attempted" => "process.spawn",
        other => panic!("unexpected result {other}"),
    };
    assert_eq!(error.failure.code(), expected, "{case:?}");
    assert_eq!(output.exists(), !case.result.starts_with("entry_"));
}

#[test]
fn admission_reads_and_held_locks_match_lean() {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .start_paused(true)
        .build()
        .unwrap();
    let mut seen = BTreeSet::new();
    let mut checkpoints = 0;
    for line in include_str!("../../../../formal/HoiminOracle/corpus/admission-reads.jsonl").lines()
    {
        let case: Case = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 1);
        assert!(case.external <= 6 && case.token <= 6 && case.deadline <= 7);
        assert!(seen.insert((case.external, case.token, case.deadline)));
        checkpoints += case.rows.len();
        replay(&runtime, &case);
    }
    assert_eq!((seen.len(), checkpoints), (392, 1142));
}
