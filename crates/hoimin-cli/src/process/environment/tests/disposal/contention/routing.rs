//! Exercise `register_run` with and without a pool. The probe and pre-bound
//! hook are synthetic callers, including when admission has already closed.
use super::*;

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct RouteCase {
    schema: u32,
    mode: String,
    configured: bool,
    context: String,
    prior: String,
    sealed: bool,
    expected: Expected,
}

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Expected {
    route: String,
    worker: Option<u32>,
    slot: String,
    other_active: usize,
    destroys: usize,
}

#[test]
#[ignore = "records the actual command's environment once in its working directory"]
fn record_child() {
    let receipt = std::fs::File::create_new("routed").unwrap();
    serde_json::to_writer(receipt, &std::env::var("HOIMIN_ENVIRONMENT_ID").ok()).unwrap();
}

fn command(rig: &Replay, context: &str) -> ProcessRequest {
    let mut test = worker_request(&rig.request, 0);
    test.process.id = id(2);
    test.process.argv = child_command("contention::routing::record_child");
    test.process.limits.timeout = BUDGET;
    if context == "hook" {
        let pool = rig.handler.environments.as_ref().unwrap();
        return pool.hook(&test, &test.process.argv, "outer");
    }
    test.process.context = crate::process::tests::execution_context(context);
    let mut env = CommandEnvironment {
        cwd: test.process.cwd.clone(),
        env: std::env::vars_os().collect(),
    };
    if context == "probe" {
        env.env
            .insert("HOIMIN_ENVIRONMENT_ID".into(), "probe-sentinel".into());
    } else {
        env.set_execution_metadata("run", test.process.context.mutant_id());
    }
    test.with_environment(env)
}

async fn hold(rig: &mut Replay, i: usize) {
    let mut call = Call::submit(&rig.handler, &rig.request, i, false);
    call.poll().await;
    rig.calls[i] = Some(call);
    rig.claim(i, if i == 0 { "Creating" } else { "Resetting" })
        .await;
}

async fn settle(rig: &mut Replay, i: usize, retire: bool) {
    rig.publish(i, if retire { "Retired" } else { "Reusable" })
        .await;
    let outcome = rig.calls[i].as_mut().unwrap().task.take().unwrap().await;
    if retire {
        assert_eq!(outcome.unwrap_err().failure.code(), "environment.create");
    } else {
        assert_eq!(outcome.unwrap().termination, ProcessTermination::Exit(0));
    }
}

async fn prepare(rig: &mut Replay, prior: &str) -> Option<usize> {
    if prior == "unused" {
        return None;
    }
    hold(rig, 0).await;
    if prior == "creating" {
        return Some(0);
    }
    settle(rig, 0, prior == "retired").await;
    match prior {
        "dirty" | "retired" => None,
        "resetting" => {
            hold(rig, 1).await;
            Some(1)
        }
        _ => panic!("unknown prior {prior}"),
    }
}

fn check_slot(rig: &mut Replay, slot: &str, sealed: bool) {
    let dir = rig.root.path().join("worker-0");
    let slot = match slot {
        "unused" => "Unused",
        "creating" => "Creating",
        "dirty" => "Dirty",
        "resetting" => "Resetting",
        "retired" => "Quarantined",
        _ => panic!("unknown slot {slot}"),
    };
    if let Some(pool) = &rig.handler.environments {
        let registry = pool.registry.lock().unwrap();
        assert_eq!(registry.sealed, sealed);
        assert!(registry.leases.keys().all(|&w| w == 0));
        rig.workers[0].check(&dir, registry.leases.get(&0), slot);
    } else {
        assert!(!sealed);
        rig.workers[0].check(&dir, None, slot);
    }
}

async fn replay(case: &RouteCase) {
    let mut rig = Replay::new(false, false);
    let held = prepare(&mut rig, &case.prior).await;
    let test = command(&rig, &case.context);
    let receipt = test.process.cwd.join("routed");
    if !case.configured {
        rig.handler = rig
            .handler
            .with_environments(rig.request.process.cwd.clone(), None);
    }
    if case.sealed {
        rig.handler.drain_for_shutdown(Duration::ZERO).await;
    }
    check_slot(&mut rig, &case.prior, case.sealed);
    let expected = &case.expected;
    let registered = rig.handler.register_run(test);
    assert_eq!(
        rig.handler.active_lifecycles_for_tests(),
        expected.other_active + 1
    );
    let outcome = registered.await;
    assert_eq!(
        rig.handler.active_lifecycles_for_tests(),
        expected.other_active
    );
    let route = expected.route.as_str();
    if matches!(route, "create" | "reset") {
        rig.workers[0].phases.push(route.into());
    }
    check_slot(&mut rig, &expected.slot, case.sealed);
    let name = rig.workers[0].name.as_deref();
    assert_eq!(usize::from(name.is_some()), expected.destroys);
    if route == "unavailable" {
        let err = outcome.unwrap_err();
        assert_eq!(err.id, id(2));
        assert_eq!(err.failure.code(), "environment.unavailable");
        assert!(!receipt.try_exists().unwrap());
    } else {
        let done = outcome.unwrap();
        assert_eq!(done.id, id(2));
        assert_eq!(done.worker, expected.worker);
        assert_eq!(done.termination, ProcessTermination::Exit(0), "{case:?}");
        assert!(done.output_state.is_complete());
        let observed: Option<String> =
            serde_json::from_slice(&std::fs::read(receipt).unwrap()).unwrap();
        let wanted = match (route, case.context.as_str()) {
            ("create" | "reset", _) => Some(name.unwrap()),
            ("direct", "hook") => Some("outer"),
            ("direct", "probe") => Some("probe-sentinel"),
            ("direct", _) => None,
            _ => panic!("unknown route {route}"),
        };
        assert_eq!(observed.as_deref(), wanted, "{case:?}");
    }
    if let Some(i) = held {
        settle(&mut rig, i, false).await;
        check_slot(&mut rig, "dirty", case.sealed);
    }
    rig.finish(None).await;
}

#[tokio::test(flavor = "current_thread")]
async fn routes_match_lean() {
    let corpus = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../formal/HoiminOracle/corpus/environment-routing.jsonl"
    ));
    let mut seen = std::collections::BTreeSet::new();
    for line in corpus.lines() {
        let case: RouteCase = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 1);
        assert_eq!(case.mode, "internal-fixture");
        tokio::time::timeout(BUDGET * 4, replay(&case))
            .await
            .unwrap_or_else(|_| panic!("missed barrier in {case:?}"));
        assert!(seen.insert((case.configured, case.prior, case.sealed, case.context)));
    }
    assert_eq!(seen.len(), 44);
}
