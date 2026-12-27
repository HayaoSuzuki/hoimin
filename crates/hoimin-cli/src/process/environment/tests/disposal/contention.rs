//! Replay the same contention histories as Lean. A current-thread runtime
//! lets us drop a waiter between its first poll and the owned task's entry.
mod interruption;
mod routing;
mod sticky;
mod supervisor;

use super::*;
use crate::process::{ActiveCounter, ProcessStartGate};
use crate::quint_itf::{number, states};
use serde_json::Value;
use std::future::{Future, poll_fn};
use std::pin::Pin;
use std::task::Poll;
use tokio::sync::Notify;

fn record(dir: &Path, phase: &str) {
    let name = std::env::var("HOIMIN_ENVIRONMENT_ID").unwrap();
    let mut calls = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(dir.join("calls"))
        .unwrap();
    writeln!(calls, "{phase} {name}").unwrap();
}

fn hook(phase: &str) {
    let dir = std::path::PathBuf::from(std::env::var_os("HOIMIN_WORKER_ROOT").unwrap());
    record(&dir, phase);
    if dir.join("reject").exists() {
        std::process::exit(75);
    }
}

#[test]
#[ignore = "records a real create in the target worker's directory"]
fn create_child() {
    hook("create");
}

#[test]
#[ignore = "distinguishes a reset from a second create"]
fn reset_child() {
    hook("reset");
}

#[test]
#[ignore = "records the winning request and the environment bound to it"]
fn test_child() {
    record(Path::new("."), &std::env::var("TEST_TICKET").unwrap());
}

const WORKERS: [u32; 2] = [0, 65_537];

fn worker(i: usize) -> usize {
    usize::from(i == 3)
}

fn id(i: usize) -> EffectId {
    EffectId(100 + u64::try_from(i).unwrap())
}

pub(super) fn lookup(map: &Value, i: usize) -> &Value {
    let pair = &map["#map"][i];
    assert_eq!(number(&pair[0]), u64::try_from(i).unwrap());
    &pair[1]
}

pub(super) fn tag(v: &Value) -> &str {
    v["tag"].as_str().unwrap()
}

type Task = Pin<Box<dyn Future<Output = Result<ProcessFinished, EffectFailed>> + Send>>;

// The gap history deliberately interleaves calls at two points where
// register_run has no await. Use the real Pool::run and activity guard
// with a test-owned task at those points only.
#[derive(Default)]
struct Gap {
    claim: Notify,
    published: ProcessPause,
}

impl Gap {
    fn register(self: Arc<Self>, handler: ProcessHandler, test: ProcessRequest) -> Task {
        let activity = ActiveCounter::enter(Arc::clone(&handler.active_lifecycles));
        Box::pin(async move {
            tokio::spawn(async move {
                let _activity = activity;
                self.claim.notified().await;
                let worker = test.process.context.worker().unwrap();
                let pool = handler.environments.as_ref().unwrap();
                let result = pool.run(&handler, worker, test).await;
                self.published.entered.notify_one();
                self.published.release.notified().await;
                result
            })
            .await
            .unwrap()
        })
    }
}

struct Call {
    task: Option<Task>,
    entry: Arc<ProcessPause>,
    gate: ProcessStartGate,
    gap: Option<Arc<Gap>>,
    hook: &'static str,
}

impl Call {
    fn submit(handler: &ProcessHandler, request: &ProcessRequest, i: usize, gap: bool) -> Self {
        let mut handler = handler.clone();
        let entry = handler.pause_entry_for_tests();
        let gate = ProcessStartGate::new();
        let mut test = worker_request(request, WORKERS[worker(i)]).with_start_gate(gate.clone());
        if i == 1 || i == 2 {
            test.process.context = crate::process::tests::execution_context("mutant");
        }
        test.process.id = id(i);
        test.process.argv = child_command("contention::test_child");
        test.process.limits.timeout = BUDGET;
        let mut env: BTreeMap<_, _> = std::env::vars_os().collect();
        env.insert("TEST_TICKET".into(), format!("test-{i}").into());
        test.environment = Some(env);
        let gap = gap.then(|| Arc::new(Gap::default()));
        let task: Task = if let Some(g) = &gap {
            Arc::clone(g).register(handler, test)
        } else {
            Box::pin(handler.register_run(test))
        };
        Self {
            task: Some(task),
            entry,
            gate,
            gap,
            hook: "",
        }
    }

