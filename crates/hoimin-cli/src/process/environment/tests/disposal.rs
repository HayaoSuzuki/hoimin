//! Observe real destroy children through successive shutdown calls. The test
//! controls admission, process evidence and a barrier inside the child.
mod admission;
mod binding;
mod completion;
mod contention;
mod orphan;
mod sparse;

use super::*;
use crate::environment_histories::Histories;
use crate::process::{ProcessDrainReport, ProcessPause, ShutdownPause};
use hoimin_core::ProcessOutputState;
use std::io::Write;
use std::path::Path;

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schedule: String,
    worker_ids: Option<[u32; 2]>,
    settled: Option<Vec<String>>,
    workers: Vec<Worker>,
}

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Worker {
    first_starts: Option<usize>,
    hook: String,
    first: Option<String>,
    result: String,
    again: String,
    starts: usize,
}

const BUDGET: Duration = Duration::from_secs(10);

#[test]
#[ignore = "destroy subprocess for the Lean environment disposal corpus"]
fn destroy_child() {
    let name = std::env::var("HOIMIN_ENVIRONMENT_ID").unwrap();
    let root = std::env::current_dir().unwrap();
    let worker = std::path::PathBuf::from(std::env::var_os("HOIMIN_WORKER_ROOT").unwrap());
    assert_eq!(
        std::fs::canonicalize(&worker).unwrap(),
        std::fs::canonicalize(root.join(std::fs::read_to_string(&name).unwrap())).unwrap()
    );
    assert_eq!(std::env::var("HOIMIN_RUN_ID").unwrap(), "run");
    assert!(std::env::var_os("HOIMIN_MUTANT_ID").is_none());
    let mut calls = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(root.join(format!("{name}.calls")))
        .unwrap();
    writeln!(calls, "{name}").unwrap();
    drop(calls);
    if worker.join("hold").exists() {
        let start = std::time::Instant::now();
        std::fs::write("started", "").unwrap();
        while !root.join("release").exists() {
            assert!(start.elapsed() < BUDGET, "parent did not release child");
            std::thread::sleep(Duration::from_millis(5));
        }
    }
    match std::fs::read_to_string(worker.join("action"))
        .unwrap()
        .as_str()
    {
        "exit:0" => (),
        "exit:75" => std::process::exit(75),
        "timeout" => std::thread::sleep(Duration::from_secs(60)),
        _ => unreachable!(),
    }
}

fn encode(termination: ProcessTermination) -> String {
    match termination {
        ProcessTermination::Exit(code) => format!("exit:{code}"),
        ProcessTermination::Timeout => "timeout".into(),
        ProcessTermination::OutOfMemory => "oom".into(),
        ProcessTermination::ProcessLimit => "process_limit".into(),
        ProcessTermination::Cancelled => "cancelled".into(),
    }
}

fn status(issue: Option<&DisposalIssue>) -> String {
    match issue {
        None => "clean".into(),
        Some(DisposalIssue::Deferred) => "deferred".into(),
        Some(DisposalIssue::AwaitingReceipt) => "awaiting_receipt".into(),
        Some(DisposalIssue::Failed(code)) => format!("failed:{code}"),
        Some(DisposalIssue::Unconfirmed {
            termination,
            output,
        }) => {
            format!(
                "unconfirmed:{}:{}",
                encode(*termination),
                output.is_complete()
            )
        }
        Some(DisposalIssue::Supervisor(error)) if error.code() == "process.argv.empty" => {
            "rejected_before_spawn".into()
        }
        Some(DisposalIssue::Supervisor(error)) => panic!("fixture error: {error:?}"),
    }
}

fn snapshot(report: &ProcessDrainReport, names: &[String]) -> Vec<String> {
    let mut issues = BTreeMap::new();
    for issue in &report.environment_errors {
        assert!(names.contains(&issue.id), "foreign ID: {issue:?}");
        assert!(
            issues.insert(&issue.id, &issue.kind).is_none(),
            "duplicate ID"
        );
    }
    names
        .iter()
        .map(|name| status(issues.get(name).copied()))
        .collect()
}

