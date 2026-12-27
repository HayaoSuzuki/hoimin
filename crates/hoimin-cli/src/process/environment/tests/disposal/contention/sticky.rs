//! Private pool replay. A peer drops a real completion guard without
//! confirming its process or output. No live child is abandoned.
use super::*;
use crate::process::CompletionGuard;

fn fail_peer(handler: &ProcessHandler, old: &Value, new: &Value) {
    let reap = old["reap"] != new["reap"];
    let join = old["output"] != new["output"];
    assert_ne!(reap, join);
    let guard = if reap {
        CompletionGuard::enter(&handler.active_processes, &handler.process_reap_failed)
    } else {
        CompletionGuard::enter(&handler.active_output_drains, &handler.output_drain_failed)
    };
    drop(guard);
}

fn check_flags(handler: &ProcessHandler, flags: &Value) {
    let report = handler.completion_evidence();
    assert_eq!(flags["reap"], !report.all_reaped);
    assert_eq!(flags["output"], !report.output_drains_joined);
}

// The Rust loads and registry update run in one poll. Only coalesce
// adjacent reads and publication with no intervening supervisor change.
fn complete_read(rows: &[Value], index: usize) -> usize {
    let before = &rows[index];
    let first = &rows[index + 1];
    let second = &rows[index + 2];
    let published = &rows[index + 3];
    assert_eq!(before["s"], first["s"]);
    assert_eq!(first["s"], second["s"]);
    let job_id = (0..4)
        .find(|&i| {
            let jobs = &published["s"]["jobs"];
            tag(&lookup(jobs, i)["phase"]) == "Returning"
                && tag(&lookup(&before["s"]["jobs"], i)["phase"]) == "Holding"
        })
        .expect("publication must immediately follow both reads");
    let observed = |offset: usize| lookup(&rows[index + offset]["flags"]["checks"], job_id);
    assert_eq!(number(&observed(0)["count"]), 0);
    assert_eq!(number(&observed(1)["count"]), 1);
    assert_eq!(number(&observed(2)["count"]), 2);
    for key in ["reap", "output"] {
        let value = &before["flags"][key];
        assert_eq!(&first["flags"][key], value);
        assert_eq!(&second["flags"][key], value);
        assert_eq!(&observed(2)[key], value);
    }
    assert_eq!(published["flags"], second["flags"]);
    job_id
}

async fn collect_retired(rig: &mut Replay, i: usize) {
    let call = rig.calls[i].as_mut().unwrap();
    let err = call.task.take().unwrap().await.unwrap_err();
    assert_eq!(err.id, id(i));
    assert_eq!(err.failure.code(), "environment.drain", "{err:?}");
}

async fn replay(rows: &[Value], at_test: bool) {
    let mut rig = Replay::new(at_test, false);
    rig.observe(&rows[0]["s"]);
    check_flags(&rig.handler, &rows[0]["flags"]);
    let mut index = 0;
    while index + 1 < rows.len() {
        let before = &rows[index];
        let after = &rows[index + 1];
        let old = &before["flags"];
        let new = &after["flags"];
        if old["checks"] != new["checks"] {
            let i = complete_read(rows, index);
            // Let both children exit zero even on a modeled retirement.
            // Only the shared evidence can turn this into a drain error.
            rig.publish(i, "Reusable").await;
            index += 2;
        } else if old != new {
            assert_eq!(before["s"], after["s"]);
            fail_peer(&rig.handler, old, new);
        } else if let Some(i) = (0..4).find(|&i| {
            let old = lookup(&before["s"]["jobs"], i);
            let new = lookup(&after["s"]["jobs"], i);
            tag(&old["reply"]) == "Retired" && old["waiting"] != new["waiting"]
        }) {
            collect_retired(&mut rig, i).await;
        } else {
            rig.action(&before["s"], &after["s"]).await;
        }
        index += 1;
        check_flags(&rig.handler, &rows[index]["flags"]);
        rig.observe_visible(&rows[index]["s"]);
    }
    let flags = &rows[index]["flags"];
    rig.check_shutdown(
        !flags["reap"].as_bool().unwrap(),
        !flags["output"].as_bool().unwrap(),
    )
    .await;
}

#[tokio::test(flavor = "current_thread")]
async fn sticky_failures_match_quint_and_lean() {
    let traces = Histories::load("sticky");
    for schedule in ["before", "unread", "overlap", "longest"] {
        let rows = traces.schedule(schedule);
        for at_test in [false, true] {
            tokio::time::timeout(BUDGET * 2, replay(rows, at_test))
                .await
                .unwrap_or_else(|_| panic!("missed barrier in {schedule} at_test={at_test}"));
        }
    }
}
