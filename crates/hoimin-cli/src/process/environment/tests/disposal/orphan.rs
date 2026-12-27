//! Drop the runtime owning a registered destroy with a handler clone
//! still alive. Stop before spawn or after reap, never with a live child.
mod backend;

use super::contention::{lookup, tag};
use super::*;
use crate::quint_itf::number;
use serde_json::Value;
use std::sync::atomic::Ordering;
use tokio::runtime::{Builder, Runtime};

fn runtime() -> Runtime {
    Builder::new_current_thread().enable_all().build().unwrap()
}

fn pair() -> (tempfile::TempDir, ProcessHandler, [String; 2]) {
    let (root, mut handler, request) = setup();
    let pool = Arc::get_mut(handler.environments.as_mut().unwrap()).unwrap();
    pool.hooks.destroy = child_command("destroy_child");
    pool.hooks.timeout = BUDGET;
    let names = [0, 65_537].map(|worker| {
        let test = worker_request(&request, worker);
        std::fs::create_dir(&test.process.cwd).unwrap();
        std::fs::write(test.process.cwd.join("action"), "exit:0").unwrap();
        let name = pool.reserve(worker, &test).unwrap().name;
        std::fs::write(root.path().join(&name), format!("worker-{worker}")).unwrap();
        name
    });
    (root, handler, names)
}

async fn wait_until(handler: &ProcessHandler, active: usize) {
    let start = std::time::Instant::now();
    while handler.active_lifecycles_for_tests() > active {
        assert!(start.elapsed() < BUDGET, "guard did not drop");
        tokio::task::yield_now().await;
    }
    assert_eq!(handler.active_lifecycles_for_tests(), active);
}

// Observe all synchronous registrations before allowing any publication.
pub(super) async fn registered_batch(
    handler: &ProcessHandler,
    count: usize,
    expire: bool,
) -> (Vec<EnvironmentIssue>, ProcessDrainReport) {
    let mut owner = handler.clone();
    let entry = owner.pause_entry_for_tests();
    let drain = owner.drain_for_shutdown(BUDGET);
    tokio::pin!(drain);
    tokio::select! {
        () = entry.entered.notified() => (),
        report = &mut drain => panic!("missed initial registration {report:?}"),
    }
    assert_eq!(owner.active_lifecycles_for_tests(), count);
    let held = owner.environments.as_ref().unwrap().errors();
    if expire {
        tokio::time::pause();
        tokio::time::advance(BUDGET * 2).await;
    }
    for remaining in (0..count).rev() {
        entry.release.notify_one();
        wait_until(&owner, remaining).await;
    }
    let report = drain.await;
    if expire {
        tokio::time::resume();
    }
    (held, report)
}

// The two commands are identical. Normalize their IDs by the first
// observed cutoff, independently of task polling order.
async fn hold_one(
    handler: &ProcessHandler,
    names: &mut [String; 2],
    launched: bool,
) -> (Arc<ProcessPause>, ProcessDrainReport) {
    let mut owner = handler.clone();
    let entry = owner.pause_entry_for_tests();
    let joined = Arc::new(ProcessPause::default());
    owner.pause_before_output_join_for_tests(Arc::clone(&joined));
    tokio::select! {
        () = entry.entered.notified() => (),
        report = owner.drain_for_shutdown(BUDGET) => panic!("early shutdown {report:?}"),
    }
    assert_eq!(handler.active_lifecycles_for_tests(), 2);
    assert!(
        handler
            .environments
            .as_ref()
            .unwrap()
            .shutdown_owner
            .try_lock()
            .is_ok()
    );
    if launched {
        entry.release.notify_one();
        tokio::time::timeout(BUDGET, joined.entered.notified())
            .await
            .unwrap();
    }
    tokio::time::pause();
    tokio::time::advance(BUDGET * 2).await;
    entry.release.notify_one();
    wait_until(handler, 1).await;
    assert_eq!(handler.active_processes.load(Ordering::Acquire), 0);
    assert_eq!(
        handler.active_output_drains.load(Ordering::Acquire),
        usize::from(launched)
    );
    let first = handler.drain_for_shutdown(Duration::ZERO).await;
    assert!(!first.all_reaped && !first.output_drains_joined);
    if snapshot(&first, names)[0] == "deferred" {
        names.swap(0, 1);
    }
    assert_eq!(snapshot(&first, names), ["awaiting_receipt", "deferred"]);
    (if launched { joined } else { entry }, first)
}

async fn retry(handler: &ProcessHandler, count: usize) -> ProcessDrainReport {
    let mut next = handler.clone();
    let entry = next.pause_entry_for_tests();
    let drain = next.drain_for_shutdown(BUDGET);
    tokio::pin!(drain);
    for remaining in (1..=count).rev() {
        tokio::select! {
            () = entry.entered.notified() => (),
            report = &mut drain => panic!("missed retry {report:?}"),
        }
        assert_eq!(handler.active_lifecycles_for_tests(), remaining);
        entry.release.notify_one();
        wait_until(handler, remaining - 1).await;
    }
    tokio::select! {
        report = drain => report,
        () = entry.entered.notified() => panic!("unexpected additional registration"),
    }
}

