//! Hold the real blocking close across a shutdown-owner handoff.
//! Observe the permit, new cleanup registrations, launches and reports.
use super::*;
use crate::process::BackendClosePause;
use std::sync::{atomic::AtomicUsize, mpsc};
use tokio::sync::Notify;

const EXPIRED: &str = "process.resource.close: process resource close exceeded shutdown budget";

async fn expire_both(handler: &ProcessHandler) -> ProcessDrainReport {
    let mut owner = handler.clone();
    let entry = owner.pause_entry_for_tests();
    let drain = owner.drain_for_shutdown(BUDGET);
    tokio::pin!(drain);
    tokio::select! {
        () = entry.entered.notified() => (),
        report = &mut drain => panic!("missed initial registration {report:?}"),
    }
    assert_eq!(owner.active_lifecycles_for_tests(), 2);
    tokio::time::pause();
    tokio::time::advance(BUDGET * 2).await;
    for remaining in [1, 0] {
        entry.release.notify_one();
        wait_until(&owner, remaining).await;
    }
    let report = drain.await;
    assert_eq!(report.secondary_errors, [EXPIRED]);
    report
}

struct Probe<'a> {
    root: &'a Path,
    names: &'a [String; 2],
    handler: &'a ProcessHandler,
    pause: &'a BackendClosePause,
}

impl Probe<'_> {
    fn check(&self, row: &Value, report: Option<&ProcessDrainReport>) {
        let pool = self.handler.environments.as_ref().unwrap();
        assert_eq!(
            pool.shutdown_owner.try_lock().is_ok(),
            tag(&row["s"]["owner"]) == "Absent",
            "{row}"
        );
        assert_eq!(
            self.handler.backend_close.try_lock().is_ok(),
            tag(&row["b"]["phase"]) == "Free",
            "{row}"
        );
        assert_eq!(
            self.pause.attempts.load(Ordering::Acquire),
            usize::try_from(number(&row["b"]["attempts"])).unwrap(),
            "{row}"
        );
        let mut snapshot = self.handler.completion_evidence();
        snapshot.environment_errors = pool.errors();
        compare(self.handler, self.root, self.names, &snapshot, row);
        if let Some(report) = report {
            assert_eq!(report.environment_errors, snapshot.environment_errors);
            compare(self.handler, self.root, self.names, report, row);
        }
    }

    async fn overlap(&self, rows: &[Value], release: mpsc::Sender<()>) {
        let begin = rows
            .iter()
            .position(|row| tag(&row["b"]["phase"]) == "Running")
            .unwrap();
        let before = rows[..begin]
            .iter()
            .rfind(|row| tag(&row["s"]["owner"]) == "Absent")
            .unwrap();
        let close = &rows[begin..];
        let count = registrations(before, &close[0]);
        let mut owner = self.handler.clone();
        let entry = owner.pause_entry_for_tests();
        let mut first = Box::pin(owner.drain_for_shutdown(BUDGET));
        for remaining in (1..=count).rev() {
            tokio::select! {
                () = entry.entered.notified() => (),
                report = &mut first => panic!("missed registration {report:?}"),
            }
            assert_eq!(owner.active_lifecycles_for_tests(), remaining);
            entry.release.notify_one();
            wait_until(&owner, remaining - 1).await;
        }
        tokio::select! {
            () = self.pause.entered.notified() => (),
            () = entry.entered.notified() => panic!("unexpected registration"),
            report = &mut first => panic!("close did not start {report:?}"),
        }
        self.check(&close[0], None);
        drop(first);
        self.check(&close[1], None);

        // The successor acquires shutdown_owner and observes idle tasks.
        // It is now waiting on the permit retained by the blocking job.
        tokio::time::pause();
        let second = owner.drain_for_shutdown(BUDGET);
        tokio::pin!(second);
        tokio::select! {
            biased;
            report = &mut second => panic!("closed concurrently {report:?}"),
            () = tokio::task::yield_now() => (),
        }
        self.check(&close[2], None);
        tokio::time::advance(BUDGET * 2).await;
        let missed = second.await;
        assert_eq!(missed.secondary_errors, [EXPIRED]);
        self.check(&close[3], Some(&missed));
        tokio::time::resume();
        release.send(()).unwrap();
        drop(
            tokio::time::timeout(BUDGET, owner.backend_close.lock())
                .await
                .unwrap(),
        );
        self.check(&close[4], None);

        let last = retry(self.handler, 0).await;
        assert!(last.secondary_errors.is_empty(), "{last:?}");
        self.check(close.last().unwrap(), Some(&last));
        assert_eq!(missed.environment_errors, last.environment_errors);
    }
}

fn replay_close(schedule: &str) {
    let rows = states(&history("backend", schedule));
    let (root, mut handler, mut names) = pair();
    let (release, receiver) = mpsc::channel();
    let pause = Arc::new(BackendClosePause {
        attempts: AtomicUsize::new(0),
        entered: Notify::new(),
        release: Mutex::new(receiver),
    });
    handler.close_pause = Some(Arc::clone(&pause));
    let host = runtime();
    if schedule == "cutoff" {
        let expired = host.block_on(expire_both(&handler));
        compare(&handler, root.path(), &names, &expired, &rows[4]);
    } else {
        let (held, _) = host.block_on(hold_one(&handler, &mut names, schedule.starts_with("join")));
        if schedule.ends_with("Control") {
            held.release.notify_one();
            host.block_on(wait_until(&handler, 0));
        }
    }
    drop(host);
    assert_eq!(pause.attempts.load(Ordering::Acquire), 0);
    let probe = Probe {
        root: root.path(),
        names: &names,
        handler: &handler,
        pause: &pause,
    };
    runtime().block_on(probe.overlap(&rows, release));
}

#[test]
fn shutdown_owner_and_close_permit() {
    for schedule in [
        "entryLoss",
        "entryControl",
        "joinLoss",
        "joinControl",
        "cutoff",
    ] {
        replay_close(schedule);
    }
}
