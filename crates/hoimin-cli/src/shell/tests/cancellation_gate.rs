//! Replay two racing `RunControl::cancel` calls and a real process task.
//! The clock runtime controls request timestamps. The separate, unpaused
//! current-thread runtime polls the inserted task only at the spawn step.
use std::collections::BTreeSet;
use std::sync::{Arc, OnceLock, mpsc as sync};
use std::task::{Context, Wake, Waker};
use std::time::Duration;

use serde::Deserialize;
use tokio::runtime::Runtime;
use tokio::time::Instant;

use super::{
    EffectId, JoinSet, PortableBackend, PreparedWorkerProcess, ProcessHandler, ResourceBackend,
    RunControl, RunEvent, ShellCompletion, ShutdownBudget, ShutdownCause, Utf8PathBuf,
    WorkerProcessContext, accept_process_dispatch, dispatch_test_arg, mpsc, spawn_process,
    worker_dispatch_requests,
};

mod pool;
mod timed;

const WAIT: Duration = Duration::from_secs(10);

#[derive(Clone, Debug)]
pub(in crate::shell) struct Pause(sync::Sender<sync::Sender<()>>);

impl Pause {
    pub(in crate::shell) fn after_record(&self) {
        let (release, wait) = sync::channel();
        // The driver drops the channel when an earlier assertion fails.
        if self.0.send(release).is_ok() {
            assert_ne!(
                wait.recv_timeout(WAIT),
                Err(sync::RecvTimeoutError::Timeout)
            );
        }
    }
}

pub(super) struct Caller {
    release: sync::Sender<()>,
    returned: sync::Receiver<()>,
    task: std::thread::JoinHandle<()>,
}

impl Caller {
    pub(super) fn start(mut control: RunControl, handle: tokio::runtime::Handle) -> Self {
        let (recorded, ready) = sync::channel();
        let (done, returned) = sync::channel();
        control.cancel_recorded = Some(Pause(recorded));
        let task = std::thread::spawn(move || {
            let _clock = handle.enter();
            control.cancel();
            let _ = done.send(());
        });
        let release = ready.recv_timeout(WAIT).unwrap();
        Self {
            release,
            returned,
            task,
        }
    }

    pub(super) fn publish(self) {
        self.release.send(()).unwrap();
        self.returned.recv_timeout(WAIT).unwrap();
        self.task.join().unwrap();
    }
}

// Observe publication inside the wake itself, before a subsequent poll
// can conceal a notification delivered too early.
struct AtWake {
    control: RunControl,
    first: OnceLock<(bool, bool, Option<Instant>)>,
}

impl AtWake {
    fn check(&self, recorded: Option<u64>, published: bool, origin: Instant) {
        let first = recorded.map(|n| origin + Duration::from_secs(n));
        assert_eq!(*self.control.cancelled_at.lock().unwrap(), first);
        assert_eq!(self.control.is_cancelled(), published);
        assert_eq!(
            self.first.get().copied(),
            published.then_some((true, true, first))
        );
        let mut late = std::pin::pin!(self.control.cancelled());
        assert_eq!(
            late.as_mut()
                .poll(&mut Context::from_waker(Waker::noop()))
                .is_ready(),
            published
        );
    }
}

