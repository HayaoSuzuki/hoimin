//! The current-thread runtime cannot poll a submitted task until this
//! driver yields. A zero-budget drain completes in the same poll.
use serde::Deserialize;
use tokio::runtime::Runtime;

use super::*;
use crate::process::ProcessPause;

const WAIT: Duration = Duration::from_secs(10);

fn process(dir: &tempfile::TempDir) -> Arc<ProcessHandler> {
    Arc::new(ProcessHandler::new(
        ResourceBackend::Portable(PortableBackend::for_tests()),
        Utf8PathBuf::from_path_buf(dir.path().to_owned()).unwrap(),
    ))
}

async fn check(process: &ProcessHandler, idle: bool) {
    let report = process.drain_for_shutdown(Duration::ZERO).await;
    assert_eq!(report.all_reaped, idle, "{report:?}");
    assert_eq!(report.output_drains_joined, idle, "{report:?}");
    assert_eq!(report.secondary_errors.len(), usize::from(idle));
}

#[tokio::test(flavor = "current_thread")]
async fn submitted_worker_is_visible_until_abort_is_observed() {
    for (prepared, _) in worker_dispatch_requests(Vec::new()) {
        let dir = tempfile::tempdir().unwrap();
        let process = process(&dir);
        let control = RunControl::new();
        let (sender, mut receiver) = mpsc::channel(1);
        let mut tasks = JoinSet::new();
        spawn_process(
            &process,
            prepared,
            sender,
            &mut tasks,
            control.begin_dispatch().unwrap(),
            false,
        );
        control.cancel();
        check(&process, false).await;
        tasks.abort_all();
        check(&process, false).await;
        assert!(tasks.join_next().await.unwrap().unwrap_err().is_cancelled());
        assert!(receiver.recv().await.is_none());
        check(&process, true).await;
    }
}

#[tokio::test(flavor = "current_thread")]
async fn abort_after_first_poll_leaves_the_owned_registration_active() {
    for (prepared, _) in worker_dispatch_requests(Vec::new()) {
        let dir = tempfile::tempdir().unwrap();
        let mut process = process(&dir);
        let entry = Arc::get_mut(&mut process).unwrap().pause_entry_for_tests();
        let control = RunControl::new();
        let (sender, mut receiver) = mpsc::channel(1);
        let mut tasks = JoinSet::new();
        spawn_process(
            &process,
            prepared,
            sender,
            &mut tasks,
            control.begin_dispatch().unwrap(),
            false,
        );
        tokio::time::timeout(WAIT, entry.entered.notified())
            .await
            .unwrap();
        tasks.abort_all();
        assert!(tasks.join_next().await.unwrap().unwrap_err().is_cancelled());
        assert!(receiver.recv().await.is_none());
        check(&process, false).await;
        entry.release.notify_one();
        let report = process.drain_for_shutdown(WAIT).await;
        assert!(
            report.all_reaped && report.output_drains_joined,
            "{report:?}"
        );
        assert!(report.secondary_errors.is_empty(), "{report:?}");
    }
}

#[tokio::test]
async fn an_unpolled_public_run_still_has_no_activity() {
    let dir = tempfile::tempdir().unwrap();
    let process = process(&dir);
    for (prepared, _) in worker_dispatch_requests(Vec::new()) {
        let future = process.run(prepared.request);
        check(&process, true).await;
        drop(future);
        check(&process, true).await;
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, Ord, PartialEq, PartialOrd)]
#[serde(rename_all = "snake_case")]
enum Op {
    Submit,
    Poll,
    Abort,
    Drop,
    Finish,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Row {
    worker: usize,
    op: Op,
    active: usize,
    idle: bool,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
    rows: Vec<Row>,
}

struct Worker<'a> {
    runtime: &'a Runtime,
    process: ProcessHandler,
    entry: Arc<ProcessPause>,
    prepared: Option<PreparedWorkerProcess>,
    tasks: JoinSet<()>,
    receiver: Option<mpsc::Receiver<ShellCompletion>>,
}

impl<'a> Worker<'a> {
    fn new(
        runtime: &'a Runtime,
        mut process: ProcessHandler,
        prepared: PreparedWorkerProcess,
    ) -> Self {
        let entry = process.pause_entry_for_tests();
        Self {
            runtime,
            process,
            entry,
            prepared: Some(prepared),
            tasks: JoinSet::new(),
            receiver: None,
        }
    }

