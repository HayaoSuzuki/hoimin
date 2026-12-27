//! Queue multiple mutant effects against the same external cancellation
//! gate. Each handler clone pauses in setup before its spawn check.
use std::collections::BTreeMap;
use std::sync::MutexGuard;

use hoimin_core::{MutantContext, ProcessLimits, ProcessTermination, RunProcess};

use super::*;
use crate::process::ProcessPause;

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "snake_case")]
enum Op {
    Record,
    Publish,
    Dispatch,
    Insert,
    Spawn,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct History {
    schema: u8,
    actions: Vec<(Op, usize)>,
    stages: Vec<Stage>,
    outstanding: Vec<Vec<usize>>,
    delayed: Option<Vec<Vec<usize>>>,
    first: u64,
    budget: Budget,
}

fn worker(id: usize) -> u32 {
    7 + u32::try_from(id).unwrap()
}

fn effect(id: usize) -> EffectId {
    EffectId(100 + u64::try_from(id).unwrap())
}

fn request(id: usize, control: &RunControl) -> PreparedWorkerProcess {
    let mut prepared: PreparedWorkerProcess = RunProcess {
        id: effect(id),
        context: MutantContext {
            worker: worker(id),
            run_id: "gate-pool".into(),
            mutant_id: format!("mutant-{id}"),
        },
        argv: super::super::successful_test_command()
            .iter()
            .map(|arg| dispatch_test_arg(arg))
            .collect(),
        cwd: Utf8PathBuf::from("."),
        limits: ProcessLimits {
            timeout: Duration::from_secs(5),
            max_output_bytes: 4096,
            max_memory_bytes: 512 * 1024 * 1024,
            max_processes: 16,
        },
    }
    .into();
    prepared.request = prepared.request.with_start_gate(control.start_gate());
    prepared
}

struct Pool<'a> {
    jobs: &'a Runtime,
    control: &'a RunControl,
    handler: ProcessHandler,
    sender: mpsc::Sender<ShellCompletion>,
    receiver: mpsc::Receiver<ShellCompletion>,
    tasks: JoinSet<()>,
    guard: Option<(usize, MutexGuard<'a, ()>)>,
    queued: BTreeMap<usize, Arc<ProcessPause>>,
    output_pauses: Vec<Arc<ProcessPause>>,
    joining: BTreeSet<usize>,
    stages: Vec<Stage>,
    _dir: tempfile::TempDir,
}

impl<'a> Pool<'a> {
    fn new(jobs: &'a Runtime, control: &'a RunControl, width: usize, delay_output: bool) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let (sender, receiver) = mpsc::channel(width);
        Self {
            jobs,
            control,
            handler: ProcessHandler::new(
                ResourceBackend::Portable(PortableBackend::for_tests()),
                Utf8PathBuf::from_path_buf(dir.path().to_owned()).unwrap(),
            ),
            sender,
            receiver,
            tasks: JoinSet::new(),
            guard: None,
            queued: BTreeMap::new(),
            output_pauses: (0..if delay_output { width } else { 0 })
                .map(|_| Arc::new(ProcessPause::default()))
                .collect(),
            joining: BTreeSet::new(),
            stages: vec![Stage::Idle; width],
            _dir: dir,
        }
    }

    fn dispatch(&mut self, id: usize) {
        assert!(self.guard.is_none());
        assert_eq!(self.stages[id], Stage::Idle);
        self.guard = accept_process_dispatch(self.control, &mut None, &mut Vec::new(), worker(id))
            .map(|guard| (id, guard));
        self.stages[id] = if self.guard.is_some() {
            Stage::Held
        } else {
            Stage::Refused
        };
    }

