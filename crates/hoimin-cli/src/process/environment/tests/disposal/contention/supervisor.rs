//! Hold only the cancelled test's `BlockingOwner`. The owned requests,
//! shutdown owner and destroy children use the ordinary process handler.
use super::*;
use crate::process::{CompletionGuard, blocking::DropPause};
use std::sync::atomic::Ordering;
use std::sync::mpsc;

async fn acquire() -> (Replay, [String; 2]) {
    let mut rig = Replay::new(true, false);
    for i in [0, 3] {
        let mut call = Call::submit(&rig.handler, &rig.request, i, false);
        call.poll().await;
        rig.calls[i] = Some(call);
        rig.claim(i, "Creating").await;
    }
    let pool = rig.handler.environments.as_ref().unwrap();
    let registry = pool.registry.lock().unwrap();
    let names = WORKERS.map(|worker| {
        let name = registry.leases[&worker].name.clone();
        std::fs::write(rig.root.path().join(&name), format!("worker-{worker}")).unwrap();
        name
    });
    drop(registry);
    assert_ne!(names[0], names[1]);
    (rig, names)
}

fn observe(rig: &Replay, names: &[String; 2], s: &Value, held: bool) {
    let active = rig.handler.active_lifecycles_for_tests();
    assert_eq!(u64::try_from(active).unwrap(), number(&s["active"]), "{s}");
    assert_eq!(s["owner"], held);
    let target = rig.calls[0].as_ref().unwrap();
    let phase = tag(&s["target"]);
    assert_eq!(target.gate.is_cancelled(), phase != "Held");
    assert_eq!(target.task.is_some(), matches!(phase, "Held" | "Cancelled"));
    assert_eq!(s["peer"], rig.calls[3].as_ref().unwrap().task.is_some());
    let evidence = rig.handler.completion_evidence();
    assert_eq!(s["reapLost"], !evidence.all_reaped);
    assert_eq!(s["outputLost"], !evidence.output_drains_joined);
    let pool = rig.handler.environments.as_ref().unwrap();
    let registry = pool.registry.lock().unwrap();
    assert_eq!(registry.sealed, tag(&s["phase"]) != "Working");
    assert_eq!(registry.leases.len(), 2);
    let mut requests = 0;
    for (i, name) in names.iter().enumerate() {
        let lease = &registry.leases[&WORKERS[i]];
        assert_eq!(&lease.name, name);
        match lease.state {
            LeaseState::Reserved => requests += 1,
            LeaseState::Quarantined => assert_eq!(i, 0),
            LeaseState::NeedsReset => assert_eq!(i, 1),
        }
        assert_eq!(
            lease.state == LeaseState::Reserved,
            if i == 0 {
                phase != "Returned"
            } else {
                s["peer"] == true
            }
        );
        let count = number(lookup(&s["starts"], i));
        assert_eq!(u64::try_from(starts(rig.root.path(), name)).unwrap(), count);
        match &lease.disposal {
            Disposal::Pending(_) => {
                assert_ne!(tag(&s["phase"]), "Submitted");
                assert_eq!(count, 0);
            }
            Disposal::Submitted(Some(DisposalIssue::AwaitingReceipt)) => {
                assert_eq!(tag(&s["phase"]), "Submitted");
                assert_eq!(count, 0);
            }
            Disposal::Submitted(None) => assert_eq!(count, 1),
            other @ Disposal::Submitted(_) => panic!("unexpected destroy result: {other:?}"),
        }
    }
    assert_eq!(requests, number(&s["requests"]));
}

async fn peer(rig: &mut Replay) {
    rig.publish(3, "Reusable").await;
    let call = rig.calls[3].as_mut().unwrap();
    let done = call.task.take().unwrap().await.unwrap();
    assert_eq!(done.id, id(3));
    assert_eq!(done.worker, Some(WORKERS[1]));
    assert_eq!(done.termination, ProcessTermination::Exit(0));
    assert!(done.output_state.is_complete());
}

const CLOCK_ADVANCE: Duration = BUDGET.saturating_add(Duration::from_secs(1));

async fn expire() {
    tokio::time::pause();
    tokio::time::advance(CLOCK_ADVANCE).await;
    tokio::time::resume();
}

type Drain<'a> = Pin<Box<dyn Future<Output = ProcessDrainReport> + 'a>>;

async fn poll_pending(drain: &mut Drain<'_>) {
    poll_fn(|cx| {
        assert!(drain.as_mut().poll(cx).is_pending());
        Poll::Ready(())
    })
    .await;
}

async fn pending_decision(drain: &mut Drain<'_>, read: &ShutdownPause, s: &Value) {
    // One poll reaches either the retry timer or finish_shutdown's first
    // load. Neither cleanup task can run in between on this runtime.
    poll_pending(drain).await;
    let evidence = *read.evidence.lock().unwrap();
    let phase = if evidence.is_some() {
        "Submitted"
    } else {
        "Retry"
    };
    assert_eq!(tag(&s["phase"]), phase);
    let (reaped, joined) = evidence.unwrap_or_default();
    assert_eq!(s["reaped"], reaped);
    assert_eq!(s["joined"], joined);
}

async fn report(mut drain: Drain<'_>, read: &ShutdownPause, names: &[String; 2], s: &Value) {
    // Pass through any subsequent finish_shutdown polls, including the
    // one that sampled both cleanup registrations before spawn.
    let result = loop {
        tokio::select! {
            () = read.entered.notified() => read.release.notify_one(),
            result = &mut drain => break result,
        }
    };
    assert_eq!(s["reaped"], result.all_reaped, "{result:?}");
    assert_eq!(s["joined"], result.output_drains_joined, "{result:?}");
    let expected = [0, 1].map(|i| {
        if number(lookup(&s["starts"], i)) == 0 {
            "deferred"
        } else {
            "clean"
        }
    });
    assert_eq!(snapshot(&result, names), expected);
}

