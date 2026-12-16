//! Replay the shared external gate, process token and absolute deadline
//! through `worker_process_request` and two real owned process lifecycles.
use hoimin_core::{MutantContext, ProcessLimits, RunProcess};

use super::*;
use crate::process::{ProcessCancellation, ProcessPause};
use crate::shell::{ShellContext, worker_process_request};

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "snake_case")]
enum Op {
    Publish,
    Stop,
    Enter(usize),
    Admit(usize),
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum Phase {
    Queued,
    Setup,
    EntryCancelled,
    EntryExpired,
    Cancelled,
    Expired,
    Attempted,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Schedule {
    schema: u8,
    deadline: u64,
    rows: Vec<(Op, Phase, Phase)>,
}

#[derive(Debug, Clone, Copy)]
enum Timing {
    Nanoseconds,
    Tied,
}

impl Timing {
    fn cutoff(self, deadline: u64) -> Duration {
        match self {
            Self::Nanoseconds => Duration::from_nanos(deadline),
            Self::Tied => Duration::from_secs(1),
        }
    }

    // Preserve the strict comparison at every operation. In the second
    // replay all early steps share one instant and all late steps land
    // exactly on the deadline, including steps originally past it.
    fn elapsed(self, tick: u64, deadline: u64) -> Duration {
        match self {
            Self::Nanoseconds => Duration::from_nanos(tick),
            Self::Tied if tick < deadline => Duration::ZERO,
            Self::Tied => self.cutoff(deadline),
        }
    }
}

struct Worker {
    entry: Arc<ProcessPause>,
    setup: Arc<ProcessPause>,
    spool: Utf8PathBuf,
    handler: Arc<ProcessHandler>,
}

fn effect(id: usize) -> EffectId {
    EffectId(50 + u64::try_from(id).unwrap())
}

struct Replay {
    control: RunControl,
    token: ProcessCancellation,
    tasks: JoinSet<()>,
    receiver: mpsc::Receiver<ShellCompletion>,
    workers: [Worker; 2],
    phases: [Phase; 2],
    _dir: tempfile::TempDir,
}

impl Replay {
    fn queue(context: &ShellContext, deadline: Instant) -> Self {
        let control = RunControl::new();
        let token = ProcessCancellation::new();
        let (sender, receiver) = mpsc::channel(2);
        let mut tasks = JoinSet::new();
        let dir = tempfile::tempdir().unwrap();
        // Reaching the missing executable gives a distinct spawn error
        // without racing the run timeout against a child exit.
        let missing = dir.path().join("missing-fixture-executable");
        let workers = std::array::from_fn(|id| {
            let spool = Utf8PathBuf::from_path_buf(dir.path().join(id.to_string())).unwrap();
            let mut handler = ProcessHandler::new(
                ResourceBackend::Portable(PortableBackend::for_tests()),
                spool.clone(),
            );
            let entry = handler.pause_entry_for_tests();
            let setup = handler.pause_setup_for_tests();
            let handler = Arc::new(handler);
            let worker = u32::try_from(id).unwrap();
            let request = RunProcess {
                id: effect(id),
                context: MutantContext {
                    worker,
                    run_id: "timed".into(),
                    mutant_id: format!("mutant-{id}"),
                },
                argv: vec![dispatch_test_arg(missing.as_os_str())],
                cwd: Utf8PathBuf::from("."),
                limits: ProcessLimits {
                    timeout: Duration::from_secs(5),
                    max_output_bytes: 4096,
                    max_memory_bytes: 512 * 1024 * 1024,
                    max_processes: 16,
                },
            };
            let prepared = worker_process_request(
                context,
                request.id,
                request,
                token.clone(),
                Some((control.start_gate(), deadline)),
            )
            .unwrap();
            let guard =
                accept_process_dispatch(&control, &mut None, &mut Vec::new(), worker).unwrap();
            spawn_process(
                Arc::clone(&handler),
                prepared,
                sender.clone(),
                &mut tasks,
                guard,
                false,
            );
            Worker {
                entry,
                setup,
                spool,
                handler,
            }
        });
        Self {
            control,
            token,
            tasks,
            receiver,
            workers,
            phases: [Phase::Queued; 2],
            _dir: dir,
        }
    }

    async fn release(&mut self, id: usize, entering: bool) {
        let worker = &self.workers[id];
        let completion = if entering {
            assert_eq!(self.phases[id], Phase::Queued);
            worker.entry.release.notify_one();
            tokio::select! {
                () = worker.setup.entered.notified() => {
                    self.phases[id] = Phase::Setup;
                    return;
                }
                event = self.receiver.recv() => event,
            }
        } else {
            assert_eq!(self.phases[id], Phase::Setup);
            worker.setup.release.notify_one();
            self.receiver.recv().await
        };
        let Some(ShellCompletion::Process {
            context: WorkerProcessContext::Mutant(slot),
            event: RunEvent::EffectFailed(error),
        }) = completion
        else {
            panic!("expected an admission rejection or missing executable");
        };
        assert_eq!(slot, u32::try_from(id).unwrap());
        assert_eq!(error.id, effect(id));
        self.tasks.join_next().await.unwrap().unwrap();
        self.phases[id] = match (entering, error.failure.code()) {
            (true, "process.cancelled.before_spawn") => Phase::EntryCancelled,
            (true, "process.deadline.before_spawn") => Phase::EntryExpired,
            (false, "process.cancelled.before_spawn") => Phase::Cancelled,
            (false, "process.deadline.before_spawn") => Phase::Expired,
            (false, "process.spawn") => Phase::Attempted,
            other => panic!("unexpected process failure {other:?}"),
        };
    }

    async fn check(&self, expected: [Phase; 2], schedule: &Schedule, timing: Timing) {
        assert_eq!(self.phases, expected, "{timing:?} {schedule:?}");
        let mut active = 0;
        for (phase, worker) in expected.into_iter().zip(&self.workers) {
            let prepared = matches!(phase, Phase::Cancelled | Phase::Expired | Phase::Attempted);
            assert_eq!(worker.spool.exists(), prepared);
            if matches!(phase, Phase::Queued | Phase::Setup) {
                active += 1;
                let report = worker.handler.drain_for_shutdown(Duration::ZERO).await;
                assert!(!report.all_reaped && !report.output_drains_joined);
            }
        }
        assert_eq!(self.tasks.len(), active);
    }

    async fn run(context: &ShellContext, schedule: &Schedule, timing: Timing) -> Self {
        let origin = Instant::now();
        let mut pair = Self::queue(context, origin + timing.cutoff(schedule.deadline));
        for worker in &pair.workers {
            worker.entry.entered.notified().await;
        }
        let mut published = None;
        let mut stopped = false;
        for (index, &(op, first, second)) in schedule.rows.iter().enumerate() {
            let tick = u64::try_from(index + 1).unwrap();
            let now = origin + timing.elapsed(tick, schedule.deadline);
            if now > Instant::now() {
                tokio::time::advance(now - Instant::now()).await;
            }
            assert_eq!(Instant::now(), now);
            match op {
                Op::Publish => {
                    pair.control.cancel();
                    assert!(published.replace(now).is_none());
                }
                Op::Stop => {
                    assert!(!stopped);
                    pair.token.cancel();
                    stopped = true;
                }
                Op::Enter(id) => pair.release(id, true).await,
                Op::Admit(id) => pair.release(id, false).await,
            }
            pair.check([first, second], schedule, timing).await;
            assert_eq!(Instant::now(), now, "{schedule:?}");
            assert_eq!(pair.control.is_cancelled(), published.is_some());
            assert_eq!(*pair.control.cancelled_at.lock().unwrap(), published);
            assert_eq!(pair.token.is_cancelled(), stopped);
        }
        assert!(pair.tasks.is_empty());
        assert!(matches!(
            pair.receiver.try_recv(),
            Err(mpsc::error::TryRecvError::Disconnected)
        ));
        pair
    }

    async fn finish(self) {
        for worker in &self.workers {
            let report = worker.handler.drain_for_shutdown(WAIT).await;
            assert!(
                report.all_reaped && report.output_drains_joined,
                "{report:?}"
            );
            assert_eq!(report.secondary_errors, [] as [String; 0]);
        }
    }
}

#[tokio::test]
async fn shared_cutoff_and_both_signals_match_lean() {
    let (_project, _managed, context, _, _) = super::super::context_with_workers(2).await;
    let mut seen = BTreeSet::new();
    let mut steps = 0;
    for line in
        include_str!("../../../../../../formal/HoiminOracle/corpus/timed-admission.jsonl").lines()
    {
        let schedule: Schedule = serde_json::from_str(line).unwrap();
        assert_eq!(schedule.schema, 1);
        let actions: Vec<_> = schedule.rows.iter().map(|row| row.0).collect();
        assert!(seen.insert((schedule.deadline, actions)));
        for timing in [Timing::Nanoseconds, Timing::Tied] {
            steps += schedule.rows.len();
            // Keep the paused runtime runnable during filesystem and backend
            // work so auto-advance cannot jump to a pending timer.
            tokio::time::pause();
            let started = std::time::Instant::now();
            let mut run = Box::pin(Replay::run(&context, &schedule, timing));
            let pair = loop {
                tokio::select! {
                    result = &mut run => break result,
                    () = tokio::task::yield_now() => assert!(started.elapsed() < WAIT, "{schedule:?}"),
                }
            };
            // The drain can sleep while a detached supervisor is closing.
            tokio::time::resume();
            pair.finish().await;
        }
    }
    assert_eq!((seen.len(), steps), (704, 7004));
}
