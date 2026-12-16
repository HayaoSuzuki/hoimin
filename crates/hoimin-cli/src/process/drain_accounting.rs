//! Run each ordered pair of guard states on clones of one handler.
//! Every transition uses the production guards and the public drain.
use std::collections::{BTreeSet, VecDeque};
use std::ffi::OsStr;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use hoimin_core::EffectId;
use serde::Deserialize;

use super::coverage_tests::{handler, request};
use super::tests::native_test_arg;
use super::{
    ActiveCounter, BlockingOwner, CompletionGuard, ProcessHandler, ProcessPause, ProcessTermination,
};

const WAIT: Duration = Duration::from_secs(10);

#[derive(Clone, Copy, Debug, Deserialize, Eq, Ord, PartialEq, PartialOrd)]
#[serde(rename_all = "snake_case")]
enum Event {
    Register,
    Prepare,
    Spawn,
    Watch,
    Dispose,
    Reaped,
    LostReap,
    Joined,
    LostJoin,
    Finish,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Observation {
    active: [usize; 3],
    lost: [bool; 2],
    idle: bool,
    report: [bool; 2],
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Row {
    schema: u8,
    edges: Vec<(Event, usize)>,
    pairs: Vec<Observation>,
}

fn paths(graph: &[Row]) -> Vec<Vec<Event>> {
    let mut paths = vec![None; graph.len()];
    paths[0] = Some(Vec::new());
    let mut queue = VecDeque::from([0]);
    while let Some(id) = queue.pop_front() {
        let row = &graph[id];
        assert_eq!(row.schema, 1);
        assert_eq!(row.pairs.len(), graph.len());
        let mut labels = BTreeSet::new();
        for &(event, next) in &row.edges {
            assert!(labels.insert(event));
            if paths[next].is_none() {
                let mut path = paths[id].clone().unwrap();
                path.push(event);
                paths[next] = Some(path);
                queue.push_back(next);
            }
        }
    }
    paths.into_iter().map(Option::unwrap).collect()
}

#[derive(Default)]
struct Worker<'a> {
    task: Option<ActiveCounter<Arc<AtomicUsize>>>,
    owner: Option<BlockingOwner<()>>,
    process: Option<CompletionGuard<'a>>,
    output: Option<CompletionGuard<'a>>,
}

impl<'a> Worker<'a> {
    async fn step(&mut self, handler: &'a ProcessHandler, event: Event) {
        match event {
            Event::Register => {
                assert!(self.task.is_none());
                self.task = Some(ActiveCounter::enter(Arc::clone(&handler.active_lifecycles)));
            }
            Event::Prepare => {
                assert!(self.owner.is_none() && self.task.is_some());
                self.owner = Some(BlockingOwner::new(
                    (),
                    Arc::clone(&handler.active_lifecycles),
                ));
            }
            Event::Spawn => {
                assert!(self.process.is_none() && self.owner.is_some());
                self.process = Some(CompletionGuard::enter(
                    &handler.active_processes,
                    &handler.process_reap_failed,
                ));
            }
            Event::Watch => {
                assert!(self.output.is_none() && self.process.is_some());
                self.output = Some(CompletionGuard::enter(
                    &handler.active_output_drains,
                    &handler.output_drain_failed,
                ));
            }
            Event::Dispose => {
                self.owner
                    .take()
                    .unwrap()
                    .finish(EffectId(80))
                    .await
                    .unwrap();
            }
            Event::Reaped | Event::LostReap => {
                let mut process = self.process.take().unwrap();
                if event == Event::Reaped {
                    process.complete();
                }
            }
            Event::Joined | Event::LostJoin => {
                let mut output = self.output.take().unwrap();
                if event == Event::Joined {
                    output.complete();
                }
            }
            Event::Finish => {
                assert!(self.process.is_none() && self.output.is_none());
                drop(self.task.take().unwrap());
            }
        }
    }
}

impl Observation {
    async fn check(&self, h: &ProcessHandler) {
        let active = [
            h.active_lifecycles.load(Ordering::Acquire),
            h.active_processes.load(Ordering::Acquire),
            h.active_output_drains.load(Ordering::Acquire),
        ];
        let lost = [
            h.process_reap_failed.load(Ordering::Acquire),
            h.output_drain_failed.load(Ordering::Acquire),
        ];
        assert_eq!(active, self.active);
        assert_eq!(lost, self.lost);
        let report = h.drain_for_shutdown(Duration::ZERO).await;
        assert_eq!(
            [report.all_reaped, report.output_drains_joined],
            self.report
        );
        // An expired close reports a diagnostic only on the idle path,
        // including the case when both failure flags are already set.
        if self.idle {
            assert_eq!(report.secondary_errors.len(), 1);
            assert!(report.secondary_errors[0].contains("exceeded shutdown budget"));
        } else {
            assert!(report.secondary_errors.is_empty(), "{report:?}");
        }
    }
}

#[tokio::test]
async fn paired_guards_replay_every_accounting_edge() {
    let graph: Vec<Row> =
        include_str!("../../../../formal/HoiminOracle/corpus/drain-accounting.jsonl")
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
    let paths = paths(&graph);
    let dir = tempfile::tempdir().unwrap();
    let mut visited = BTreeSet::new();
    let mut edges = 0;
    for (id, row) in graph.iter().enumerate() {
        for &(event, target) in &row.edges {
            for other in 0..graph.len() {
                for side in 0..2 {
                    let observer = handler(dir.path());
                    let handlers = [observer.clone(), observer.clone()];
                    let mut workers = [Worker::default(), Worker::default()];
                    let mut pair = [other; 2];
                    pair[side] = id;
                    // Establish the other worker first so prior lost
                    // evidence is present before this worker runs.
                    for i in [1 - side, side] {
                        for &op in &paths[pair[i]] {
                            workers[i].step(&handlers[i], op).await;
                        }
                    }
                    visited.insert(pair);
                    graph[pair[0]].pairs[pair[1]].check(&observer).await;
                    workers[side].step(&handlers[side], event).await;
                    pair[side] = target;
                    graph[pair[0]].pairs[pair[1]].check(&observer).await;
                    visited.insert(pair);
                    edges += 1;
                }
            }
        }
    }
    assert_eq!((graph.len(), visited.len(), edges), (26, 676, 2028));
}

// Exercise the same failure histories through subsequent successful
// requests on the portable backend. Use a separate pause per clone.
#[tokio::test]
async fn successful_children_preserve_both_kinds_of_prior_loss() {
    for reap in [Event::Reaped, Event::LostReap] {
        for join in [Event::Joined, Event::LostJoin] {
            let dir = tempfile::tempdir().unwrap();
            let observer = handler(dir.path());
            let previous = observer.clone();
            let mut history = Worker::default();
            for event in [
                Event::Register,
                Event::Prepare,
                Event::Spawn,
                Event::Watch,
                Event::Dispose,
                reap,
                join,
                Event::Finish,
            ] {
                history.step(&previous, event).await;
            }
            drop(history);
            drop(previous);
            let lost = [reap == Event::LostReap, join == Event::LostJoin];
            let idle = Observation {
                active: [0; 3],
                lost,
                idle: true,
                report: lost.map(|failed| !failed),
            };
            idle.check(&observer).await;
            let mut pending = Vec::new();
            for id in [81, 82] {
                let mut worker = observer.clone();
                let pause = Arc::new(ProcessPause::default());
                worker.pause_before_output_join_for_tests(Arc::clone(&pause));
                let exe = std::env::current_exe().unwrap();
                let mut req = request(vec![
                    native_test_arg(exe.as_os_str()),
                    native_test_arg(OsStr::new("--exact")),
                    native_test_arg(OsStr::new("process::no_such_test")),
                ]);
                req.process.id = EffectId(id);
                req.process.limits.timeout = WAIT;
                let task = tokio::spawn(async move { worker.run(req).await });
                tokio::time::timeout(WAIT, pause.entered.notified())
                    .await
                    .unwrap();
                pending.push((pause, task));
            }
            while let Some((pause, task)) = pending.pop() {
                let count = pending.len() + 1;
                Observation {
                    active: [count, 0, count],
                    lost,
                    idle: false,
                    report: [false; 2],
                }
                .check(&observer)
                .await;
                pause.release.notify_one();
                let result = tokio::time::timeout(WAIT, task)
                    .await
                    .unwrap()
                    .unwrap()
                    .unwrap();
                assert_eq!(result.termination, ProcessTermination::Exit(0));
            }
            idle.check(&observer).await;
            for clone in [observer.clone(), observer] {
                let report = clone.drain_for_shutdown(WAIT).await;
                assert_eq!(
                    [report.all_reaped, report.output_drains_joined],
                    idle.report
                );
                assert!(report.secondary_errors.is_empty(), "{report:?}");
            }
        }
    }
}

// Pause just after the first Acquire load. A zero budget still samples
// all counters but cannot close a backend while dispatch is in progress.
#[tokio::test]
async fn a_drain_observation_does_not_seal_new_dispatch() {
    let dir = tempfile::tempdir().unwrap();
    for dispatch_first in [true, false] {
        let observer = handler(dir.path());
        let mut worker = observer.clone();
        let entry = worker.pause_entry_for_tests();
        let mut drain = observer.clone();
        let read = Arc::new(ProcessPause::default());
        drain.after_lifecycle_read = Some(Arc::clone(&read));
        let start = || tokio::spawn(async move { worker.run(request(Vec::new())).await });
        let poll = || tokio::spawn(async move { drain.drain_for_shutdown(Duration::ZERO).await });
        let (outcome, fresh) = tokio::time::timeout(WAIT, async {
            let (sampled, run) = if dispatch_first {
                let run = start();
                entry.entered.notified().await;
                let sampled = poll();
                read.entered.notified().await;
                entry.release.notify_one();
                run.await.unwrap().unwrap_err();
                (sampled, None)
            } else {
                let sampled = poll();
                read.entered.notified().await;
                let run = start();
                entry.entered.notified().await;
                (sampled, Some(run))
            };
            read.release.notify_one();
            let outcome = sampled.await.unwrap();
            let fresh = observer.drain_for_shutdown(Duration::ZERO).await;
            if let Some(run) = run {
                entry.release.notify_one();
                run.await.unwrap().unwrap_err();
            }
            (outcome, fresh)
        })
        .await
        .unwrap();
        assert_eq!(outcome.all_reaped, !dispatch_first);
        assert_eq!(outcome.output_drains_joined, !dispatch_first);
        assert_eq!(outcome.secondary_errors.len(), usize::from(!dispatch_first));
        assert_eq!(fresh.all_reaped, dispatch_first);
        assert_eq!(fresh.output_drains_joined, dispatch_first);
        assert_eq!(fresh.secondary_errors.len(), usize::from(dispatch_first));
    }
}