async fn replay(rows: &[Value]) {
    let (mut rig, names) = acquire().await;
    let (release, wait) = mpsc::channel();
    let pause = Arc::new(DropPause {
        entered: Notify::new(),
        release: Mutex::new(wait),
        finished: Notify::new(),
    });
    let target = rig.calls[0].as_ref().unwrap();
    target
        .gate
        .state
        .supervisor_drop
        .set(Arc::clone(&pause))
        .unwrap();
    let mut observer = rig.handler.clone();
    let read = Arc::new(ShutdownPause::default());
    observer.after_lifecycle_read = Some(Arc::clone(&read));
    let mut drain: Option<Drain<'_>> = None;
    let mut before_read = None;
    let mut held = false;
    let mut reports = 0;
    for row in rows {
        let s = &row["s"];
        let event = tag(&s["event"]);
        match event {
            "Init" => (),
            "Cancel" => rig.calls[0].as_ref().unwrap().gate.cancel(),
            "Detach" => drop(rig.calls[0].as_mut().unwrap().task.take().unwrap()),
            "Peer" => peer(&mut rig).await,
            "Return" => {
                rig.calls[0].as_ref().unwrap().entry.release.notify_one();
                pause.entered.notified().await;
                held = true;
            }
            "Release" => {
                release.send(()).unwrap();
                pause.finished.notified().await;
                held = false;
            }
            "ReapLoss" => drop(CompletionGuard::enter(
                &observer.active_processes,
                &observer.process_reap_failed,
            )),
            "OutputLoss" => drop(CompletionGuard::enter(
                &observer.active_output_drains,
                &observer.output_drain_failed,
            )),
            "Seal" => {
                // Let shutdown seal the registry, then stop it at the
                // owner lock before even the earliest lifecycle load.
                let pool = observer.environments.as_ref().unwrap();
                before_read = Some(pool.shutdown_owner.lock().await);
                poll_pending(drain.insert(Box::pin(observer.drain_for_shutdown(BUDGET)))).await;
            }
            "Read" => {
                drop(before_read.take());
                let poll =
                    drain.get_or_insert_with(|| Box::pin(observer.drain_for_shutdown(BUDGET)));
                tokio::select! {
                    () = read.entered.notified() => (),
                    result = poll => panic!("missed lifecycle read: {result:?}"),
                }
                assert_eq!(
                    number(&s["sample"]),
                    u64::try_from(read.sample.load(Ordering::Acquire)).unwrap()
                );
            }
            "Funded" | "Expired" => {
                if event == "Expired" {
                    expire().await;
                }
                read.release.notify_one();
                if tag(&s["phase"]) == "Reported" {
                    report(drain.take().unwrap(), &read, &names, s).await;
                    reports += 1;
                } else {
                    pending_decision(drain.as_mut().unwrap(), &read, s).await;
                }
            }
            "Success" | "Cutoff" => {
                if event == "Cutoff" {
                    expire().await;
                    while observer.active_lifecycles_for_tests() != 0 {
                        tokio::task::yield_now().await;
                    }
                }
                report(drain.take().unwrap(), &read, &names, s).await;
                reports += 1;
            }
            _ => panic!("unexpected event {event}"),
        }
        assert_eq!(number(&s["reports"]), reports);
        observe(&rig, &names, s, held);
    }
    assert!(drain.is_none() && !held);
    check_worker_logs(&rig, &names);
}

fn check_worker_logs(rig: &Replay, names: &[String; 2]) {
    for (i, log) in rig.workers.iter().enumerate() {
        let file = rig.root.path().join(format!("worker-{}/calls", WORKERS[i]));
        let expected: Vec<_> = log
            .phases
            .iter()
            .map(|p| format!("{p} {}", names[i]))
            .collect();
        assert_eq!(
            std::fs::read_to_string(file)
                .unwrap()
                .lines()
                .collect::<Vec<_>>(),
            expected
        );
    }
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct SupervisorIndex {
    max_steps: usize,
    traces: Vec<String>,
}

#[tokio::test(flavor = "current_thread")]
async fn detached_supervisor_matches_quint_and_lean() {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../formal/quint/traces");
    let index: SupervisorIndex = serde_json::from_str(
        &std::fs::read_to_string(dir.join("environment_supervisor.json")).unwrap(),
    )
    .unwrap();
    let mut names: Vec<_> = std::fs::read_dir(&dir)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .filter(|name| name.starts_with("environment_supervisor_"))
        .collect();
    names.sort();
    assert!(!index.traces.is_empty(), "empty supervisor trace index");
    assert_eq!(names, index.traces);
    for name in names {
        let rows = states(&std::fs::read_to_string(dir.join(&name)).unwrap());
        assert!(
            !rows.is_empty() && rows.len() - 1 <= index.max_steps,
            "{name}"
        );
        // Budget separately for deliberate advances of the Tokio clock.
        let advances = rows
            .iter()
            .filter(|row| matches!(tag(&row["s"]["event"]), "Expired" | "Cutoff"))
            .count();
        let timeout = BUDGET * 2 + CLOCK_ADVANCE * u32::try_from(advances).unwrap();
        tokio::time::timeout(timeout, replay(&rows))
            .await
            .unwrap_or_else(|_| panic!("missed synchronization point: {name}"));
    }
}
