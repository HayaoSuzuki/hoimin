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
    for (schedule, target) in [
        ("emptyQueue", 0),
        ("dirtyQueue", 1),
        ("lostCreate", 0),
        ("lostReset", 1),
        ("lostPeer", 3),
    ] {
        let rows = states(&history("interruption", schedule));
        for at_test in [false, true] {
            for loss in [None, Some("lost_reap"), Some("lost_output")] {
                replay(&rows, target, at_test, loss);
            }
        }
    }
}
