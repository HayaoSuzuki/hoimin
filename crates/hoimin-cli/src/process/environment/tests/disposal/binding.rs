//! Keep the production process environment intact. A private driver inherits
//! stale metadata and runs real hook and test commands from different roots.
use super::*;
use crate::process::{ProcessCancellation, ProcessStartGate};
use serde_json::{Value, json};
use std::ffi::OsStr;

const KEYS: [&str; 4] = [
    "HOIMIN_WORKER_ROOT",
    "HOIMIN_RUN_ID",
    "HOIMIN_MUTANT_ID",
    "HOIMIN_ENVIRONMENT_ID",
];
const EXTRA: &str = "HOIMIN_RUN_ID_EXTRA";

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Binding {
    schema: u32,
    mode: String,
    order: [usize; 3],
    pending: Value,
    calls: Vec<Value>,
}

fn check_spelling(key: &OsStr) {
    for name in KEYS {
        if key.eq_ignore_ascii_case(name) {
            assert_eq!(key, OsStr::new(name));
        }
    }
}

fn record(phase: &str) {
    for (key, _) in std::env::vars_os() {
        check_spelling(&key);
    }
    let worker = std::path::PathBuf::from(std::env::var_os(KEYS[0]).unwrap());
    let project = worker.parent().unwrap();
    let cwd = std::fs::canonicalize(".").unwrap();
    let label = worker.file_name().unwrap().to_str().unwrap();
    let directory = if cwd == std::fs::canonicalize(project).unwrap() {
        "project"
    } else {
        assert_eq!(cwd, std::fs::canonicalize(&worker).unwrap());
        label
    };
    let row = json!({
        "phase": phase,
        "cwd": directory,
        "worker": label,
        "run": std::env::var(KEYS[1]).unwrap(),
        "mutant": std::env::var(KEYS[2]).ok(),
        "extra": std::env::var(EXTRA).unwrap(),
    });
    let name = std::env::var(KEYS[3]).unwrap();
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(project.join("receipts"))
        .unwrap();
    writeln!(file, "{}", json!([name, row])).unwrap();
}

#[test]
#[ignore = "records actual create metadata"]
fn create_child() {
    record("create");
}

#[test]
#[ignore = "records actual reset metadata"]
fn reset_child() {
    record("reset");
}

#[test]
#[ignore = "records actual test metadata"]
fn test_child() {
    record("test");
}

#[test]
#[ignore = "records actual destroy metadata"]
fn destroy_child() {
    record("destroy");
}

fn prepare(base: &ProcessRequest, i: u32) -> ProcessRequest {
    let mut test = base.clone();
    let run_id = format!("run-{i}");
    let mutant = (i != 0).then(|| format!("mutant-{i}"));
    let mut env = CommandEnvironment {
        cwd: base.process.cwd.join(format!("worker-{i}")),
        env: std::env::vars_os().collect(),
    };
    std::fs::create_dir(&env.cwd).unwrap();
    // The map can contain both spellings even on a case-insensitive host.
    for name in KEYS {
        env.env
            .insert(name.to_ascii_lowercase().into(), "stale".into());
        env.env.insert(name.into(), "stale".into());
    }
    env.set_execution_metadata(&run_id, mutant.as_deref());
    for key in env.env.keys() {
        check_spelling(key);
        assert_ne!(key, OsStr::new(KEYS[3]));
    }
    test.process.context = if let Some(mutant_id) = mutant {
        ExecutionContext::Mutant(hoimin_core::MutantContext {
            worker: 0,
            run_id,
            mutant_id,
        })
    } else {
        ExecutionContext::Baseline(BaselineContext { worker: 0, run_id })
    };
    test.process.id = EffectId(81 + u64::from(i));
    test.process.argv = child_command("binding::test_child");
    test.process.limits.timeout = BUDGET;
    test.process.limits.max_memory_bytes += u64::from(i) * 1024 * 1024;
    test.process.limits.max_processes += i;
    test.with_environment(env)
        .with_cancellation(ProcessCancellation::new())
        .with_start_gate(ProcessStartGate::new())
        .with_run_deadline(Instant::now() + BUDGET)
}

fn pending(pool: &Pool, case: &Binding) -> (String, ProcessRequest) {
    let registry = pool.registry.lock().unwrap();
    assert_eq!(registry.leases.len(), 1);
    let lease = &registry.leases[&0];
    assert_eq!(lease.state, LeaseState::NeedsReset);
    let Disposal::Pending(saved) = &lease.disposal else {
        panic!("missing retained destroy request");
    };
    let p = &saved.process;
    assert!(matches!(p.context, ExecutionContext::EnvironmentHook));
    assert_eq!(p.cwd, pool.root);
    assert_eq!(p.argv, pool.hooks.destroy);
    assert_eq!(p.limits.timeout, pool.hooks.timeout);
    assert_eq!(p.limits.max_output_bytes, 0);
    assert_eq!(
        json!({
            "effect": p.id.0,
            "memory": p.limits.max_memory_bytes,
            "processes": p.limits.max_processes,
        }),
        case.pending
    );
    (lease.name.clone(), (**saved).clone())
}