    fn submit(&mut self, control: &RunControl, token: &ProcessCancellation) {
        let mut prepared = self.prepared.take().unwrap();
        prepared.request = prepared
            .request
            .with_start_gate(control.start_gate())
            .with_cancellation(token.clone());
        let (sender, receiver) = mpsc::channel(1);
        self.receiver = Some(receiver);
        let _entered = self.runtime.enter();
        spawn_process(
            &self.process,
            prepared,
            sender,
            &mut self.tasks,
            control.begin_dispatch().unwrap(),
            false,
        );
    }

    fn drive(&mut self, op: Op) {
        if op == Op::Abort {
            // Do not run the executor here. An abort request and the
            // actual drop of the future are different observations.
            self.tasks.abort_all();
            return;
        }
        self.runtime.block_on(async {
            tokio::time::timeout(WAIT, async {
                match op {
                    Op::Poll => self.entry.entered.notified().await,
                    Op::Drop => {
                        assert!(
                            self.tasks
                                .join_next()
                                .await
                                .unwrap()
                                .unwrap_err()
                                .is_cancelled()
                        );
                        assert!(self.receiver.take().unwrap().recv().await.is_none());
                    }
                    Op::Finish => {
                        let before = self.process.active_lifecycles_for_tests();
                        self.entry.release.notify_one();
                        if let Some(mut receiver) = self.receiver.take() {
                            let Some(ShellCompletion::Process {
                                event: RunEvent::EffectFailed(error),
                                ..
                            }) = receiver.recv().await
                            else {
                                panic!("expected a cancelled process");
                            };
                            assert_eq!(error.failure.code(), "process.cancelled.before_spawn");
                            self.tasks.join_next().await.unwrap().unwrap();
                        } else {
                            // Only this executor advances. After the waiter
                            // detached, the lifecycle itself owns the guard.
                            while self.process.active_lifecycles_for_tests() == before {
                                tokio::task::yield_now().await;
                            }
                        }
                    }
                    Op::Submit | Op::Abort => unreachable!(),
                }
            })
            .await
            .unwrap();
        });
    }
}

fn replay(case: &Case, jobs: &[Runtime; 2], observer: &Runtime, publish: bool) {
    let dir = tempfile::tempdir().unwrap();
    let handler = process(&dir);
    let control = RunControl::new();
    let token = ProcessCancellation::new();
    let [(a, _), (b, _)] = worker_dispatch_requests(Vec::new());
    let mut workers = [
        Worker::new(&jobs[0], handler.as_ref().clone(), a),
        Worker::new(&jobs[1], handler.as_ref().clone(), b),
    ];
    for (i, row) in case.rows.iter().enumerate() {
        let worker = &mut workers[row.worker];
        if row.op == Op::Submit {
            worker.submit(&control, &token);
        } else {
            worker.drive(row.op);
        }
        if i == 1 {
            token.cancel();
            if publish {
                control.cancel();
                assert!(control.begin_dispatch().is_none());
            }
        }
        assert_eq!(
            handler.active_lifecycles_for_tests(),
            row.active,
            "{case:?}"
        );
        observer.block_on(check(&handler, row.idle));
    }
    for worker in workers {
        assert!(worker.tasks.is_empty() && worker.receiver.is_none());
    }
}

#[test]
fn two_submitted_workers_match_every_lean_interleaving() {
    let runtime = || {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
    };
    let jobs = [runtime(), runtime()];
    let observer = runtime();
    let mut seen = std::collections::BTreeSet::new();
    let mut steps = 0;
    for line in
        include_str!("../../../../../formal/HoiminOracle/corpus/dispatch-registration.jsonl")
            .lines()
    {
        let case: Case = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 1);
        assert!(
            seen.insert(
                case.rows
                    .iter()
                    .map(|r| (r.worker, r.op))
                    .collect::<Vec<_>>()
            )
        );
        for publish in [true, false] {
            replay(&case, &jobs, &observer, publish);
            steps += case.rows.len();
        }
    }
    assert_eq!((seen.len(), steps), (154, 2648));
}
