//! Replay successful spawns through the real portable supervisor and
//! collector. Freeze the owned task at each observation, never a child.
use std::ffi::OsStr;
use std::future::{pending, ready};
use std::sync::atomic::Ordering;

use super::super::{ProcessRequest, ProcessSelection, ProcessTermination, select_process_result};
use super::*;

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq)]
#[serde(rename_all = "snake_case")]
enum Winner {
    Pending,
    Cancelled,
    Timeout,
    Exited,
}

impl Winner {
    fn stage(self) -> Stage {
        match self {
            Self::Pending => panic!("selection still pending"),
            Self::Cancelled => Stage::Cancelled,
            Self::Timeout => Stage::Timeout,
            Self::Exited => Stage::Exited,
        }
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, Ord, PartialEq, PartialOrd)]
#[serde(rename_all = "snake_case")]
enum Stop {
    Never,
    Blocked,
    Watching,
    Output,
    Late,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Frame {
    held: [bool; 2],
    flags: [bool; 2],
    active: [bool; 3],
    drain: [bool; 2],
    now: u64,
    winner: Winner,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Schedule {
    schema: u8,
    external: bool,
    stop: Stop,
    detached: bool,
    quick: bool,
    run: u64,
    local: u64,
    at_spawn: u64,
    at_watch: u64,
    rows: [Frame; 8],
}

#[derive(Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum Input {
    Poll {
        schema: u8,
        ready: [bool; 4],
        winner: Winner,
    },
    Child(Box<Schedule>),
}

async fn signal(set: bool) {
    if !set {
        pending::<()>().await;
    }
}

async fn poll([token, output, timer, wait]: [bool; 4]) -> Winner {
    let cancel = async {
        tokio::select! {
            () = signal(token) => {},
            () = signal(output) => {},
        }
    };
    tokio::select! {
        biased;
        choice = select_process_result(signal(wait), cancel, signal(timer)) => match choice {
            ProcessSelection::Cancelled => Winner::Cancelled,
            ProcessSelection::Timeout => Winner::Timeout,
            ProcessSelection::Exited(()) => Winner::Exited,
        },
        () = ready(()) => Winner::Pending,
    }
}

fn fixture(case: &Schedule, signals: &Signals, origin: Tick) -> ProcessRequest {
    let exe = std::env::current_exe().unwrap();
    let mut args = vec![native_test_arg(exe.as_os_str())];
    let options: &[&str] = if case.quick {
        &["--exact", "process::no_such_test"]
    } else {
        &[
            "--ignored",
            "--exact",
            "process::tests::root_child_fixture_waits",
        ]
    };
    args.extend(options.iter().map(|arg| native_test_arg(OsStr::new(arg))));
    let mut req = request(args)
        .with_start_gate(signals.external.clone())
        .with_cancellation(signals.token.clone())
        .with_run_deadline(origin + Duration::from_secs(case.run));
    req.process.limits.timeout = Duration::from_secs(case.local);
    req
}

// Poll the caller once on a single-threaded executor before dropping it.
// Keep the executor runnable so paused time advances only on driver input.
async fn drive(handler: &ProcessHandler, req: ProcessRequest, detached: bool) -> Option<Winner> {
    let started = std::time::Instant::now();
    if detached {
        tokio::select! {
            biased;
            result = handler.run(req) => panic!("inline result: {result:?}"),
            () = ready(()) => {},
        }
        assert_eq!(handler.active_lifecycles.load(Ordering::Acquire), 1);
        while handler.active_lifecycles.load(Ordering::Acquire) > 0 {
            assert!(started.elapsed() < WAIT);
            tokio::task::yield_now().await;
        }
        return None;
    }
    let run = handler.run(req);
    tokio::pin!(run);
    let result = loop {
        tokio::select! {
            result = &mut run => break result.unwrap(),
            () = tokio::task::yield_now() => assert!(started.elapsed() < WAIT),
        }
    };
    assert_eq!(result.id.0, 80);
    Some(match result.termination {
        ProcessTermination::Cancelled => Winner::Cancelled,
        ProcessTermination::Timeout => Winner::Timeout,
        ProcessTermination::Exit(0) => Winner::Exited,
        other => panic!("unexpected termination {other:?}"),
    })
}

struct Driver<'a> {
    runtime: &'a Runtime,
    handler: &'a ProcessHandler,
    events: mpsc::Receiver<Checkpoint>,
    signals: Signals,
    origin: Tick,
    now: Tick,
    winner: Winner,
}

