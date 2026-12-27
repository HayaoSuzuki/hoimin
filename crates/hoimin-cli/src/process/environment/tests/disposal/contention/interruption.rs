//! Stop the runtime hosting a single owned task. The handler, its registry
//! and any peer survive. Barriers keep OS children out of the interruption.
use super::*;
use tokio::runtime::{Builder, Runtime};

fn runtime() -> Runtime {
    Builder::new_current_thread().enable_all().build().unwrap()
}

fn replay(rows: &[Value], target: usize, at_test: bool, loss: Option<&str>) {
    let control = runtime();
    let mut host = Some(runtime());
    let mut rig = Replay::new(at_test, false);
    rig.observe(&rows[0]["s"]);
    for pair in rows.windows(2) {
        let (before, after) = (&pair[0]["s"], &pair[1]["s"]);
        let old = lookup(&before["jobs"], target);
        let new = lookup(&after["jobs"], target);
        if tag(&old["phase"]) == "Queued" && tag(&new["phase"]) == "Finished" {
            assert_eq!(tag(&new["reply"]), "Unstarted");
            assert_eq!(pair[0]["lost"], pair[1]["lost"]);
            assert_eq!(before["slot"], after["slot"]);
            drop(host.take().unwrap());
        } else if pair[0]["lost"] != pair[1]["lost"] {
            assert_eq!(tag(&old["phase"]), "Holding");
            assert_eq!(tag(&new["phase"]), "Finished");
            assert_eq!(tag(&new["reply"]), "Retired");
            assert_eq!(lookup(&pair[1]["lost"], worker(target)), true);
            assert_eq!(before["slot"], after["slot"]);
            drop(host.take().unwrap());
        } else if old != new && host.is_none() {
            // The cancellation of a task with a waiting caller is visible
            // as a join error. A detached owner has no result to inspect.
            assert_eq!(old["waiting"], true);
            assert_eq!(new["waiting"], false);
            let task = rig.calls[target].as_mut().unwrap().task.take().unwrap();
            let err = control.block_on(task).unwrap_err();
            assert_eq!(err.id, id(target));
            assert_eq!(err.failure.code(), "process.lifecycle.join");
        } else {
            let rt = if old == new {
                &control
            } else {
                host.as_ref().unwrap()
            };
            rt.block_on(async {
                tokio::time::timeout(BUDGET, rig.action(before, after))
                    .await
                    .unwrap_or_else(|_| {
                        panic!("missed barrier at step {}", number(&after["index"]))
                    });
            });
        }
        rig.observe_visible(after);
    }
    assert!(host.is_none());
    control.block_on(rig.finish(loss));
}

#[test]
fn interrupted_owners_match_quint_and_lean() {
    let traces = Histories::load("interruption");
    for (schedule, target) in [
        ("emptyQueue", 0),
        ("dirtyQueue", 1),
        ("lostCreate", 0),
        ("lostReset", 1),
        ("lostPeer", 3),
    ] {
        let rows = traces.schedule(schedule);
        for at_test in [false, true] {
            for loss in [None, Some("lost_reap"), Some("lost_output")] {
                replay(rows, target, at_test, loss);
            }
        }
    }
}

// Poll the real shutdown owner up to each lifecycle load. Holding
// cleanup at run_owned entry makes its registration observable even
// if the caller later drops the drain future.
async fn read_barrier(
    drain: &mut Pin<Box<impl Future<Output = ProcessDrainReport>>>,
    read: &ShutdownPause,
) {
    tokio::select! {
        () = read.entered.notified() => (),
        report = drain => panic!("premature drain: {report:?}"),
        () = tokio::time::sleep(BUDGET) => panic!("missed lifecycle read"),
    }
}

