//! Observe real destroy children through successive shutdown calls. The test
//! controls admission, process evidence and a barrier inside the child.
use super::*;
use crate::process::ProcessDrainReport;
use std::io::Write;

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
    mode: String,
    schedule: String,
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
        std::fs::canonicalize(worker).unwrap(),
        std::fs::canonicalize(root.join("worker")).unwrap()
    );
    assert_eq!(std::env::var("HOIMIN_RUN_ID").unwrap(), "run");
    assert!(std::env::var_os("HOIMIN_MUTANT_ID").is_none());
    let mut calls = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open("calls")
        .unwrap();
    writeln!(calls, "{name}").unwrap();
    drop(calls);
    if root.join("hold").exists() {
        let start = std::time::Instant::now();
        std::fs::write("started", "").unwrap();
        while !root.join("release").exists() {
            assert!(start.elapsed() < BUDGET, "parent did not release child");
            std::thread::sleep(Duration::from_millis(5));
        }
    }
    match std::fs::read_to_string("action").unwrap().as_str() {
        "pass" => (),
        "fail" => panic!("intentional destroy failure"),
        "timeout" => std::thread::sleep(Duration::from_secs(60)),
        _ => unreachable!(),
    }
}

fn status(report: &ProcessDrainReport, name: &str) -> &'static str {
    match report.environment_errors.as_slice() {
        [] => "clean",
        [msg] if !msg.contains(name) => "missing_id",
        [msg] if msg.contains("deferred") => "deferred",
        [msg] if msg.contains("unconfirmed") => "unconfirmed",
        [_] => "failed",
        _ => "duplicate",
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
    let concurrent = if schedule == "concurrent" {
        Some(handler.drain_for_shutdown(Duration::ZERO).await)
    } else {
        None
    };
    // Drop only the owner of the observation while a child is registered.
    drop(drain);
    if schedule == "registered_cutoff" {
        tokio::time::pause();
        tokio::time::advance(BUDGET + Duration::from_secs(1)).await;
        pause.release.notify_one();
        let start = std::time::Instant::now();
        while handler.active_lifecycles_for_tests() > 0 {
            assert!(start.elapsed() < BUDGET, "pre-spawn task did not settle");
            tokio::task::yield_now().await;
        }
        tokio::time::resume();
        return Some(handler.drain_for_shutdown(Duration::ZERO).await);
    }
    pause.release.notify_one();
    concurrent
}

async fn replay(case: &Case) -> (Option<String>, String, String, usize) {
    let (temp, mut handler, mut request) = setup();
    request.process.cwd.push("worker");
    std::fs::create_dir(&request.process.cwd).unwrap();
    std::fs::write(temp.path().join("action"), &case.hook).unwrap();
    let pool = Arc::get_mut(handler.environments.as_mut().unwrap()).unwrap();
    let exe = std::env::current_exe().unwrap().into_os_string();
    pool.hooks.destroy = [
        exe,
        "--ignored".into(),
        "--exact".into(),
        "process::environment::tests::disposal::destroy_child".into(),
    ]
    .iter()
    .map(crate::cli::command_arg)
    .collect();
    pool.hooks.timeout = Duration::from_secs(3);
    let (name, _) = pool.reserve(0, &request).unwrap();
    let first = match case.schedule.as_str() {
        "normal" => None,
        "running" => {
            std::fs::write(temp.path().join("hold"), "").unwrap();
            tokio::select! {
                () = async {
                    while !temp.path().join("started").exists() {
                        tokio::time::sleep(Duration::from_millis(5)).await;
                    }
                } => (),
                report = handler.drain_for_shutdown(BUDGET) =>
                    panic!("missed running child barrier: {report:?}"),
            }
            // The losing drain future has been dropped. Observe via a new call.
            std::fs::write(temp.path().join("release"), "").unwrap();
            None
        }
        "idle_cutoff" => Some(handler.drain_for_shutdown(Duration::ZERO).await),
        "busy" => {
            let pending = handler.register_run(request);
            let report = handler.drain_for_shutdown(Duration::ZERO).await;
            drop(pending);
            Some(report)
        }
        "lost_reap" | "lost_output" => {
            if case.schedule == "lost_reap" {
                handler.inject_process_reap_failure();
            } else {
                handler
                    .output_drain_failed
                    .store(true, std::sync::atomic::Ordering::Release);
            }
            Some(handler.drain_for_shutdown(BUDGET).await)
        }
        "dropped" | "registered_cutoff" | "concurrent" => {
            at_registration(&mut handler, &case.schedule).await
        }
        _ => panic!("unknown schedule: {case:?}"),
    };
    let result = handler.drain_for_shutdown(BUDGET).await;
    let again = handler.clone().drain_for_shutdown(BUDGET).await;
    let calls = match std::fs::read_to_string(temp.path().join("calls")) {
        Ok(data) => data,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(error) => panic!("cannot read hook receipt: {error}"),
    };
    assert!(calls.lines().all(|line| line == name));
    (
        first.map(|r| status(&r, &name).to_owned()),
        status(&result, &name).into(),
        status(&again, &name).into(),
        calls.lines().count(),
    )
}

#[tokio::test]
async fn shutdown_matches_lean() {
    let corpus = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../formal/HoiminOracle/corpus/environment-disposal.jsonl"
    ));
    let mut mismatches = Vec::new();
    let mut count = 0;
    for line in corpus.lines() {
        let case: Case = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 1);
        assert_eq!(case.mode, "strict");
        let actual = tokio::time::timeout(Duration::from_secs(35), replay(&case))
            .await
            .expect("fixture timeout");
        if actual
            != (
                case.first.clone(),
                case.result.clone(),
                case.again.clone(),
                case.starts,
            )
        {
            mismatches.push(format!("{case:?} observed {actual:?}"));
        }
        count += 1;
    }
    assert_eq!(count, 19);
    assert_eq!(mismatches, Vec::<String>::new());
}