    async fn poll(&mut self) {
        let task = self.task.as_mut().unwrap();
        poll_fn(|cx| {
            assert!(task.as_mut().poll(cx).is_pending());
            Poll::Ready(())
        })
        .await;
    }

    async fn leave(&mut self, i: usize, job: &Value, at_test: bool) {
        let task = self.task.take().unwrap();
        if tag(&job["phase"]) != "Finished" {
            drop(task);
            return;
        }
        let reply = tag(&job["reply"]);
        match task.await {
            Ok(done) => {
                assert_eq!(reply, "Reusable");
                assert_eq!(done.id, id(i));
                assert_eq!(done.worker, Some(WORKERS[worker(i)]));
                assert_eq!(done.termination, ProcessTermination::Exit(0));
                assert!(done.output_state.is_complete());
            }
            Err(err) => {
                assert_eq!(err.id, id(i));
                let expected = match reply {
                    "Unavailable" => "environment.unavailable",
                    "Retired" if at_test => "process.cancelled.before_spawn",
                    "Retired" if self.hook == "create" => "environment.create",
                    "Retired" => "environment.reset",
                    other => panic!("unexpected failure for {other}: {err:?}"),
                };
                assert_eq!(err.failure.code(), expected, "{err:?}");
            }
        }
    }
}

#[derive(Default)]
struct WorkerLog {
    name: Option<String>,
    phases: Vec<String>,
}

impl WorkerLog {
    fn check(&mut self, dir: &Path, lease: Option<&Lease>, slot: &str) {
        let Some(lease) = lease else {
            assert_eq!(slot, "Unused");
            assert!(self.name.is_none() && self.phases.is_empty());
            assert!(!dir.join("calls").try_exists().unwrap());
            return;
        };
        let name = self.name.get_or_insert_with(|| lease.name.clone());
        assert_eq!(*name, lease.name);
        let expected = match slot {
            "Creating" | "Resetting" => LeaseState::Reserved,
            "Dirty" => LeaseState::NeedsReset,
            "Quarantined" => LeaseState::Quarantined,
            _ => panic!("unexpected lease: {lease:?}"),
        };
        assert_eq!(lease.state, expected);
        assert!(matches!(lease.disposal, Disposal::Pending(_)));
        if self.phases.is_empty() {
            assert!(!dir.join("calls").try_exists().unwrap());
        } else {
            let calls = std::fs::read_to_string(dir.join("calls")).unwrap();
            let wanted: Vec<_> = self.phases.iter().map(|p| format!("{p} {name}")).collect();
            assert_eq!(calls.lines().collect::<Vec<_>>(), wanted);
        }
    }
}

struct Replay {
    root: tempfile::TempDir,
    handler: ProcessHandler,
    request: ProcessRequest,
    calls: [Option<Call>; 4],
    workers: [WorkerLog; 2],
    at_test: bool,
    gap: bool,
}

impl Replay {
    fn new(at_test: bool, gap: bool) -> Self {
        let (root, mut handler, request) = setup();
        let pool = Arc::get_mut(handler.environments.as_mut().unwrap()).unwrap();
        pool.hooks = Hooks {
            create: child_command("contention::create_child"),
            reset: child_command("contention::reset_child"),
            destroy: child_command("destroy_child"),
            timeout: BUDGET,
        };
        for worker in WORKERS {
            let dir = root.path().join(format!("worker-{worker}"));
            std::fs::create_dir(&dir).unwrap();
            std::fs::write(dir.join("action"), "exit:0").unwrap();
        }
        Self {
            root,
            handler,
            request,
            calls: Default::default(),
            workers: Default::default(),
            at_test,
            gap,
        }
    }