fn starts(root: &Path, name: &str) -> usize {
    match std::fs::read_to_string(root.join(format!("{name}.calls"))) {
        Ok(data) => {
            assert!(data.lines().all(|line| line == name));
            data.lines().count()
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => 0,
        Err(error) => panic!("cannot read hook receipt: {error}"),
    }
}

async fn at_registration(
    handler: &mut ProcessHandler,
    schedule: &str,
) -> Option<ProcessDrainReport> {
    let pause = handler.pause_entry_for_tests();
    let owner = handler.clone();
    handler.entry_pause = None;
    let mut drain = Box::pin(owner.drain_for_shutdown(BUDGET));
    tokio::select! {
        () = pause.entered.notified() => (),
        report = &mut drain => panic!("missed entry barrier: {report:?}"),
    }
    // Dropping the waiter leaves the children registered. The held
    // cases keep it until the deadline, with or without lost evidence.
    let keep_waiter = matches!(
        schedule,
        "held_cutoff" | "cutoff_lost_reap" | "cutoff_lost_output"
    );
    let held = keep_waiter.then_some(drain);
    if keep_waiter || schedule == "partial_cutoff" {
        // Release exactly one task before advancing the other task's clock.
        pause.release.notify_one();
        while handler.active_lifecycles_for_tests() > 1 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert_eq!(handler.active_lifecycles_for_tests(), 1);
        if let Some(loss) = schedule.strip_prefix("cutoff_") {
            inject_loss(handler, loss);
        }
    }
    if keep_waiter || matches!(schedule, "registered_cutoff" | "partial_cutoff") {
        tokio::time::pause();
        tokio::time::advance(BUDGET + Duration::from_secs(1)).await;
        pause.release.notify_one();
        let start = std::time::Instant::now();
        while handler.active_lifecycles_for_tests() > 0 {
            assert!(start.elapsed() < BUDGET, "pre-spawn task did not settle");
            tokio::task::yield_now().await;
        }
        tokio::time::resume();
        if let Some(waiter) = held {
            return Some(waiter.await);
        }
        return Some(handler.drain_for_shutdown(Duration::ZERO).await);
    }
    pause.release.notify_one();
    None
}

fn inject_loss(handler: &ProcessHandler, loss: &str) {
    match loss {
        "lost_reap" => handler.inject_process_reap_failure(),
        "lost_output" => handler
            .output_drain_failed
            .store(true, std::sync::atomic::Ordering::Release),
        _ => panic!("unexpected loss: {loss}"),
    }
}

fn worker_request(request: &ProcessRequest, worker: u32) -> ProcessRequest {
    let mut test = request.clone();
    test.process.cwd.push(format!("worker-{worker}"));
    test.process.context = ExecutionContext::Baseline(BaselineContext {
        worker,
        run_id: "run".into(),
    });
    test.process.id = EffectId(u64::from(worker) + 1);
    test
}

async fn at_peer_reset(
    handler: &ProcessHandler,
    request: &ProcessRequest,
    [first, second]: [u32; 2],
) -> ProcessDrainReport {
    // Start with two dirty leases. Both resets use setup's missing executable.
    let pool = handler.environments.as_ref().unwrap();
    for lease in pool.registry.lock().unwrap().leases.values_mut() {
        lease.state = LeaseState::NeedsReset;
    }
    let mut peer = handler.clone();
    let pause = peer.pause_entry_for_tests();
    let mut reset = Box::pin(peer.run(worker_request(request, second)));
    tokio::select! {
        () = pause.entered.notified() => (),
        result = &mut reset => panic!("missed reset barrier: {result:?}"),
    }
    let failure = handler
        .run(worker_request(request, first))
        .await
        .unwrap_err();
    assert_eq!(failure.failure.code(), "environment.reset");
    // A zero budget would also defer cleanup on an idle pool.
    let report = handler.drain_for_shutdown(Duration::from_millis(200)).await;
    pause.release.notify_one();
    let late = reset.await.unwrap_err();
    let registry = pool.registry.lock().unwrap();
    assert!(registry.sealed);
    assert_eq!(
        registry.leases.keys().copied().collect::<Vec<_>>(),
        [first, second]
    );
    for (worker, error) in [(first, failure), (second, late)] {
        let lease = &registry.leases[&worker];
        assert_eq!(lease.state, LeaseState::Quarantined);
        assert_eq!(error.failure.code(), "environment.reset");
        assert!(error.failure.message().contains(&lease.name));
    }
    report
}

// Child receipts cannot detect a second submission of an invalid command.
// Check the number and identity of retries at the entry barrier.
async fn check_retry(handler: &ProcessHandler, expected: Option<&str>) -> ProcessDrainReport {
    let mut observer = handler.clone();
    let pause = observer.pause_entry_for_tests();
    let drain = observer.drain_for_shutdown(BUDGET);
    tokio::pin!(drain);
    tokio::select! {
        () = pause.entered.notified() => {
            let id = expected.expect("unexpected resubmission");
            assert_eq!(observer.active_lifecycles_for_tests(), 1);
            let issues = observer.environments.as_ref().unwrap().errors();
            assert!(issues.iter().any(|issue| {
                issue.id == id && issue.kind == DisposalIssue::AwaitingReceipt
            }), "wrong retry for {id}: {issues:?}");
            pause.release.notify_one();
            drain.await
        }
        report = &mut drain => {
            assert!(expected.is_none(), "missing retry for {expected:?}");
            report
        }
    }
}

fn child_command(test: &str) -> Vec<CommandArg> {
    let exe = std::env::current_exe().unwrap().into_os_string();
    [
        exe,
        "--ignored".into(),
        "--exact".into(),
        format!("process::environment::tests::disposal::{test}").into(),
    ]
    .iter()
    .map(crate::cli::command_arg)
    .collect()
}

fn reserve_workers(
    pool: &mut Pool,
    request: &ProcessRequest,
    root: &Path,
    case: &Case,
) -> Vec<String> {
    let destroy = child_command("destroy_child");
    pool.hooks.timeout = Duration::from_secs(3);
    let mut names = Vec::new();
    for (index, worker) in case.workers.iter().enumerate() {
        let index = case
            .worker_ids
            .map_or_else(|| u32::try_from(index).unwrap(), |ids| ids[index]);
        let test = worker_request(request, index);
        let test = if case.schedule.starts_with("fresh_") {
            stopped_worker(test)
        } else {
            test
        };
        std::fs::create_dir(&test.process.cwd).unwrap();
        std::fs::write(test.process.cwd.join("action"), &worker.hook).unwrap();
        // reserve snapshots this command. Empty argv fails inside run_owned
        // after its deadline check and before the platform spawn path.
        pool.hooks.destroy = if worker.hook == "empty_argv" {
            Vec::new()
        } else {
            destroy.clone()
        };
        let name = pool.reserve(index, &test).unwrap().name;
        std::fs::write(root.join(&name), test.process.cwd.file_name().unwrap()).unwrap();
        names.push(name);
    }
    names
}

fn check_first(case: &Case, root: &Path, names: &[String], first: Option<&ProcessDrainReport>) {
    let issues = first.map(|report| snapshot(report, names));
    for (i, worker) in case.workers.iter().enumerate() {
        assert_eq!(
            issues.as_ref().map(|v| &v[i]),
            worker.first.as_ref(),
            "{case:?}"
        );
        assert_eq!(
            first.map(|_| starts(root, &names[i])),
            worker.first_starts,
            "{case:?}"
        );
    }
}

// Keep the original future and its lock alive through both competing calls.
// Worker zero is paused before spawn, inside the child, or after reap.
async fn concurrent_drain(
    case: &Case,
    handler: &ProcessHandler,
    root: &Path,
    names: &[String],
) -> ProcessDrainReport {
    let mut owner = handler.clone();
    let pause = match case.schedule.as_str() {
        "concurrent" => Some(owner.pause_entry_for_tests()),
        "concurrent_join" => {
            let pause = Arc::new(ProcessPause::default());
            owner.pause_before_output_join_for_tests(Arc::clone(&pause));
            Some(pause)
        }
        "concurrent_running" => {
            std::fs::write(root.join("worker-0/hold"), "").unwrap();
            None
        }
        _ => unreachable!(),
    };
    // The cleanup task holds one guard. BlockingOwner holds another
    // from supervisor setup until finish, which precedes output join.
    let running = usize::from(case.schedule == "concurrent_running");
    let held = 1 + running;
    let drain = owner.drain_for_shutdown(BUDGET);
    tokio::pin!(drain);
    tokio::select! {
        () = async {
            if let Some(barrier) = &pause {
                barrier.entered.notified().await;
            } else {
                while !root.join("started").exists() {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            }
            // The other worker must have published before the first read.
            while handler.active_lifecycles_for_tests() > held {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        } => (),
        report = &mut drain => panic!("missed concurrent barrier: {report:?}"),
    }
    let pool = handler.environments.as_ref().unwrap();
    for _ in 0..2 {
        assert!(pool.shutdown_owner.try_lock().is_err());
        let report = handler.drain_for_shutdown(Duration::ZERO).await;
        assert!(pool.shutdown_owner.try_lock().is_err());
        assert!(!report.all_reaped && !report.output_drains_joined);
        assert!(report.secondary_errors.is_empty(), "{report:?}");
        assert_eq!(handler.active_lifecycles_for_tests(), held, "{case:?}");
        assert_eq!(
            handler
                .active_processes
                .load(std::sync::atomic::Ordering::Acquire),
            running,
            "{case:?}"
        );
        check_first(case, root, names, Some(&report));
    }
    if let Some(barrier) = pause {
        barrier.release.notify_one();
    } else {
        std::fs::write(root.join("release"), "").unwrap();
    }
    let completed = drain.await;
    assert!(pool.shutdown_owner.try_lock().is_ok());
    completed
}

// Two successive owners run out of time on the same task. Neither can
// release its registration. Check the delayed publication with zero
// budget before a funded call can change the registry again.
async fn timeout_handoff(
    case: &Case,
    handler: &ProcessHandler,
    root: &Path,
    names: &mut [String],
) -> ProcessDrainReport {
    let before_spawn = case.schedule == "handoff_entry";
    let mut owner = handler.clone();
    let pause = if before_spawn {
        owner.pause_entry_for_tests()
    } else {
        let pause = Arc::new(ProcessPause::default());
        owner.pause_before_output_join_for_tests(Arc::clone(&pause));
        pause
    };
    let first = owner.drain_for_shutdown(BUDGET);
    tokio::pin!(first);
    tokio::select! {
        () = pause.entered.notified() => (),
        report = &mut first => panic!("missed handoff barrier: {report:?}"),
    }
    if before_spawn {
        // Identical hooks. Release one and identify it by the child receipt.
        pause.release.notify_one();
    }
    while handler.active_lifecycles_for_tests() > 1 {
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    if before_spawn {
        names.sort_by_key(|name| std::cmp::Reverse(starts(root, name)));
    }
    let pool = handler.environments.as_ref().unwrap();
    let check_timeout = |report: ProcessDrainReport| {
        assert!(pool.shutdown_owner.try_lock().is_ok());
        assert!(
            !report.all_reaped && !report.output_drains_joined,
            "{report:?}"
        );
        assert!(report.secondary_errors.is_empty(), "{report:?}");
        assert_eq!(handler.active_lifecycles_for_tests(), 1, "{case:?}");
        check_first(case, root, names, Some(&report));
    };
    tokio::time::pause();
    assert!(pool.shutdown_owner.try_lock().is_err());
    tokio::time::advance(BUDGET + Duration::from_secs(1)).await;
    check_timeout(first.await);

    // Poll the next owner with a positive budget. It acquires the lock
    // and waits for the earlier task before it can authorize cleanup.
    let second = handler.drain_for_shutdown(Duration::from_millis(100));
    tokio::pin!(second);
    tokio::select! {
        biased;
        report = &mut second => panic!("premature handoff: {report:?}"),
        () = tokio::task::yield_now() => (),
    }
    assert!(pool.shutdown_owner.try_lock().is_err());
    tokio::time::advance(Duration::from_secs(1)).await;
    check_timeout(second.await);

    pause.release.notify_one();
    let start = std::time::Instant::now();
    while handler.active_lifecycles_for_tests() > 0 {
        assert!(start.elapsed() < BUDGET, "late publication did not settle");
        tokio::task::yield_now().await;
    }
    tokio::time::resume();
    let settled = handler.drain_for_shutdown(Duration::ZERO).await;
    assert_eq!(
        snapshot(&settled, names),
        *case.settled.as_ref().unwrap(),
        "{case:?}"
    );
    check_retry(handler, before_spawn.then_some(names[1].as_str())).await
}

// Start with a cancelled worker. The destroy request retains its payload
// but must replace all three admission inputs on submission.
fn stopped_worker(request: ProcessRequest) -> ProcessRequest {
    let gate = crate::process::ProcessStartGate::new();
    gate.cancel();
    request.cancellation.cancel();
    request
        .with_start_gate(gate)
        .with_run_deadline(Instant::now())
}

async fn fresh_cutoff(handler: &ProcessHandler, at_setup: bool, id: &str) -> ProcessDrainReport {
    let mut owner = handler.clone();
    let pause = if at_setup {
        owner.pause_setup_for_tests()
    } else {
        owner.pause_entry_for_tests()
    };
    tokio::time::pause();
    let deadline = Instant::now() + BUDGET;
    // Drop the waiter while its registered child is paused.
    tokio::select! {
        () = pause.entered.notified() => (),
        report = owner.drain_until(deadline) => panic!("missed cleanup barrier: {report:?}"),
    }
    tokio::time::advance(BUDGET).await;
    pause.release.notify_one();
    let start = std::time::Instant::now();
    while handler.active_lifecycles_for_tests() > 0 {
        assert!(start.elapsed() < BUDGET, "cutoff did not publish");
        tokio::task::yield_now().await;
    }
    assert_eq!(Instant::now(), deadline);
    tokio::time::resume();
    {
        let registry = handler
            .environments
            .as_ref()
            .unwrap()
            .registry
            .lock()
            .unwrap();
        let lease = &registry.leases[&0];
        assert_eq!(lease.name, id);
        let Disposal::Pending(request) = &lease.disposal else {
            panic!("cutoff failed to return request: {lease:?}");
        };
        assert_eq!(request.run_deadline, Some(deadline));
        assert!(request.start_gate.is_none());
        assert!(!request.cancellation.is_cancelled());
        // Inject cancellation of the returned token. It must not
        // prevent the next owner from using a fresh cleanup budget.
        request.cancellation.cancel();
    }
    handler.drain_for_shutdown(Duration::ZERO).await
}

async fn run_schedule(
    case: &Case,
    handler: &mut ProcessHandler,
    request: ProcessRequest,
    root: &Path,
    names: &mut [String],
) -> ProcessDrainReport {
    let first = match case.schedule.as_str() {
        "normal" => None,
        "fresh_entry" | "fresh_setup" | "fresh_invalid" => {
            Some(fresh_cutoff(handler, case.schedule == "fresh_setup", &names[0]).await)
        }
        "handoff_entry" | "handoff_join" => {
            return timeout_handoff(case, handler, root, names).await;
        }
        "concurrent" | "concurrent_running" | "concurrent_join" => {
            return concurrent_drain(case, handler, root, names).await;
        }
        "running" => {
            std::fs::write(root.join("worker-0/hold"), "").unwrap();
            tokio::select! {
                () = async {
                    while !root.join("started").exists() {
                        tokio::time::sleep(Duration::from_millis(5)).await;
                    }
                } => (),
                report = handler.drain_for_shutdown(BUDGET) =>
                    panic!("missed running child barrier: {report:?}"),
            }
            // The losing drain future has been dropped. Observe via a new call.
            std::fs::write(root.join("release"), "").unwrap();
            None
        }
        "idle_cutoff" => Some(handler.drain_for_shutdown(Duration::ZERO).await),
        "peer_reset" => Some(at_peer_reset(handler, &request, case.worker_ids.unwrap()).await),
        "busy" => {
            let pending = handler.register_run(request);
            let report = handler.drain_for_shutdown(Duration::ZERO).await;
            drop(pending);
            Some(report)
        }
        "lost_reap" | "lost_output" => {
            inject_loss(handler, &case.schedule);
            Some(handler.drain_for_shutdown(BUDGET).await)
        }
        "dropped" | "registered_cutoff" | "partial_cutoff" | "held_cutoff" | "cutoff_lost_reap"
        | "cutoff_lost_output" => at_registration(handler, &case.schedule).await,
        "rejected_cutoff" => {
            let report = at_registration(handler, "held_cutoff").await.unwrap();
            // Neither task launches. Put the deferred ID second and keep
            // that order for both subsequent observations.
            names.sort_by_key(|name| {
                report
                    .environment_errors
                    .iter()
                    .any(|issue| issue.id == *name && issue.kind == DisposalIssue::Deferred)
            });
            Some(report)
        }
        _ => panic!("unknown schedule: {case:?}"),
    };
    if matches!(
        case.schedule.as_str(),
        "partial_cutoff" | "held_cutoff" | "cutoff_lost_reap" | "cutoff_lost_output"
    ) {
        // Both commands are identical. Index zero denotes whichever started.
        names.sort_by_key(|name| std::cmp::Reverse(starts(root, name)));
    }
    check_first(case, root, names, first.as_ref());
    if case.schedule.starts_with("fresh_") {
        check_retry(handler, Some(&names[0])).await
    } else if case.schedule == "rejected_cutoff" {
        check_retry(handler, Some(&names[1])).await
    } else if case.schedule.starts_with("cutoff_lost_") {
        check_retry(handler, None).await
    } else {
        handler.drain_for_shutdown(BUDGET).await
    }
}

async fn replay(case: &Case) {
    let (temp, mut handler, request) = setup();
    let pool = Arc::get_mut(handler.environments.as_mut().unwrap()).unwrap();
    let mut names = reserve_workers(pool, &request, temp.path(), case);
    let result = run_schedule(case, &mut handler, request, temp.path(), &mut names).await;
    let repeated = check_retry(&handler, None).await;
    if let Some(loss) = case.schedule.strip_prefix("cutoff_") {
        for report in [&result, &repeated] {
            assert_eq!(report.all_reaped, loss != "lost_reap", "{case:?}");
            assert_eq!(
                report.output_drains_joined,
                loss != "lost_output",
                "{case:?}"
            );
        }
    }
    let result = snapshot(&result, &names);
    let again = snapshot(&repeated, &names);
    for (i, worker) in case.workers.iter().enumerate() {
        assert_eq!(result[i], worker.result, "{case:?}");
        assert_eq!(again[i], worker.again, "{case:?}");
        assert_eq!(starts(temp.path(), &names[i]), worker.starts, "{case:?}");
    }
}

// Hold both pipes past the same deadline in all four cases. Only the
// collector joins vary. Later joins cannot restore missing evidence.
#[tokio::test(start_paused = true)]
async fn paired_collectors_match_lean() {
    use crate::process::{
        CompletionGuard, await_output, combine_process_and_output,
        tests::{drain_task, output_ref},
    };

    let mut seen = Vec::new();
    for line in CORPUS.lines() {
        let row: serde_json::Value = serde_json::from_str(line).unwrap();
        let Some(pair) = row.get("collectors") else {
            continue;
        };
        assert_eq!(row["mode"], "internal-fixture");
        let joins: [bool; 2] = serde_json::from_value(pair.clone()).unwrap();
        seen.push(joins);
        let (_temp, handler, _) = setup();
        for (index, joined) in joins.into_iter().enumerate() {
            let guard =
                CompletionGuard::enter(&handler.active_output_drains, &handler.output_drain_failed);
            let kind = if joined {
                "complete"
            } else {
                "close_timed_out"
            };
            let collector = drain_task("collector", kind, output_ref());
            while joined && !collector.is_finished() {
                tokio::task::yield_now().await;
            }
            let outcome = await_output(
                EffectId(1),
                drain_task("stdout", "close_timed_out", ()),
                drain_task("stderr", "close_timed_out", ()),
                collector,
                Instant::now() + BUDGET,
                None,
            )
            .await;
            assert_eq!(outcome.quiescent, joined);
            let (exit, _, output) = combine_process_and_output(
                Ok(ProcessTermination::Exit(75)),
                outcome.finish(guard),
                &ExecutionContext::EnvironmentHook,
                output_ref(),
            )
            .unwrap();
            let issue = DisposalIssue::from_receipt(exit, output);
            assert_eq!(row["results"][index], status(issue.as_ref()));
        }
        let report = handler.drain_for_shutdown(BUDGET).await;
        assert!(report.all_reaped);
        assert_eq!(row["cleanup"], report.output_drains_joined);
        assert_eq!(
            row["cleanup"],
            crate::shell::drain_cleanup_admitted(&report, true, true)
        );
    }
    assert_eq!(
        seen,
        [[false, false], [false, true], [true, false], [true, true]]
    );
}

fn termination_for(row: &serde_json::Value) -> ProcessTermination {
    use ProcessTermination::{Cancelled, Exit, OutOfMemory, ProcessLimit, Timeout};
    [
        Exit(0),
        Exit(75),
        Timeout,
        Cancelled,
        OutOfMemory,
        ProcessLimit,
    ]
    .into_iter()
    .find(|t| row["termination"] == encode(*t))
    .unwrap()
}

fn projection(row: &serde_json::Value) {
    let termination = termination_for(row);
    let output = if row["complete"].as_bool().unwrap() {
        ProcessOutputState::Complete
    } else {
        ProcessOutputState::CloseTimedOut
    };
    let issue = DisposalIssue::from_receipt(termination, output);
    assert_eq!(row["result"], status(issue.as_ref()), "{row}");
}

const CORPUS: &str = include_str!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../formal/HoiminOracle/corpus/environment-disposal.jsonl"
));

#[test]
fn hook_evidence_matches_lean() {
    use crate::process::{
        combine_process_and_output,
        tests::{execution_context, output_ref},
    };
    let (_temp, mut handler, mut test) = setup();
    let pool = Arc::get_mut(handler.environments.as_mut().unwrap()).unwrap();
    pool.hooks.create = vec![crate::cli::command_arg(&"create".into())];
    pool.hooks.reset = vec![crate::cli::command_arg(&"reset".into())];
    pool.hooks.destroy = vec![crate::cli::command_arg(&"destroy".into())];
    let mut failures = Vec::new();
    let mut count = 0;
    for line in CORPUS.lines() {
        let row: serde_json::Value = serde_json::from_str(line).unwrap();
        let Some(origin) = row["origin"].as_str() else {
            continue;
        };
        test.process.context = execution_context(origin);
        let phase = row["phase"].as_str().unwrap();
        let worker = u32::try_from(count).unwrap();
        let mut reservation = pool.reserve(worker, &test).unwrap();
        if phase == "reset" {
            let original = reservation.name;
            pool.registry
                .lock()
                .unwrap()
                .leases
                .get_mut(&worker)
                .unwrap()
                .state = LeaseState::NeedsReset;
            reservation = pool.reserve(worker, &test).unwrap();
            assert_eq!(reservation.name, original);
        }
        let hook = if phase == "destroy" {
            let registry = pool.registry.lock().unwrap();
            let Disposal::Pending(request) = &registry.leases[&worker].disposal else {
                panic!("no destroy request")
            };
            (**request).clone()
        } else {
            pool.hook(&test, reservation.command, &reservation.name)
        };
        assert_eq!(hook.process.argv, [crate::cli::command_arg(&phase.into())]);
        assert_eq!(hook.process.context.mutant_id(), None);
        assert_eq!(hook.process.context.worker(), None);
        let error = |code| EffectFailed::other(test.process.id, code, "fixture");
        let output = match row["output"].as_str().unwrap() {
            "complete" => Ok(output_ref()),
            "close_timeout" => Err(error(hoimin_core::PROCESS_OUTPUT_CLOSE_TIMEOUT_CODE)),
            "failed" => Err(error("process.stdout.read")),
            _ => unreachable!(),
        };
        let combined = combine_process_and_output(
            Ok(termination_for(&row)),
            output,
            &hook.process.context,
            output_ref(),
        );
        let actual = match &combined {
            Ok((t, _, o)) => status(DisposalIssue::from_receipt(*t, *o).as_ref()),
            Err(e) if e.failure.code() == "process.stdout.read" => "output_error".into(),
            Err(e) => e.failure.code().to_owned(),
        };
        let diagnostic = if phase == "destroy" {
            (actual != "clean").then(|| hoimin_core::ENVIRONMENT_DESTROY_CODE.to_owned())
        } else {
            let receipt = combined.map(|(termination, output, output_state)| ProcessFinished {
                id: test.process.id,
                worker: None,
                termination,
                output,
                output_state,
                elapsed: Duration::ZERO,
                resource_mode: hoimin_core::ResourceMode::BestEffort,
            });
            reservation.check(test.process.id, receipt).err().map(|e| {
                assert!(e.failure.message().contains(&reservation.name));
                e.failure.code().to_owned()
            })
        };
        assert_eq!(row["admitted"], diagnostic.is_none(), "{row}");
        assert_eq!(row["diagnostic"], serde_json::json!(diagnostic), "{row}");
        if row["result"] != actual {
            failures.push((row, actual));
        }
        count += 1;
    }
    assert_eq!(count, 108);
    assert_eq!(failures.len(), 0, "first mismatch: {:?}", failures.first());
}

#[test]
fn binding_an_environment_sets_the_worker_root_used_by_hooks() {
    let (_temp, handler, test) = setup();
    let pool = handler.environments.as_ref().unwrap();
    let worker = pool.root.join("worker");
    let test = test.with_environment(CommandEnvironment {
        cwd: worker.clone(),
        env: BTreeMap::new(),
    });
    let hook = pool.hook(&test, &pool.hooks.create, "lease");
    assert_eq!(test.process.cwd, worker);
    assert_eq!(hook.process.cwd, pool.root);
    let env = hook.environment.unwrap();
    assert_eq!(
        env[std::ffi::OsStr::new("HOIMIN_WORKER_ROOT")],
        worker.as_str()
    );
}

#[tokio::test]
async fn shutdown_matches_lean() {
    let mut counts = (0, 0, 0);
    let mut pairs = Vec::new();
    for line in CORPUS.lines() {
        let mut row: serde_json::Value = serde_json::from_str(line).unwrap();
        let fields = row.as_object_mut().unwrap();
        assert_eq!(fields.remove("schema").unwrap(), 2);
        let mode = fields.remove("mode").unwrap();
        if mode == "strict" {
            // Public CLI diagnostics are exercised by managed.py.
            counts.2 += 1;
            continue;
        }
        assert_eq!(mode, "internal-fixture");
        if fields.contains_key("origin")
            || fields.contains_key("collectors")
            || fields.contains_key("route")
            || fields.contains_key("deferrals")
            || fields.contains_key("finalization")
        {
            continue;
        }
        if fields.contains_key("termination") {
            projection(&row);
            counts.1 += 1;
            continue;
        }
        let case: Case = serde_json::from_value(row).unwrap();
        if let Some(ids) = case.worker_ids {
            assert_eq!(case.schedule, "peer_reset");
            pairs.push(ids);
        }
        tokio::time::timeout(Duration::from_secs(35), replay(&case))
            .await
            .expect("fixture timeout");
        counts.0 += 1;
    }
    assert_eq!(pairs, [[0, 1], [1, 7]]);
    assert_eq!(counts, (47, 12, 10));
}