impl Driver<'_> {
    fn pause(&self, expected: Point) -> mpsc::Sender<Command> {
        let (point, resume) = self.events.recv_timeout(WAIT).unwrap_or_else(|e| {
            panic!(
                "waiting for {expected:?} at {:?}: {e}",
                self.now - self.origin
            )
        });
        assert_eq!(point, expected);
        resume
    }

    fn advance(&mut self, seconds: u64) {
        self.now += Duration::from_secs(seconds);
        self.runtime.handle().block_on(async {
            tokio::time::advance(Duration::from_secs(seconds)).await;
            assert_eq!(Tick::now(), self.now);
        });
    }

    fn check(&self, row: &Frame) {
        assert_eq!(self.winner, row.winner);
        assert_eq!(self.now, self.origin + Duration::from_secs(row.now));
        assert_eq!(self.signals.locks(), row.held);
        assert_eq!(self.signals.flags(), row.flags);
        let handler = self.handler;
        let [task, process, output] = row.active;
        // The blocking supervisor owns a second lifecycle registration
        // until disposal, immediately before the process guard is dropped.
        assert_eq!(
            handler.active_lifecycles.load(Ordering::Acquire),
            usize::from(task) + usize::from(process)
        );
        assert_eq!(
            handler.active_processes.load(Ordering::Acquire),
            usize::from(process)
        );
        assert_eq!(
            handler.active_output_drains.load(Ordering::Acquire),
            usize::from(output)
        );
        let drain = if task {
            self.runtime
                .handle()
                .block_on(handler.drain_for_shutdown(Duration::ZERO))
        } else {
            self.runtime.block_on(handler.drain_for_shutdown(WAIT))
        };
        assert_eq!([drain.all_reaped, drain.output_drains_joined], row.drain);
        assert!(drain.secondary_errors.is_empty(), "{drain:?}");
    }

    fn observe(&self, stage: Stage, row: &Frame) {
        let resume = self.pause(Point::Child(stage));
        self.check(row);
        let command = if self.winner == Winner::Pending {
            Command::Resume(self.now)
        } else {
            Command::Cleanup(self.now)
        };
        resume.send(command).unwrap();
    }

    fn attach(&mut self, case: &Schedule) {
        for point in [
            Point::EntryToken,
            Point::EntryClock,
            Point::ExternalLock,
            Point::TokenLock,
            Point::FinalClock,
            Point::Spawn,
        ] {
            let resume = self.pause(point);
            if point == Point::Spawn {
                self.advance(case.at_spawn);
            }
            resume.send(Command::Resume(self.now)).unwrap();
        }
        let resume = self.pause(Point::Child(Stage::Spawned));
        let external = case.external.then(|| self.signals.contend_external());
        let token = (case.stop == Stop::Blocked).then(|| self.signals.contend_token());
        self.check(&case.rows[0]);
        resume.send(Command::Resume(self.now)).unwrap();
        self.observe(Stage::Attaching, &case.rows[0]);
        let resume = self.pause(Point::Child(Stage::Outer));
        if let Some(token) = token {
            token.join().unwrap();
        }
        self.check(&case.rows[1]);
        resume.send(Command::Resume(self.now)).unwrap();
        if let Some(external) = external {
            external.join().unwrap();
        }
        self.observe(Stage::Attached, &case.rows[2]);
    }

    fn watch(&mut self, case: &Schedule) {
        let resume = self.pause(Point::Child(Stage::Watching));
        self.advance(case.at_watch);
        match case.stop {
            Stop::Watching => self.signals.token.cancel(),
            Stop::Output => resume.send(Command::CancelOutput).unwrap(),
            _ => {}
        }
        self.check(&case.rows[3]);
        resume.send(Command::Resume(self.now)).unwrap();
        let selected = &case.rows[4];
        let resume = self.pause(Point::Child(selected.winner.stage()));
        if case.stop == Stop::Late {
            self.signals.token.cancel();
        }
        self.winner = selected.winner;
        self.check(selected);
        // Tree quiescence can require timed retries under load. The
        // choice is fixed, so let cleanup use real elapsed time.
        self.runtime
            .handle()
            .block_on(async { tokio::time::resume() });
        resume.send(Command::Cleanup(self.now)).unwrap();
        self.observe(Stage::Output, &case.rows[5]);
        self.observe(Stage::Joined, &case.rows[6]);
    }
}

fn replay(case: &Schedule) {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .start_paused(true)
        .build()
        .unwrap();
    let origin = runtime.block_on(async { Tick::now() });
    let dir = tempfile::tempdir().unwrap();
    let mut handler = handler(dir.path());
    let (sender, events) = mpsc::channel();
    handler.admission_probe = Some(Probe(sender));
    let signals = Signals {
        external: ProcessStartGate::new(),
        token: ProcessCancellation::new(),
        callers: Vec::new(),
    };
    let req = fixture(case, &signals, origin);
    let mut driver = Driver {
        runtime: &runtime,
        handler: &handler,
        events,
        signals,
        origin,
        now: origin,
        winner: Winner::Pending,
    };
    thread::scope(|scope| {
        let task = scope.spawn(|| runtime.block_on(drive(&handler, req, case.detached)));
        driver.attach(case);
        driver.watch(case);
        let result = task.join().unwrap();
        assert_eq!(result, (!case.detached).then_some(case.rows[7].winner));
        driver.check(&case.rows[7]);
    });
}

#[test]
fn owned_children_and_biased_polls_match_lean() {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .build()
        .unwrap();
    let mut polls = BTreeSet::new();
    let mut schedules = BTreeSet::new();
    for line in
        include_str!("../../../../../formal/HoiminOracle/corpus/child-lifecycle.jsonl").lines()
    {
        match serde_json::from_str(line).unwrap() {
            Input::Poll {
                schema,
                ready,
                winner,
            } => {
                assert_eq!(schema, 1);
                assert!(polls.insert(ready));
                assert_eq!(runtime.block_on(poll(ready)), winner, "{ready:?}");
            }
            Input::Child(case) => {
                assert_eq!(case.schema, 1);
                assert!(schedules.insert((
                    case.external,
                    case.stop,
                    case.detached,
                    case.at_spawn,
                    case.at_watch,
                    case.local
                )));
                replay(&case);
            }
        }
    }
    assert_eq!((polls.len(), schedules.len()), (16, 80));
}
