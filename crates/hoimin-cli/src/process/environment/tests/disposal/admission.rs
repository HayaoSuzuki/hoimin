//! Observe the actual reservation, both `run_owned` entries and the cleanup
//! receipt. A dropped waiter has no return value to compare.
use super::*;
use crate::process::ProcessStartGate;

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Schedule {
    schema: u32,
    mode: String,
    reset: bool,
    barrier: String,
    signal: String,
    detach: bool,
    expected: Expected,
}

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Expected {
    hook: bool,
    test: bool,
    code: String,
    detail: Option<String>,
    lease: String,
    polls: Vec<[bool; 3]>,
}

#[test]
#[ignore = "records creation and the first test before a real reset"]
fn seed_child() {
    let mut receipt = std::fs::File::create_new("seed").unwrap();
    write!(
        receipt,
        "{}",
        std::env::var("HOIMIN_ENVIRONMENT_ID").unwrap()
    )
    .unwrap();
}

#[test]
#[ignore = "records a single hook or test launch in its working directory"]
fn record_child() {
    let name = std::env::var("HOIMIN_ENVIRONMENT_ID").unwrap();
    let mut receipt = std::fs::File::create_new("receipt").unwrap();
    write!(receipt, "{name}").unwrap();
    if Path::new("fail-test").exists() {
        std::process::exit(75);
    }
    if Path::new("hold-test").exists() {
        std::fs::write("running", "").unwrap();
        std::thread::sleep(BUDGET * 2);
    }
}

pub(super) fn configure(
    handler: &mut ProcessHandler,
    request: &ProcessRequest,
    reset: bool,
) -> ProcessRequest {
    let pool = Arc::get_mut(handler.environments.as_mut().unwrap()).unwrap();
    let mut test = worker_request(request, 0);
    std::fs::create_dir(&test.process.cwd).unwrap();
    std::fs::write(test.process.cwd.join("action"), "exit:0").unwrap();
    test.environment = Some(std::env::vars_os().collect());
    test.process.argv = child_command("admission::record_child");
    test.process.limits.timeout = BUDGET;
    pool.hooks.destroy = child_command("destroy_child");
    pool.hooks.timeout = BUDGET;
    if reset {
        // Different child commands make a second create observable.
        pool.hooks.create = child_command("admission::seed_child");
        pool.hooks.reset.clone_from(&test.process.argv);
    } else {
        pool.hooks.create.clone_from(&test.process.argv);
    }
    test.with_start_gate(ProcessStartGate::new())
        .with_run_deadline(Instant::now() + BUDGET)
}

async fn intervene(test: &ProcessRequest, signal: &str) {
    match signal {
        "live" => (),
        "gate" => test.start_gate.as_ref().unwrap().cancel(),
        "token" => test.cancellation.cancel(),
        "deadline" => {
            tokio::time::pause();
            tokio::time::advance(BUDGET + Duration::from_secs(1)).await;
            tokio::time::resume();
        }
        _ => panic!("unknown signal: {signal}"),
    }
}

fn observation(handler: &ProcessHandler, report: &ProcessDrainReport) -> [bool; 3] {
    let pool = handler.environments.as_ref().unwrap();
    let registry = pool.registry.lock().unwrap();
    let submitted = registry
        .leases
        .values()
        .any(|lease| matches!(lease.disposal, Disposal::Submitted(_)));
    [report.all_reaped, report.output_drains_joined, submitted]
}

async fn drop_unpolled(case: &Schedule, handler: &ProcessHandler, test: &ProcessRequest) {
    assert_eq!(case.expected.polls.len(), 3);
    assert_eq!(case.expected.code, "discarded");
    let task = handler.register_run(test.clone());
    let read = Arc::new(ShutdownPause::default());
    let mut observer = handler.clone();
    observer.after_lifecycle_read = Some(Arc::clone(&read));
    tokio::time::pause();
    let drain = observer.drain_for_shutdown(BUDGET);
    tokio::pin!(drain);
    // A funded owner must keep waiting even with no reserved worker.
    // On the second iteration release the task just after the first load.
    for iteration in 0..2 {
        tokio::select! {
            () = read.entered.notified() => (),
            report = &mut drain => panic!("premature drain: {report:?}"),
        }
        assert_eq!(handler.active_lifecycles_for_tests(), 1);
        if iteration == 0 {
            read.release.notify_one();
        }
    }
    drop(task);
    assert_eq!(handler.active_lifecycles_for_tests(), 0);
    tokio::time::advance(BUDGET).await;
    read.release.notify_one();
    let stale = drain.await;
    tokio::time::resume();
    assert_eq!(observation(handler, &stale), case.expected.polls[0]);
    let fresh = handler.drain_for_shutdown(Duration::ZERO).await;
    assert_eq!(observation(handler, &fresh), case.expected.polls[1]);
    for report in [stale, fresh] {
        assert_eq!(report.environment_errors.len(), usize::from(case.reset));
        if case.reset {
            assert_eq!(report.environment_errors[0].kind, DisposalIssue::Deferred);
        }
    }
}