    fn observe(&mut self, s: &Value) {
        let active = u64::try_from(self.handler.active_lifecycles_for_tests()).unwrap();
        assert_eq!(active, number(&s["active"]), "step {}", number(&s["index"]));
        for (i, call) in self.calls.iter().enumerate() {
            let waiter = call.as_ref().is_some_and(|c| c.task.is_some());
            assert_eq!(lookup(&s["jobs"], i)["waiting"], waiter);
        }
        let pool = self.handler.environments.as_ref().unwrap();
        let registry = pool.registry.lock().unwrap();
        assert_eq!(s["sealed"], registry.sealed);
        assert!(registry.leases.keys().all(|w| WORKERS.contains(w)));
        for (w, key) in WORKERS.into_iter().enumerate() {
            let slot = tag(lookup(&s["slot"], w));
            let dir = self.root.path().join(format!("worker-{key}"));
            self.workers[w].check(&dir, registry.leases.get(&key), slot);
        }
    }

    async fn claim(&mut self, i: usize, slot: &str) {
        let call = self.calls[i].as_mut().unwrap();
        if let Some(gap) = &call.gap {
            gap.claim.notify_one();
        }
        call.entry.entered.notified().await;
        call.hook = match slot {
            "Creating" => "create",
            "Resetting" => "reset",
            _ => panic!("unexpected claim {slot}"),
        };
        if self.at_test {
            call.entry.release.notify_one();
            call.entry.entered.notified().await;
            self.workers[worker(i)].phases.push(call.hook.into());
        }
    }

    async fn publish(&mut self, i: usize, reply: &str) {
        let w = worker(i);
        let call = self.calls[i].as_ref().unwrap();
        let log = &mut self.workers[w].phases;
        if reply == "Retired" {
            if self.at_test {
                call.gate.cancel();
            } else {
                let dir = self.root.path().join(format!("worker-{}", WORKERS[w]));
                std::fs::write(dir.join("reject"), "").unwrap();
            }
        } else {
            assert_eq!(reply, "Reusable");
        }
        if !self.at_test {
            log.push(call.hook.into());
            if reply == "Reusable" {
                call.entry.release.notify_one();
                call.entry.entered.notified().await;
            }
        }
        if reply == "Reusable" {
            log.push(format!("test-{i}"));
        }
        let held = self.handler.active_lifecycles_for_tests();
        call.entry.release.notify_one();
        if let Some(gap) = &call.gap {
            gap.published.entered.notified().await;
            // Cancelling at the start gate drops BlockingOwner asynchronously.
            // The trace counts only task guards, all still held at this barrier.
            if self.at_test && reply == "Retired" {
                while self.handler.active_lifecycles_for_tests() == held + 1 {
                    tokio::task::yield_now().await;
                }
            }
        }
    }