fn registered(handler: &ProcessHandler) -> bool {
    let pool = handler.environments.as_ref().unwrap();
    let registry = pool.registry.lock().unwrap();
    assert!(registry.sealed);
    match &registry.leases[&0].disposal {
        Disposal::Pending(_) => false,
        Disposal::Submitted(Some(DisposalIssue::AwaitingReceipt)) => true,
        other @ Disposal::Submitted(_) => panic!("unexpected cleanup progress: {other:?}"),
    }
}

fn between_loads(at_test: bool, late: bool) {
    let host = runtime();
    let control = runtime();
    let mut rig = Replay::new(at_test, false);
    rig.calls[0] = Some(Call::submit(&rig.handler, &rig.request, 0, false));
    host.block_on(async {
        tokio::time::timeout(BUDGET, async {
            rig.calls[0].as_mut().unwrap().poll().await;
            rig.claim(0, "Creating").await;
            if late {
                rig.publish(0, "Reusable").await;
                let result = rig.calls[0]
                    .as_mut()
                    .unwrap()
                    .task
                    .take()
                    .unwrap()
                    .await
                    .unwrap();
                assert_eq!(result.termination, ProcessTermination::Exit(0));
            }
        })
        .await
        .unwrap();
    });
    let pool = rig.handler.environments.as_ref().unwrap();
    let name = pool.registry.lock().unwrap().leases[&0].name.clone();
    std::fs::write(rig.root.path().join(&name), "worker-0").unwrap();
    let mut observer = rig.handler.clone();
    let entry = observer.pause_entry_for_tests();
    let read = Arc::new(ShutdownPause::default());
    observer.after_lifecycle_read = Some(Arc::clone(&read));
    let mut drain = Box::pin(observer.drain_for_shutdown(BUDGET));
    control.block_on(read_barrier(&mut drain, &read));
    assert!(!registered(&rig.handler));
    assert_eq!(
        rig.handler.active_lifecycles_for_tests(),
        usize::from(!late)
    );

    // Stop the owner between loads, or deliberately violate the
    // no-new-dispatch precondition with a late unpolled submission.
    drop(host);
    let extra = late.then(|| Call::submit(&rig.handler, &rig.request, 1, false));
    assert_eq!(rig.handler.active_lifecycles_for_tests(), usize::from(late));
    control.block_on(async {
        read.release.notify_one();
        read_barrier(&mut drain, &read).await;
        assert_eq!(registered(&rig.handler), late);
        if !late {
            // The old count blocks the first poll. A fresh poll now
            // sees the missing guard and admits the pending destroy.
            assert_eq!(
                pool.registry.lock().unwrap().leases[&0].state,
                LeaseState::Reserved
            );
            read.release.notify_one();
            read_barrier(&mut drain, &read).await;
            assert!(registered(&rig.handler));
        }
        drop(drain);
        tokio::time::timeout(BUDGET, entry.entered.notified())
            .await
            .unwrap();
        assert_eq!(
            rig.handler.active_lifecycles_for_tests(),
            1 + usize::from(late)
        );
        assert_eq!(starts(rig.root.path(), &name), 0);
        let (task, code) = if let Some(call) = extra {
            (call.task.unwrap(), "environment.unavailable")
        } else {
            (
                rig.calls[0].as_mut().unwrap().task.take().unwrap(),
                "process.lifecycle.join",
            )
        };
        let err = tokio::time::timeout(BUDGET, task)
            .await
            .unwrap()
            .unwrap_err();
        assert_eq!(err.failure.code(), code);
        assert_eq!(rig.handler.active_lifecycles_for_tests(), 1);
        entry.release.notify_one();
        for _ in 0..2 {
            let report = rig.handler.drain_for_shutdown(BUDGET).await;
            assert!(
                report.all_reaped && report.output_drains_joined,
                "{report:?}"
            );
            assert!(report.environment_errors.is_empty(), "{report:?}");
            assert_eq!(starts(rig.root.path(), &name), 1);
        }
    });
}

#[test]
fn cleanup_uses_the_first_lifecycle_load() {
    for at_test in [false, true] {
        between_loads(at_test, false);
        between_loads(at_test, true);
    }
}