async fn drive(case: &Schedule, handler: &ProcessHandler, test: &ProcessRequest) {
    if case.barrier == "unpolled" {
        return drop_unpolled(case, handler, test).await;
    }
    assert_eq!(case.expected.polls, [] as [[bool; 3]; 0]);
    let mut worker = handler.clone();
    let pause = worker.pause_entry_for_tests();
    let mut task = Box::pin(worker.register_run(test.clone()));
    assert_eq!(handler.active_lifecycles_for_tests(), 1);
    let entries = match case.barrier.as_str() {
        "before" => 0,
        "hook" => 1,
        "test" => 2,
        other => panic!("unknown barrier: {other}"),
    };
    for i in 0..entries {
        if i > 0 {
            pause.release.notify_one();
        }
        tokio::select! {
            () = pause.entered.notified() => (),
            result = &mut task => panic!("missed barrier {i}: {case:?} {result:?}"),
        }
    }
    let pending = handler.drain_for_shutdown(Duration::ZERO).await;
    assert!(!pending.all_reaped);
    let allocated = case.reset || entries > 0;
    assert_eq!(pending.environment_errors.len(), usize::from(allocated));
    if allocated {
        assert_eq!(pending.environment_errors[0].kind, DisposalIssue::Deferred);
    }
    intervene(test, &case.signal).await;
    if case.detach {
        drop(task);
        assert_eq!(handler.active_lifecycles_for_tests(), 1);
        pause.release.notify_one();
        assert_eq!(case.expected.code, "detached");
        return;
    }
    pause.release.notify_one();
    // The same barrier is reached again if the hook succeeds. Allow
    // that entry independently of the expected number of child starts.
    let result = tokio::select! {
        () = pause.entered.notified() => {
            assert_eq!(entries, 1, "unexpected extra entry: {case:?}");
            pause.release.notify_one();
            task.await
        }
        result = &mut task => result,
    };
    match result {
        Ok(done) => assert_eq!(encode(done.termination), case.expected.code, "{case:?}"),
        Err(error) => {
            assert_eq!(error.failure.code(), case.expected.code, "{case:?}");
            if let Some(detail) = &case.expected.detail {
                assert!(error.failure.message().contains(detail), "{error:?}");
            }
        }
    }
}

fn receipt(path: &Path, expected: Option<&str>) {
    match expected {
        Some(name) => assert_eq!(std::fs::read_to_string(path).unwrap(), name),
        None => assert!(!path.try_exists().unwrap(), "unexpected child at {path:?}"),
    }
}

async fn replay_admission(case: &Schedule) {
    let (root, mut handler, request) = setup();
    let mut test = configure(&mut handler, &request, case.reset);
    if case.reset {
        let mut baseline = test.clone();
        baseline.process.argv = child_command("admission::seed_child");
        let done = handler.run(baseline).await.unwrap();
        assert_eq!(done.termination, ProcessTermination::Exit(0));
        assert!(done.output_state.is_complete());
        test.process.context = crate::process::tests::execution_context("mutant");
        test.process.id = EffectId(2);
        test = test.with_run_deadline(Instant::now() + BUDGET);
    }
    drive(case, &handler, &test).await;
    let pool = handler.environments.as_ref().unwrap();
    let name = pool
        .registry
        .lock()
        .unwrap()
        .leases
        .get(&0)
        .map(|lease| lease.name.clone());
    if let Some(id) = &name {
        std::fs::write(root.path().join(id), "worker-0").unwrap();
        assert_eq!(starts(root.path(), id), 0);
    }
    let report = handler.drain_for_shutdown(BUDGET).await;
    if case.barrier == "unpolled" {
        assert_eq!(observation(&handler, &report), case.expected.polls[2]);
    }
    assert!(
        report.all_reaped && report.output_drains_joined,
        "{report:?}"
    );
    assert!(report.environment_errors.is_empty(), "{report:?}");
    assert_eq!(handler.active_lifecycles_for_tests(), 0);
    assert!(pool.reserve(0, &test).is_err());
    assert!(pool.reserve(1, &test).is_err());
    let registry = pool.registry.lock().unwrap();
    assert!(registry.sealed);
    let lease = match registry.leases.get(&0).map(|l| &l.state) {
        None => "unused",
        Some(LeaseState::NeedsReset) => "needs_reset",
        Some(LeaseState::Quarantined) => "quarantined",
        Some(LeaseState::Reserved) => panic!("unsettled reservation: {case:?}"),
    };
    assert_eq!(lease, case.expected.lease, "{case:?}");
    let id = name.as_deref();
    let seed = case.reset.then(|| id.unwrap());
    receipt(&root.path().join("seed"), seed);
    receipt(&root.path().join("worker-0/seed"), seed);
    receipt(
        &root.path().join("receipt"),
        case.expected.hook.then(|| id.unwrap()),
    );
    receipt(
        &root.path().join("worker-0/receipt"),
        case.expected.test.then(|| id.unwrap()),
    );
    if let Some(id) = id {
        assert_eq!(starts(root.path(), id), 1, "{case:?}");
    }
}

#[tokio::test]
async fn reservation_matches_lean() {
    let corpus = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../formal/HoiminOracle/corpus/environment-admission.jsonl"
    ));
    assert_eq!(corpus.lines().count(), 22);
    for line in corpus.lines() {
        let case: Schedule = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 2);
        assert_eq!(case.mode, "internal-fixture");
        tokio::time::timeout(Duration::from_secs(60), replay_admission(&case))
            .await
            .unwrap_or_else(|_| panic!("fixture timeout: {case:?}"));
    }
}
