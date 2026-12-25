//! Match `Pool::errors` in its original order, including the largest worker ID.
use super::*;

type Rows = Vec<(String, String)>;

#[derive(Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Sparse {
    schema: u32,
    mode: String,
    worker: [u32; 5],
    order: [usize; 5],
    fail: Vec<usize>,
    owners: [usize; 4],
    held: Rows,
    cut: Rows,
    last: Rows,
}

fn request(base: &ProcessRequest, case: &Sparse, i: usize) -> ProcessRequest {
    let mut test = worker_request(base, case.worker[i]);
    test.process.id = EffectId(100 + u64::try_from(i).unwrap());
    test.process.argv = child_command("contention::test_child");
    test.process.cwd = base.process.cwd.join(format!("ticket-{i}"));
    test.process.limits.timeout = BUDGET;
    let mut env: BTreeMap<_, _> = std::env::vars_os().collect();
    env.insert("TEST_TICKET".into(), format!("test-{i}").into());
    test.environment = Some(env);
    std::fs::create_dir(&test.process.cwd).unwrap();
    let code = if case.fail.contains(&i) { 75 } else { 0 };
    std::fs::write(test.process.cwd.join("action"), format!("exit:{code}")).unwrap();
    test
}

fn check_pending(pool: &Pool, case: &Sparse) -> BTreeMap<String, String> {
    let registry = pool.registry.lock().unwrap();
    assert_eq!(registry.leases.len(), case.owners.len());
    let mut names = BTreeMap::new();
    for ((&worker, lease), i) in registry.leases.iter().zip(case.owners) {
        assert_eq!(worker, case.worker[i]);
        assert_eq!(lease.state, LeaseState::NeedsReset);
        let Disposal::Pending(saved) = &lease.disposal else {
            panic!("missing pending command");
        };
        assert_eq!(saved.process.id, EffectId(100 + u64::try_from(i).unwrap()));
        let label = format!("ticket-{i}");
        assert!(names.insert(lease.name.clone(), label).is_none());
    }
    for i in case.order {
        let key = case.worker[i];
        let name = &registry.leases[&key].name;
        let hook = if case.owners.contains(&i) {
            "create"
        } else {
            "reset"
        };
        let calls = std::fs::read_to_string(pool.root.join(format!("ticket-{i}/calls"))).unwrap();
        assert_eq!(
            calls.lines().collect::<Vec<_>>(),
            [format!("{hook} {name}"), format!("test-{i} {name}")]
        );
    }
    names
}

async fn replay(case: &Sparse) {
    let (root, mut handler, base) = setup();
    let pool = Arc::get_mut(handler.environments.as_mut().unwrap()).unwrap();
    pool.hooks = Hooks {
        create: child_command("contention::create_child"),
        reset: child_command("contention::reset_child"),
        destroy: child_command("destroy_child"),
        timeout: BUDGET,
    };
    let pool = handler.environments.as_ref().unwrap();
    let mut tasks =
        std::array::from_fn::<_, 5, _>(|i| Some(handler.register_run(request(&base, case, i))));
    assert_eq!(handler.active_lifecycles_for_tests(), 5);
    for i in case.order {
        let result = tasks[i].take().unwrap().await.unwrap();
        assert_eq!(result.worker, Some(case.worker[i]));
        assert_eq!(result.termination, ProcessTermination::Exit(0));
        assert!(result.output_state.is_complete());
    }
    let names = check_pending(pool, case);
    for (id, label) in &names {
        std::fs::write(root.path().join(id), label).unwrap();
    }
    let rows = |errors: &[EnvironmentIssue]| -> Rows {
        errors
            .iter()
            .map(|e| (names[&e.id].clone(), status(Some(&e.kind))))
            .collect()
    };
    let (held, cut) = orphan::registered_batch(&handler, names.len(), true).await;
    assert_eq!(rows(&held), case.held);
    assert_eq!(rows(&cut.environment_errors), case.cut);
    assert!(cut.all_reaped && cut.output_drains_joined);
    assert_eq!(names, check_pending(pool, case));
    assert!(names.keys().all(|id| starts(root.path(), id) == 0));
    let (held, done) = orphan::registered_batch(&handler, names.len(), false).await;
    assert_eq!(rows(&held), case.held);
    assert_eq!(rows(&done.environment_errors), case.last);
    assert!(done.all_reaped && done.output_drains_joined && done.secondary_errors.is_empty());
    assert_eq!(check_retry(&handler, None).await, done);
    for id in names.keys() {
        assert_eq!(starts(root.path(), id), 1);
    }
}

#[tokio::test]
async fn sparse_reports_match_lean() {
    let corpus = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../formal/HoiminOracle/corpus/environment-sparse.jsonl"
    ));
    let mut orders = std::collections::BTreeSet::new();
    let mut lengths = std::collections::BTreeSet::new();
    for line in corpus.lines() {
        let case: Sparse = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 1);
        assert_eq!(case.mode, "internal-fixture");
        assert!(orders.insert(case.order));
        assert!(case.worker.contains(&u32::MAX));
        lengths.insert(case.last.len());
        tokio::time::timeout(BUDGET * 4, replay(&case))
            .await
            .unwrap_or_else(|_| panic!("fixture timeout: {case:?}"));
    }
    assert_eq!(orders.len(), 6);
    assert!(lengths.into_iter().eq(0..=4));
}