    fn insert(&mut self, id: usize) {
        let (owner, guard) = self.guard.take().unwrap();
        assert_eq!(owner, id);
        let mut handler = self.handler.clone();
        let pause = handler.pause_setup_for_tests();
        if let Some(output) = self.output_pauses.get(id) {
            handler.pause_before_output_join_for_tests(Arc::clone(output));
        }
        {
            let _entered = self.jobs.enter();
            spawn_process(
                &handler,
                request(id, self.control),
                self.sender.clone(),
                &mut self.tasks,
                guard,
                false,
            );
        }
        self.jobs.block_on(async {
            tokio::time::timeout(WAIT, pause.entered.notified())
                .await
                .unwrap();
        });
        assert!(self.queued.insert(id, pause).is_none());
        self.stages[id] = Stage::Queued;
    }

    // Several workers may be released together. Consume completions by
    // worker and effect ID, never by the order of the sends or joins.
    fn release(&mut self, group: &[(Op, usize)], published: bool) {
        assert!(self.guard.is_none());
        let mut remaining = BTreeSet::new();
        for &(op, id) in group {
            assert_eq!(op, Op::Spawn);
            assert!(remaining.insert(id));
            self.queued.remove(&id).unwrap().release.notify_one();
        }
        if !published && !self.output_pauses.is_empty() {
            self.jobs.block_on(async {
                tokio::time::timeout(WAIT, async {
                    for id in remaining {
                        self.output_pauses[id].entered.notified().await;
                        assert!(self.joining.insert(id));
                    }
                })
                .await
                .unwrap();
            });
        } else {
            self.complete(remaining);
        }
    }

    fn complete(&mut self, mut remaining: BTreeSet<usize>) {
        self.jobs.block_on(async {
            tokio::time::timeout(WAIT, async {
                while !remaining.is_empty() {
                    let Some(ShellCompletion::Process {
                        event,
                        context: WorkerProcessContext::Mutant(slot),
                    }) = self.receiver.recv().await
                    else {
                        panic!("missing mutant completion");
                    };
                    let id = remaining
                        .iter()
                        .copied()
                        .find(|&i| worker(i) == slot)
                        .expect("duplicate or unexpected worker completion");
                    remaining.remove(&id);
                    self.stages[id] = match event {
                        RunEvent::MutantFinished(value) => {
                            assert_eq!(value.id, effect(id));
                            assert_eq!(value.worker, Some(slot));
                            assert_eq!(value.termination, ProcessTermination::Exit(0));
                            Stage::Attempted
                        }
                        RunEvent::EffectFailed(error) => {
                            assert_eq!(error.id, effect(id));
                            assert_eq!(error.failure.code(), "process.cancelled.before_spawn");
                            Stage::Cancelled
                        }
                        other => panic!("unexpected event {other:?}"),
                    };
                    self.tasks.join_next().await.unwrap().unwrap();
                }
            })
            .await
            .unwrap();
        });
    }

    fn check(&mut self, expected: &[usize]) {
        // Use admitted IDs minus observed completions, including workers
        // still awaiting output. Within a group only the last row is stable.
        let outstanding: Vec<_> = self
            .stages
            .iter()
            .enumerate()
            .filter_map(|(id, stage)| (*stage == Stage::Queued).then_some(id))
            .collect();
        assert_eq!(outstanding, expected);
        assert_eq!(self.tasks.len(), expected.len());
        assert!(self.receiver.try_recv().is_err());
        assert_eq!(
            self.control.start_gate().spawn_gate_held_for_tests(),
            self.guard.is_some()
        );
        if !self.tasks.is_empty() {
            let report = self
                .jobs
                .block_on(self.handler.drain_for_shutdown(Duration::ZERO));
            assert!(!report.all_reaped);
            assert!(!report.output_drains_joined);
        }
    }

    fn finish(&mut self, history: &History) {
        // Late cancellations must arrive even while earlier workers have
        // reaped their children but have not joined the output tasks.
        let joining = std::mem::take(&mut self.joining);
        for &id in &joining {
            self.output_pauses[id].release.notify_one();
        }
        self.complete(joining);
        assert!(self.tasks.is_empty());
        assert!(self.guard.is_none());
        assert!(self.receiver.try_recv().is_err());
        assert_eq!(self.stages, history.stages, "{history:?}");
        let report = self.jobs.block_on(self.handler.drain_for_shutdown(WAIT));
        assert!(
            report.all_reaped && report.output_drains_joined,
            "{report:?}"
        );
        assert_eq!(report.secondary_errors, [] as [String; 0]);
    }
}