impl Wake for AtWake {
    fn wake(self: Arc<Self>) {
        self.first.get_or_init(|| {
            (
                self.control.is_cancelled(),
                self.control.start_gate().spawn_gate_held_for_tests(),
                *self.control.cancelled_at.lock().unwrap(),
            )
        });
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
enum Action {
    Record { caller: usize, tick: u64 },
    Publish { caller: usize },
    Dispatch,
    Insert,
    Spawn,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Stage {
    Idle,
    Held,
    Queued,
    Refused,
    Attempted,
    Cancelled,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Row {
    action: Action,
    stage: Stage,
    first: Option<u64>,
    pending: Vec<usize>,
    published: bool,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Budget {
    cause: String,
    due: u64,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
    rows: Vec<Row>,
    budget: Budget,
}

fn check_budget(control: &RunControl, origin: Instant, observed: u64, expected: &Budget) {
    let cause = match expected.cause.as_str() {
        "cancellation" => ShutdownCause::Cancellation,
        "timeout" => ShutdownCause::TotalTimeout,
        other => panic!("unexpected budget {other}"),
    };
    let mut active = None;
    let result = control.establish_event_shutdown_budget(
        &mut active,
        &RunEvent::CancellationRequested,
        origin + Duration::from_secs(5),
        origin + Duration::from_secs(observed),
        Duration::from_secs(3),
    );
    assert_eq!(
        result,
        Some(ShutdownBudget {
            cause,
            deadline: origin + Duration::from_secs(expected.due),
        })
    );
    assert_eq!(result, active);
}

fn run_task(
    jobs: &Runtime,
    receiver: &mut mpsc::Receiver<ShellCompletion>,
    tasks: &mut JoinSet<()>,
    expected: WorkerProcessContext,
) -> Stage {
    jobs.block_on(async {
        let completion = tokio::time::timeout(WAIT, receiver.recv())
            .await
            .unwrap()
            .unwrap();
        tasks.join_next().await.unwrap().unwrap();
        let ShellCompletion::Process { event, context } = completion else {
            panic!("unexpected completion type");
        };
        assert_eq!(context, expected);
        match (event, context) {
            (RunEvent::EffectFailed(error), _) => {
                assert_eq!(error.id, EffectId(9));
                assert_eq!(error.failure.code(), "process.cancelled.before_spawn");
                Stage::Cancelled
            }
            (RunEvent::BaselineFinished(value), WorkerProcessContext::Baseline(worker))
            | (RunEvent::MutantFinished(value), WorkerProcessContext::Mutant(worker)) => {
                assert_eq!(value.id, EffectId(9));
                assert_eq!(value.worker, Some(worker));
                assert_eq!(value.termination, hoimin_core::ProcessTermination::Exit(0));
                Stage::Attempted
            }
            other => panic!("unexpected completion {other:?}"),
        }
    })
}

fn replay(case: &Case, mut prepared: PreparedWorkerProcess, jobs: &Runtime, clock: &Runtime) {
    let control = RunControl::new();
    let origin = clock.block_on(async { Instant::now() });
    let gate = control.start_gate();
    prepared.request = prepared.request.with_start_gate(gate.clone());
    let context = prepared.context;
    let mut request = Some(prepared);
    let dir = tempfile::tempdir().unwrap();
    let handler = Arc::new(ProcessHandler::new(
        ResourceBackend::Portable(PortableBackend::for_tests()),
        Utf8PathBuf::from_path_buf(dir.path().to_owned()).unwrap(),
    ));
    let mut callers: [Option<Caller>; 2] = [None, None];
    let mut guard = None;
    let mut tasks = JoinSet::new();
    let (sender, mut receiver) = mpsc::channel(1);
    let notice = Arc::new(AtWake {
        control: control.clone(),
        first: OnceLock::new(),
    });
    let waker = Waker::from(notice.clone());
    let mut waiter = std::pin::pin!(control.cancelled());
    assert!(
        waiter
            .as_mut()
            .poll(&mut Context::from_waker(&waker))
            .is_pending()
    );
    let mut stage = Stage::Idle;
    for (index, row) in case.rows.iter().enumerate() {
        let tick = 3 + u64::try_from(index).unwrap();
        clock.block_on(tokio::time::advance(Duration::from_secs(if index == 0 {
            3
        } else {
            1
        })));
        match row.action {
            Action::Record {
                caller,
                tick: recorded,
            } => {
                assert_eq!(recorded, tick);
                assert!(callers[caller].is_none());
                callers[caller] = Some(Caller::start(control.clone(), clock.handle().clone()));
            }
            Action::Publish { caller } => {
                assert!(guard.is_none());
                callers[caller].take().unwrap().publish();
            }
            Action::Dispatch => {
                guard = match context {
                    WorkerProcessContext::Baseline(_) => control.begin_dispatch(),
                    WorkerProcessContext::Mutant(worker) => {
                        accept_process_dispatch(&control, &mut None, &mut Vec::new(), worker)
                    }
                };
                stage = if guard.is_some() {
                    Stage::Held
                } else {
                    Stage::Refused
                };
            }
            Action::Insert => {
                let _entered = jobs.enter();
                spawn_process(
                    &handler,
                    request.take().unwrap(),
                    sender.clone(),
                    &mut tasks,
                    guard.take().unwrap(),
                    false,
                );
                stage = Stage::Queued;
            }
            Action::Spawn => stage = run_task(jobs, &mut receiver, &mut tasks, context),
        }
        assert_eq!(stage, row.stage, "{row:?}");
        assert_eq!(tasks.len(), usize::from(stage == Stage::Queued));
        let pending: Vec<_> = (0..2).rev().filter(|&i| callers[i].is_some()).collect();
        assert_eq!(pending, row.pending);
        assert_eq!(gate.is_cancelled(), row.published);
        assert_eq!(gate.spawn_gate_held_for_tests(), row.stage == Stage::Held);
        notice.check(row.first, row.published, origin);
    }
    assert!(
        waiter
            .as_mut()
            .poll(&mut Context::from_waker(&waker))
            .is_ready()
    );
    assert!(guard.is_none());
    assert!(control.begin_dispatch().is_none());
    check_budget(&control, origin, 10, &case.budget);
}

#[test]
fn racing_cancellations_and_two_spawn_checks_match_lean() {
    let jobs = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let clock = tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .start_paused(true)
        .build()
        .unwrap();
    let argv = super::successful_test_command()
        .iter()
        .map(|arg| dispatch_test_arg(arg))
        .collect::<Vec<_>>();
    let mut seen = BTreeSet::new();
    let mut counts = [0; 3];
    for line in
        include_str!("../../../../../formal/HoiminOracle/corpus/cancellation-gate.jsonl").lines()
    {
        let case: Case = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 1);
        assert!(seen.insert(case.rows.iter().map(|r| r.action).collect::<Vec<_>>()));
        let index = match case.rows.last().unwrap().stage {
            Stage::Refused => 0,
            Stage::Cancelled => 1,
            Stage::Attempted => 2,
            other => panic!("unfinished history {other:?}"),
        };
        counts[index] += 1;
        for (request, _) in worker_dispatch_requests(argv.clone()) {
            replay(&case, request, &jobs, &clock);
        }
    }
    assert_eq!(counts, [7, 33, 24]);
}
