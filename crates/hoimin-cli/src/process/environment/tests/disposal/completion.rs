//! The supervisor can deliver a termination that the managed test
//! cannot use. Compare both stages, then observe the actual lease state
//! in the cases reproducible with a normal test executable.
use super::*;
use crate::process::{
    combine_process_and_output,
    tests::{execution_context, output_ref},
};
use serde_json::Value;

fn cases() -> impl Iterator<Item = Value> {
    include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../formal/HoiminOracle/corpus/environment-completion.jsonl"
    ))
    .lines()
    .map(|line| {
        let row: Value = serde_json::from_str(line).unwrap();
        assert_eq!(row["schema"], 1);
        assert_eq!(row["mode"], "internal-fixture");
        assert_eq!(row["checks"].as_array().unwrap().len(), 4);
        row
    })
}

fn set_evidence(handler: &ProcessHandler, check: &Value) {
    if check["lost_reap"].as_bool().unwrap() {
        inject_loss(handler, "lost_reap");
    }
    if check["lost_join"].as_bool().unwrap() {
        inject_loss(handler, "lost_output");
    }
}

#[test]
fn test_receipts_match_lean() {
    let mut count = 0;
    for row in cases() {
        let context = execution_context(row["origin"].as_str().unwrap());
        for check in row["checks"].as_array().unwrap() {
            let (_root, handler, request) = setup();
            set_evidence(&handler, check);
            // Completion reads the shared failure flags while a guard is live.
            let guard = handler.register_run(request.clone());
            assert_eq!(handler.active_lifecycles_for_tests(), 1);
            let error = |code| EffectFailed::other(request.process.id, code, "fixture");
            let output = match row["output"].as_str().unwrap() {
                "complete" => Ok(output_ref()),
                "close_timeout" => Err(error(hoimin_core::PROCESS_OUTPUT_CLOSE_TIMEOUT_CODE)),
                "failed" => Err(error("process.stdout.read")),
                _ => unreachable!(),
            };
            let combined = combine_process_and_output(
                Ok(termination_for(&row)),
                output,
                &context,
                output_ref(),
            );
            match combined {
                Err(e) => assert_eq!(check["result"], e.failure.code(), "{row}"),
                Ok((termination, output, output_state)) => {
                    let done = ProcessFinished {
                        id: request.process.id,
                        worker: context.worker(),
                        termination,
                        output,
                        output_state,
                        elapsed: Duration::ZERO,
                        resource_mode: hoimin_core::ResourceMode::BestEffort,
                    };
                    assert_eq!(
                        handler.confirmed_completion(&done),
                        check["result"] == encode(termination),
                        "{row} {check}"
                    );
                    assert!(
                        check["result"] == "environment.drain"
                            || check["result"] == encode(termination)
                    );
                }
            }
            drop(guard);
            count += 1;
        }
    }
    assert_eq!(count, 144);
}

async fn run_test(handler: &ProcessHandler, request: &ProcessRequest, end: &str) -> String {
    let cwd = &request.process.cwd;
    let run = handler.run(request.clone());
    let result = match end {
        "exit:0" => run.await,
        "exit:75" => {
            std::fs::write(cwd.join("fail-test"), "").unwrap();
            run.await
        }
        "cancelled" => {
            std::fs::write(cwd.join("hold-test"), "").unwrap();
            let cancel = async {
                while !cwd.join("running").try_exists().unwrap() {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
                request.cancellation.cancel();
            };
            let (result, signal) = tokio::join!(run, tokio::time::timeout(BUDGET, cancel));
            signal.expect("test did not reach cancellation barrier");
            result
        }
        _ => unreachable!(),
    };
    match result {
        Ok(done) => encode(done.termination),
        Err(e) => e.failure.code().to_owned(),
    }
}

#[tokio::test]
async fn lease_after_test_matches_lean() {
    let mut count = 0;
    for row in cases().filter(|r| {
        r["output"] == "complete"
            && matches!(
                r["termination"].as_str(),
                Some("exit:0" | "exit:75" | "cancelled")
            )
    }) {
        for check in row["checks"].as_array().unwrap() {
            let (root, mut handler, request) = setup();
            let mut test = admission::configure(&mut handler, &request, false);
            test.process.context = execution_context(row["origin"].as_str().unwrap());
            set_evidence(&handler, check);
            let actual = run_test(&handler, &test, row["termination"].as_str().unwrap()).await;
            assert_eq!(check["result"], actual, "{row} {check}");
            let pool = handler.environments.as_ref().unwrap();
            let (name, reusable) = {
                let registry = pool.registry.lock().unwrap();
                let lease = &registry.leases[&0];
                assert_ne!(lease.state, LeaseState::Reserved);
                (lease.name.clone(), lease.state == LeaseState::NeedsReset)
            };
            assert_eq!(check["reusable"], reusable, "{row} {check}");
            assert_eq!(
                std::fs::read_to_string(root.path().join("receipt")).unwrap(),
                name
            );
            assert_eq!(
                std::fs::read_to_string(test.process.cwd.join("receipt")).unwrap(),
                name
            );
            if !reusable {
                let error = handler.run(test).await.unwrap_err();
                assert_eq!(error.failure.code(), "environment.unavailable");
            }
            std::fs::write(root.path().join(&name), "worker-0").unwrap();
            let report = handler.drain_for_shutdown(BUDGET).await;
            assert_eq!(report.all_reaped, check["lost_reap"] == false);
            assert_eq!(report.output_drains_joined, check["lost_join"] == false);
            let authorized = check["lost_reap"] == false && check["lost_join"] == false;
            assert_eq!(starts(root.path(), &name), usize::from(authorized));
            assert_eq!(
                snapshot(&report, &[name]),
                [if authorized { "clean" } else { "deferred" }]
            );
            count += 1;
        }
    }
    assert_eq!(count, 24);
}