fn replay_pool(history: &History, jobs: &Runtime, clock: &Runtime, delay_output: bool) {
    let width = history.stages.len();
    let checkpoints = if delay_output {
        history.delayed.as_ref().unwrap()
    } else {
        &history.outstanding
    };
    assert_eq!(checkpoints.len(), history.actions.len());
    let control = RunControl::new();
    let origin = clock.block_on(async { Instant::now() });
    let mut pool = Pool::new(jobs, &control, width, delay_output);
    let mut expected = Vec::new();
    assert!(
        pool.handler
            .observe_registrations_for_tests()
            .lock()
            .unwrap()
            .is_empty()
    );
    let mut callers: [Option<Caller>; 2] = [None, None];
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
    let mut first = None;
    let mut published = false;
    let mut index = 0;
    while index < history.actions.len() {
        let (op, id) = history.actions[index];
        match op {
            Op::Record => {
                let tick = 3 + u64::try_from(index).unwrap();
                let at = origin + Duration::from_secs(tick);
                clock.block_on(async { tokio::time::advance(at - Instant::now()).await });
                first.get_or_insert(tick);
                assert!(callers[id].is_none());
                callers[id] = Some(Caller::start(control.clone(), clock.handle().clone()));
            }
            Op::Publish => {
                assert!(pool.guard.is_none());
                callers[id].take().unwrap().publish();
                published = true;
            }
            Op::Dispatch => pool.dispatch(id),
            Op::Insert => {
                expected.push(effect(id));
                pool.insert(id);
            }
            Op::Spawn => {
                let mut end = index + 1;
                if width == 4 {
                    while history
                        .actions
                        .get(end)
                        .is_some_and(|(next, _)| *next == Op::Spawn)
                    {
                        end += 1;
                    }
                }
                pool.release(&history.actions[index..end], published);
                index = end - 1;
            }
        }
        // Compare the cumulative log even after a registration has
        // finished. Equal activity counts can hide a wrong effect ID.
        assert_eq!(
            *pool
                .handler
                .observe_registrations_for_tests()
                .lock()
                .unwrap(),
            expected,
            "gate checkpoint {index}: {history:?}"
        );
        pool.check(&checkpoints[index]);
        notice.check(first, published, origin);
        index += 1;
    }
    assert_eq!(first, Some(history.first));
    assert!(callers.iter().all(Option::is_none));
    assert!(
        waiter
            .as_mut()
            .poll(&mut Context::from_waker(&waker))
            .is_ready()
    );
    assert!(control.begin_dispatch().is_none());
    check_budget(&control, origin, 16, &history.budget);
    pool.finish(history);
}

#[test]
fn queued_mutants_match_lean_across_publication() {
    let jobs = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(4)
        .enable_all()
        .build()
        .unwrap();
    let clock = tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .start_paused(true)
        .build()
        .unwrap();
    let mut seen = BTreeSet::new();
    let mut groups = BTreeSet::new();
    let mut pairs = 0;
    for line in
        include_str!("../../../../../../formal/HoiminOracle/corpus/cancellation-pool.jsonl").lines()
    {
        let history: History = serde_json::from_str(line).unwrap();
        assert_eq!(history.schema, 2);
        assert_eq!(history.delayed.is_some(), history.stages.len() == 4);
        match history.stages.len() {
            2 => pairs += 1,
            4 => {
                let subset: Vec<_> = history
                    .stages
                    .iter()
                    .map(|stage| match stage {
                        Stage::Attempted => true,
                        Stage::Cancelled => false,
                        other => panic!("invalid group outcome {other:?}"),
                    })
                    .collect();
                assert!(groups.insert(subset));
                replay_pool(&history, &jobs, &clock, true);
            }
            width => panic!("unknown worker count {width}"),
        }
        replay_pool(&history, &jobs, &clock, false);
        assert!(seen.insert(history.actions));
    }
    assert_eq!((pairs, groups.len()), (902, 16));
}