fn slot(row: &Value, i: usize) -> &Value {
    lookup(&row["s"]["slots"], i)
}

fn registrations(from: &Value, to: &Value) -> usize {
    (0..2)
        .map(|i| {
            let delta = number(&slot(to, i)["registered"]) - number(&slot(from, i)["registered"]);
            usize::try_from(delta).unwrap()
        })
        .sum()
}

fn compare(
    handler: &ProcessHandler,
    root: &Path,
    names: &[String; 2],
    report: &ProcessDrainReport,
    row: &Value,
) {
    let active = (0..2).filter(|&i| slot(row, i)["active"] == true).count();
    assert_eq!(handler.active_lifecycles_for_tests(), active);
    assert_eq!(report.all_reaped, active == 0, "{row}");
    assert_eq!(
        report.output_drains_joined,
        active == 0 && row["s"]["lostOutput"] == false
    );
    let issues = snapshot(report, names);
    for (i, name) in names.iter().enumerate() {
        let expected = slot(row, i);
        let label = match tag(&expected["issue"]) {
            "Awaiting" => "awaiting_receipt",
            "Deferred" => "deferred",
            "Clean" => "clean",
            other => panic!("unexpected issue in replay: {other}"),
        };
        assert_eq!(issues[i], label, "{row}");
        assert_eq!(
            starts(root, name),
            usize::try_from(number(&expected["starts"])).unwrap()
        );
    }
}

fn replay(rows: &[Value], launched: bool, interrupted: bool) {
    // A cutoff has returned the second command. The other task is
    // paused. The next row either drops it or observes its publication.
    let checkpoint = rows
        .iter()
        .position(|row| slot(row, 0)["active"] == true && number(&slot(row, 1)["cutoffs"]) == 1)
        .unwrap();
    let after = &rows[checkpoint + 1];
    let last = rows.last().unwrap();
    let (root, handler, mut names) = pair();
    let host = runtime();
    let (pause, first) = host.block_on(hold_one(&handler, &mut names, launched));
    let check = |report: &ProcessDrainReport, row: &Value| {
        compare(&handler, root.path(), &names, report, row);
    };
    check(&first, &rows[checkpoint]);
    if !interrupted {
        pause.release.notify_one();
        host.block_on(wait_until(&handler, 0));
    }
    drop(host);
    assert_eq!(handler.active_output_drains.load(Ordering::Acquire), 0);
    let control = runtime();
    let idle = control.block_on(handler.drain_for_shutdown(Duration::ZERO));
    check(&idle, after);
    let count = registrations(after, last);
    for attempts in [count, 0] {
        let report = control.block_on(retry(&handler, attempts));
        check(&report, last);
        assert!(report.secondary_errors.is_empty(), "{report:?}");
    }
}

// The stopped runtime accepts the shutdown future through its retained
// handle, but never polls the spawned cleanup tasks. No waiter is dropped.
#[test]
fn stopped_host_during_registration() {
    let (root, handler, names) = pair();
    let host = runtime();
    let handle = host.handle().clone();
    host.shutdown_background();

    let cut = handle.block_on(handler.drain_for_shutdown(Duration::ZERO));
    assert_eq!(snapshot(&cut, &names), ["deferred", "deferred"]);
    assert!(cut.all_reaped && cut.output_drains_joined);

    let first = handle.block_on(handler.drain_for_shutdown(BUDGET));
    assert_eq!(handler.active_lifecycles_for_tests(), 0);
    assert!(first.all_reaped && first.output_drains_joined);
    assert_eq!(
        snapshot(&first, &names),
        ["awaiting_receipt", "awaiting_receipt"]
    );
    assert_eq!(first.secondary_errors.len(), 1);
    assert!(first.secondary_errors[0].contains("process resource close task failed"));
    let pool = handler.environments.as_ref().unwrap();
    assert!(pool.shutdown_owner.try_lock().is_ok());
    assert!(handler.backend_close.try_lock().is_ok());

    let live = runtime();
    for _ in 0..2 {
        let later = live.block_on(retry(&handler, 0));
        assert_eq!(later.environment_errors, first.environment_errors);
        assert!(later.all_reaped && later.output_drains_joined);
        assert!(later.secondary_errors.is_empty(), "{later:?}");
    }
    for id in &names {
        assert_eq!(starts(root.path(), id), 0);
    }
}

#[test]
fn missing_publication_and_retry() {
    let traces = Histories::load("orphan");
    replay(traces.schedule("entryLoss"), false, true);
    replay(traces.schedule("entryControl"), false, false);
    replay(traces.schedule("joinLoss"), true, true);
    replay(traces.schedule("joinControl"), true, false);
}