fn receipts(root: &Path, name: &str) -> Vec<Value> {
    std::fs::read_to_string(root.join("receipts"))
        .unwrap()
        .lines()
        .map(|line| {
            let (id, row): (String, Value) = serde_json::from_str(line).unwrap();
            assert_eq!(id, name);
            row
        })
        .collect()
}

// Let the registered cleanup task cross its entry deadline without
// starting a process. Only this pre-spawn outcome permits resubmission.
async fn expire(handler: &ProcessHandler) -> Instant {
    let mut owner = handler.clone();
    let pause = owner.pause_entry_for_tests();
    let deadline = Instant::now() + BUDGET;
    let mut drain = Box::pin(owner.drain_until(deadline));
    tokio::select! {
        () = pause.entered.notified() => (),
        report = &mut drain => panic!("missed destroy entry: {report:?}"),
    }
    tokio::time::pause();
    tokio::time::advance(BUDGET + Duration::from_secs(1)).await;
    pause.release.notify_one();
    let start = std::time::Instant::now();
    while handler.active_lifecycles_for_tests() > 0 {
        assert!(start.elapsed() < BUDGET, "cleanup did not settle");
        tokio::task::yield_now().await;
    }
    tokio::time::resume();
    let report = drain.await;
    assert_eq!(report.environment_errors.len(), 1);
    assert_eq!(report.environment_errors[0].kind, DisposalIssue::Deferred);
    deadline
}

async fn replay(case: &Binding) {
    let (root, mut handler, base) = setup();
    let pool = Arc::get_mut(handler.environments.as_mut().unwrap()).unwrap();
    pool.hooks.create = child_command("binding::create_child");
    pool.hooks.reset = child_command("binding::reset_child");
    pool.hooks.destroy = child_command("binding::destroy_child");
    pool.hooks.timeout = BUDGET + Duration::from_secs(1);
    let pool = handler.environments.as_ref().unwrap();
    let tests = [0, 1, 2].map(|i| prepare(&base, i));
    let mut tasks = tests
        .each_ref()
        .map(|r| Some(handler.register_run(r.clone())));
    let first = &tests[case.order[0]];
    assert_eq!(handler.active_lifecycles_for_tests(), 3);
    assert!(pool.registry.lock().unwrap().leases.is_empty());
    let mut name = None;
    for (step, i) in case.order.into_iter().enumerate() {
        let result = tasks[i].take().unwrap().await.unwrap();
        assert_eq!(result.id, tests[i].process.id);
        assert_eq!(result.worker, Some(0));
        assert_eq!(result.termination, ProcessTermination::Exit(0));
        assert!(result.output_state.is_complete());
        let (id, saved) = pending(pool, case);
        assert_eq!(saved.run_deadline, first.run_deadline);
        assert_eq!(name.get_or_insert_with(|| id.clone()), &id);
        assert_eq!(receipts(root.path(), &id), case.calls[..2 * (step + 1)]);
    }
    let name = name.unwrap();
    assert!(Uuid::parse_str(name.strip_prefix('h').unwrap()).is_ok());
    first.cancellation.cancel();
    first.start_gate.as_ref().unwrap().cancel();
    let (_, original) = pending(pool, case);
    assert!(original.cancellation.is_cancelled());
    assert!(original.start_gate.as_ref().unwrap().is_cancelled());
    let expired = expire(&handler).await;
    let (id, saved) = pending(pool, case);
    assert_eq!(id, name);
    assert_eq!(saved.environment, original.environment);
    assert_eq!(saved.run_deadline, Some(expired));
    assert!(!saved.cancellation.is_cancelled());
    assert!(saved.start_gate.is_none());
    assert_eq!(receipts(root.path(), &name), case.calls[..6]);
    for _ in 0..2 {
        let report = handler.drain_for_shutdown(BUDGET).await;
        assert!(
            report.all_reaped && report.output_drains_joined,
            "{report:?}"
        );
        assert!(report.environment_errors.is_empty(), "{report:?}");
        assert_eq!(receipts(root.path(), &name), case.calls);
    }
}

#[tokio::test]
#[ignore = "uses the isolated inherited environment from binding_matches_lean"]
async fn driver() {
    let corpus = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../formal/HoiminOracle/corpus/environment-binding.jsonl"
    ));
    let mut orders = std::collections::BTreeSet::new();
    for line in corpus.lines() {
        let case: Binding = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 1);
        assert_eq!(case.mode, "internal-fixture");
        assert!(orders.insert(case.order));
        assert_eq!(case.calls.len(), 7);
        tokio::time::timeout(BUDGET * 6, replay(&case))
            .await
            .unwrap_or_else(|_| panic!("fixture timeout: {case:?}"));
    }
    assert_eq!(orders.len(), 6);
    println!("observed all six binding orders");
}

#[test]
fn binding_matches_lean() {
    let mut driver = std::process::Command::new(std::env::current_exe().unwrap());
    for name in KEYS {
        driver
            .env(name, "stale")
            .env(name.replacen("HOIMIN", "Hoimin", 1), "alias");
    }
    let result = driver
        .env(EXTRA, "preserved")
        .args([
            "--ignored",
            "--exact",
            "--nocapture",
            "process::environment::tests::disposal::binding::driver",
        ])
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&result.stdout);
    assert!(
        result.status.success() && stdout.contains("observed all six binding orders"),
        "{stdout}\n{}",
        String::from_utf8_lossy(&result.stderr)
    );
}