    async fn action(&mut self, before: &Value, after: &Value) {
        if before["sealed"] != after["sealed"] {
            // A zero budget prevents submission but does not erase a
            // quiet observation. A busy poll masks both failure flags.
            let quiet = number(&before["active"]) == 0;
            let evidence = self.handler.completion_evidence();
            let report = self.handler.drain_for_shutdown(Duration::ZERO).await;
            assert_eq!(report.all_reaped, quiet && evidence.all_reaped);
            assert_eq!(
                report.output_drains_joined,
                quiet && evidence.output_drains_joined
            );
            let ids: Vec<_> = self.workers.iter().filter_map(|w| w.name.clone()).collect();
            assert_eq!(snapshot(&report, &ids), vec!["deferred"; ids.len()]);
            return;
        }
        let changed: Vec<_> = (0..4)
            .filter(|&i| lookup(&before["jobs"], i) != lookup(&after["jobs"], i))
            .collect();
        let [i] = changed[..] else {
            panic!("ambiguous step {changed:?}")
        };
        let old = lookup(&before["jobs"], i);
        let new = lookup(&after["jobs"], i);
        match (tag(&old["phase"]), tag(&new["phase"])) {
            ("Free", "Submitted") => {
                self.calls[i] = Some(Call::submit(&self.handler, &self.request, i, self.gap));
            }
            ("Submitted", "Queued") => self.calls[i].as_mut().unwrap().poll().await,
            ("Queued", "Holding") => self.claim(i, tag(lookup(&after["slot"], worker(i)))).await,
            ("Queued", "Returning") => {
                assert!(!self.gap);
                assert_eq!(tag(&new["reply"]), "Unavailable");
            }
            ("Holding", "Returning") => self.publish(i, tag(&new["reply"])).await,
            ("Returning", "Finished") => {
                let call = self.calls[i].as_ref().unwrap();
                if let Some(gap) = &call.gap {
                    gap.published.release.notify_one();
                }
                let previous = usize::try_from(number(&before["active"])).unwrap();
                while self.handler.active_lifecycles_for_tests() >= previous {
                    tokio::task::yield_now().await;
                }
            }
            _ if old["waiting"] == true && new["waiting"] == false => {
                self.calls[i]
                    .as_mut()
                    .unwrap()
                    .leave(i, new, self.at_test)
                    .await;
            }
            transition => panic!("unknown transition {transition:?}"),
        }
    }

    async fn check(mut self, trace: &str) {
        let rows = states(trace);
        self.observe(&rows[0]["s"]);
        for pair in rows.windows(2) {
            let (before, after) = (&pair[0]["s"], &pair[1]["s"]);
            self.action(before, after).await;
            self.observe_visible(after);
        }
        self.finish(None).await;
    }

    fn observe_visible(&mut self, after: &Value) {
        // The normal task publishes and drops the guard in one poll.
        // The gap fixture has a barrier at that intermediate state.
        if self.gap || (0..4).all(|i| tag(&lookup(&after["jobs"], i)["phase"]) != "Returning") {
            self.observe(after);
        }
    }

    async fn finish(&self, loss: Option<&str>) {
        if let Some(loss) = loss {
            inject_loss(&self.handler, loss);
        }
        self.check_shutdown(loss != Some("lost_reap"), loss != Some("lost_output"))
            .await;
    }

    async fn check_shutdown(&self, reaped: bool, joined: bool) {
        let mut names = Vec::new();
        for (w, log) in self.workers.iter().enumerate() {
            if let Some(name) = &log.name {
                assert!(!names.contains(name));
                assert_eq!(starts(self.root.path(), name), 0);
                std::fs::write(
                    self.root.path().join(name),
                    format!("worker-{}", WORKERS[w]),
                )
                .unwrap();
                names.push(name.clone());
            }
        }
        for _ in 0..2 {
            let report = self.handler.drain_for_shutdown(BUDGET).await;
            assert_eq!(report.all_reaped, reaped, "{report:?}");
            assert_eq!(report.output_drains_joined, joined, "{report:?}");
            if !reaped || !joined {
                assert_eq!(snapshot(&report, &names), vec!["deferred"; names.len()]);
                for name in &names {
                    assert_eq!(starts(self.root.path(), name), 0);
                }
                continue;
            }
            assert!(report.environment_errors.is_empty(), "{report:?}");
            for name in &names {
                assert_eq!(starts(self.root.path(), name), 1);
            }
        }
    }
}

pub(super) fn history(model: &str, schedule: &str) -> String {
    let file = format!("environment_{model}_{schedule}Step_0.itf.json");
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../formal/quint/traces")
        .join(file);
    std::fs::read_to_string(path).unwrap()
}

#[tokio::test(flavor = "current_thread")]
async fn contention_matches_quint_and_lean() {
    for schedule in ["reverse", "unread", "retired", "gap"] {
        let trace = history("contention", schedule);
        for at_test in [false, true] {
            let replay = Replay::new(at_test, schedule == "gap");
            tokio::time::timeout(BUDGET * 2, replay.check(&trace))
                .await
                .unwrap_or_else(|_| panic!("missed barrier in {schedule} at_test={at_test}"));
        }
    }
}
