#[path = "support/workers_model.rs"]
#[allow(dead_code)] // PBT/fuzz own arbitrary histories and decoding.
mod model;
#[path = "support/quint.rs"]
#[allow(dead_code)] // This model contains lists/records, not ITF sets.
mod quint;
use model::{Command as C, Verdict};

fn decode(action: &serde_json::Value) -> (C, Verdict) {
    let payload = &action["value"];
    let worker = || u8::try_from(quint::number(&payload["worker"])).unwrap();
    match action["tag"].as_str().unwrap() {
        "Ack" => (
            match quint::number(&payload["outcome"]) {
                1 => C::Ack(worker(), false),
                2 => C::Ack(worker(), true),
                4 => C::Timeout(worker()),
                other => panic!("unknown worker outcome {other}"),
            },
            Verdict::Accepted,
        ),
        "Drain" => (C::Ack(worker(), false), Verdict::Accepted),
        "Global" => (C::Global, Verdict::Accepted),
        "Stop" => (
            C::Stop(
                u8::try_from(quint::number(&payload["cause"])).unwrap(),
                1024,
            ),
            Verdict::Accepted,
        ),
        "Probe" => match payload["kind"].as_str().unwrap() {
            "identity" => (C::Identity(worker(), true), Verdict::Identity),
            "worker" => (C::Worker(worker()), Verdict::Worker),
            "wrong" => (C::Wrong(worker()), Verdict::Wrong),
            op => panic!("unknown probe {op}"),
        },
        op => panic!("unknown dispatch {op}"),
    }
}

fn replay(session: bool, trace: &str) -> (usize, bool) {
    let history = quint::states(trace);
    let mut driver = model::Driver::new(session, 2);
    for row in &history {
        let action = &row["dispatch"];
        if action["tag"] == "Init" {
            driver.assert_model(row);
            continue;
        }
        let (command, expected) = decode(action);
        assert_eq!(driver.apply(command), expected);
        driver.assert_model(row);
    }
    (history.len(), driver.snapshot().mode == 6)
}

#[rstest::rstest]
#[case::trace_0(include_str!("../../../formal/quint/traces/workers_0.itf.json"), false)]
#[case::trace_1(include_str!("../../../formal/quint/traces/workers_1.itf.json"), false)]
#[case::trace_2(include_str!("../../../formal/quint/traces/workers_2.itf.json"), false)]
#[case::trace_3(include_str!("../../../formal/quint/traces/workers_3.itf.json"), false)]
#[case::trace_reverse_step_0(include_str!("../../../formal/quint/traces/workers_reverseStep_0.itf.json"), true)]
#[case::trace_completed_stop_step_0(include_str!("../../../formal/quint/traces/workers_completedStopStep_0.itf.json"), true)]
#[case::trace_start_stop_step_0(include_str!("../../../formal/quint/traces/workers_startStopStep_0.itf.json"), true)]
#[case::trace_running_stop_step_0(include_str!("../../../formal/quint/traces/workers_runningStopStep_0.itf.json"), true)]
#[case::timeout(include_str!("../../../formal/quint/traces/workers_timeoutStep_0.itf.json"), true)]
#[case::timeout_stop(include_str!("../../../formal/quint/traces/workers_timeoutStopStep_0.itf.json"), true)]
#[case::measured_during_cleanup(include_str!("../../../formal/quint/traces/workers_measuredCleanupStep_0.itf.json"), true)]
fn quint_workers_matches_public_protocol(#[case] trace: &str, #[case] end_to_end: bool) {
    // Arrange.
    let session = false;
    // Act: compare each public observation with the model.
    let checked = replay(session, trace);
    // Assert.
    assert!(checked.0 > 1);
    assert!(checked.1 || !end_to_end);
}

