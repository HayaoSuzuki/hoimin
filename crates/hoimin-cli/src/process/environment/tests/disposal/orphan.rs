//! Drop the runtime owning a registered destroy with a handler clone
//! still alive. Stop before spawn or after reap, never with a live child.
use super::*;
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

// The two commands are identical. Normalize their IDs by the first
// observed cutoff, independently of task polling order.
async fn hold_one(
    handler: &ProcessHandler,
    names: &mut [String; 2],
    launched: bool,
) -> Arc<ProcessPause> {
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
    if launched { joined } else { entry }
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

fn replay(launched: bool, interrupted: bool) {
    let (root, handler, mut names) = pair();
    let host = runtime();
    let pause = host.block_on(hold_one(&handler, &mut names, launched));
    let calls = || names.each_ref().map(|name| starts(root.path(), name));
    assert_eq!(calls(), [usize::from(launched), 0]);
    if !interrupted {
        pause.release.notify_one();
        host.block_on(wait_until(&handler, 0));
    }
    drop(host);
    assert_eq!(handler.active_lifecycles_for_tests(), 0);
    assert_eq!(handler.active_output_drains.load(Ordering::Acquire), 0);
    let control = runtime();
    let joined = !launched || !interrupted;
    let owed = !launched && !interrupted;
    let expected = if interrupted {
        "awaiting_receipt"
    } else if launched {
        "clean"
    } else {
        "deferred"
    };
    let idle = control.block_on(handler.drain_for_shutdown(Duration::ZERO));
    assert!(idle.all_reaped);
    assert_eq!(idle.output_drains_joined, joined);
    assert_eq!(snapshot(&idle, &names), [expected, "deferred"]);
    let count = usize::from(joined) + usize::from(owed);
    for attempts in [count, 0] {
        let report = control.block_on(retry(&handler, attempts));
        assert!(report.all_reaped);
        assert_eq!(report.output_drains_joined, joined);
        let held = if interrupted {
            "awaiting_receipt"
        } else {
            "clean"
        };
        let peer = if joined { "clean" } else { "deferred" };
        assert_eq!(snapshot(&report, &names), [held, peer]);
        assert_eq!(
            calls(),
            [usize::from(launched || owed), usize::from(joined)]
        );
    }
}

#[test]
fn missing_publication_and_retry() {
    for launched in [false, true] {
        for interrupted in [false, true] {
            replay(launched, interrupted);
        }
    }
}