#[rstest::rstest]
#[case::trace_0(include_str!("../../../formal/quint/traces/workers_session_0.itf.json"), false)]
#[case::trace_1(include_str!("../../../formal/quint/traces/workers_session_1.itf.json"), false)]
#[case::trace_2(include_str!("../../../formal/quint/traces/workers_session_2.itf.json"), false)]
#[case::trace_3(include_str!("../../../formal/quint/traces/workers_session_3.itf.json"), false)]
#[case::trace_reverse_step_0(include_str!("../../../formal/quint/traces/workers_session_reverseStep_0.itf.json"), true)]
#[case::trace_completed_stop_step_0(include_str!("../../../formal/quint/traces/workers_session_completedStopStep_0.itf.json"), true)]
#[case::trace_start_stop_step_0(include_str!("../../../formal/quint/traces/workers_session_startStopStep_0.itf.json"), true)]
#[case::measured_during_cleanup(include_str!("../../../formal/quint/traces/workers_session_measuredCleanupStep_0.itf.json"), true)]
#[case::trace_running_stop_step_0(include_str!("../../../formal/quint/traces/workers_session_runningStopStep_0.itf.json"), true)]
#[case::timeout(include_str!("../../../formal/quint/traces/workers_session_timeoutStep_0.itf.json"), true)]
#[case::timeout_stop(include_str!("../../../formal/quint/traces/workers_session_timeoutStopStep_0.itf.json"), true)]
fn quint_workers_session_matches_public_protocol(#[case] trace: &str, #[case] end_to_end: bool) {
    // Arrange.
    let session = true;
    // Act: compare each public observation with the model.
    let checked = replay(session, trace);
    // Assert.
    assert!(checked.0 > 1);
    assert!(checked.1 || !end_to_end);
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Graph {
    session: bool,
    commands: Vec<serde_json::Value>,
    nodes: Vec<Node>,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Node {
    snapshot: model::Snapshot,
    exit: i32,
    stop_replies: Option<[usize; 3]>,
    edges: Vec<(usize, usize)>,
}

impl Node {
    fn check(&self, driver: &model::Driver, index: usize) {
        assert_eq!(driver.snapshot(), self.snapshot, "state {index}");
        assert_eq!(driver.exit_code(), self.exit, "state {index}");
    }
}

// The first incoming path supplies a concrete machine for each Lean state.
// Check every incoming edge, including loops, before sharing that representative.
fn replay_graph(graph: &Graph) -> (usize, usize) {
    let commands: Vec<_> = graph.commands.iter().map(decode).collect();
    let mut reached = vec![None; graph.nodes.len()];
    reached[0] = Some(model::Driver::new(graph.session, 2));
    let mut checked = 0;
    let mut stops = 0;
    for (index, node) in graph.nodes.iter().enumerate() {
        let driver = reached[index].take().expect("reachable in discovery order");
        node.check(&driver, index);
        assert_eq!(node.stop_replies.is_some(), node.snapshot.mode == 0);
        assert_eq!(node.edges.is_empty(), node.snapshot.mode == 6);
        for &(input, target) in &node.edges {
            let (command, expected) = commands[input];
            let mut next = driver.clone();
            assert_eq!(next.apply(command), expected, "state {index}, {command:?}");
            if let C::Identity(worker, _) = command {
                assert_eq!(next.apply(C::Identity(worker, false)), Verdict::Identity);
            }
            graph.nodes[target].check(&next, target);
            if let (Some(costs), C::Stop(cause, _)) = (node.stop_replies, command) {
                let replies = next.clone().drain();
                assert_eq!(
                    replies,
                    costs[usize::from(cause)],
                    "state {index}, {command:?}"
                );
                assert!(replies <= 2 * node.snapshot.started.len() + 6);
                stops += 1;
            }
            if target > index && reached[target].is_none() {
                reached[target] = Some(next);
            }
            checked += 1;
        }
    }
    (checked, stops)
}

#[test]
fn lean_worker_settlement_matches_public_protocol() {
    let corpus = include_str!("../../../formal/HoiminOracle/corpus/worker-settlement.jsonl");
    let coverage: Vec<_> = corpus
        .lines()
        .map(|line| {
            let graph: Graph = serde_json::from_str(line).unwrap();
            (graph.session, graph.nodes.len(), replay_graph(&graph))
        })
        .collect();
    assert_eq!(
        coverage,
        [(false, 987, (2966, 621)), (true, 2151, (5279, 918))]
    );
}
