//! Replay the entire shared admission graph. Only one worker advances
//! at a time, but the other can be paused while holding either lock.
use std::sync::Arc;

use super::*;

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum Cursor {
    Next(Point),
    Done(Point),
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum Signal {
    Live,
    Waiting,
    Set,
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "snake_case")]
enum Op {
    Expire,
    AskExternal,
    AskToken,
    PublishExternal,
    PublishToken,
    First,
    Second,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Node {
    schema: u8,
    workers: [Cursor; 2],
    owner: Option<usize>,
    inner: bool,
    signals: [Signal; 2],
    expired: bool,
    edges: Vec<(Op, usize)>,
}

struct Worker {
    events: mpsc::Receiver<Checkpoint>,
    paused: Option<mpsc::Sender<Command>>,
    task: Option<thread::JoinHandle<(String, bool)>>,
    cursor: Cursor,
}

impl Worker {
    fn start(runtime: &Arc<Runtime>, signals: &Signals, deadline: Tick, id: usize) -> Self {
        let runtime = Arc::clone(runtime);
        let (sender, events) = mpsc::channel();
        let dir = tempfile::tempdir().unwrap();
        let output = dir.path().join("spool");
        let mut handler = handler(&output);
        handler.admission_probe = Some(Probe(sender));
        let missing = dir.path().join("missing-fixture-executable");
        let mut process = request(vec![native_test_arg(missing.as_os_str())])
            .with_start_gate(signals.external.clone())
            .with_cancellation(signals.token.clone())
            .with_run_deadline(deadline);
        let effect = hoimin_core::EffectId(100 + u64::try_from(id).unwrap());
        process.process.id = effect;
        let task = thread::spawn(move || {
            let _dir = dir;
            let error = runtime.block_on(handler.run(process)).unwrap_err();
            assert_eq!(error.id, effect);
            // The driver joins this thread once the checkpoint channel
            // closes and checks the error against the last point reached.
            (error.failure.code().to_owned(), output.exists())
        });
        let (point, paused) = events.recv_timeout(WAIT).unwrap();
        assert_eq!(point, Point::EntryToken);
        Self {
            events,
            paused: Some(paused),
            task: Some(task),
            cursor: Cursor::Next(point),
        }
    }

    fn advance(&mut self, now: Tick) {
        let Cursor::Next(point) = self.cursor else {
            panic!("repeated decision")
        };
        self.paused
            .take()
            .unwrap()
            .send(Command::Resume(now))
            .unwrap();
        match self.events.recv_timeout(WAIT) {
            Ok((next, paused)) => {
                self.cursor = Cursor::Next(next);
                self.paused = Some(paused);
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                let (code, prepared) = self.task.take().unwrap().join().unwrap();
                let expected = match point {
                    Point::EntryToken | Point::ExternalLock | Point::TokenLock => {
                        "process.cancelled.before_spawn"
                    }
                    Point::EntryClock | Point::FinalClock => "process.deadline.before_spawn",
                    Point::Spawn => "process.spawn",
                    Point::Child(_) => panic!("missing executable unexpectedly spawned"),
                };
                assert_eq!(code, expected);
                assert_eq!(
                    prepared,
                    !matches!(point, Point::EntryToken | Point::EntryClock)
                );
                self.cursor = Cursor::Done(point);
            }
            Err(mpsc::RecvTimeoutError::Timeout) => panic!("stalled at {point:?}"),
        }
    }

    fn inspect(&self, gate: &ProcessStartGate, locked: bool) {
        if self.cursor == Cursor::Next(Point::ExternalLock) {
            let (reply, observation) = mpsc::channel();
            self.paused
                .as_ref()
                .unwrap()
                .send(Command::Inspect(gate.clone(), reply))
                .unwrap();
            assert_eq!(observation.recv_timeout(WAIT).unwrap(), locked);
        }
    }
}

// Separate caller registration from permission to take the mutex.
// A waiting caller can lose the next acquisition to a worker.
struct Caller {
    release: mpsc::Sender<()>,
    task: thread::JoinHandle<()>,
}

impl Caller {
    fn start(signals: &Signals, index: usize) -> Self {
        let (release, wait) = mpsc::channel();
        let (started, ready) = mpsc::channel();
        let gate = signals.external.clone();
        let token = signals.token.clone();
        let task = thread::spawn(move || {
            let busy = if index == 0 {
                held(&gate.state.spawn_gate)
            } else {
                held(&token.state.spawn_gate)
            };
            started.send(busy).unwrap();
            if wait.recv_timeout(WAIT).is_ok() {
                if index == 0 {
                    gate.cancel();
                } else {
                    token.cancel();
                }
            }
        });
        assert_eq!(ready.recv_timeout(WAIT).unwrap(), signals.locks()[index]);
        Self { release, task }
    }

    fn publish(self) {
        self.release.send(()).unwrap();
        self.task.join().unwrap();
    }
}

struct Pair<'a> {
    runtimes: &'a [Arc<Runtime>; 2],
    signals: Signals,
    callers: [Option<Caller>; 2],
    workers: [Worker; 2],
    now: Tick,
    deadline: Tick,
}

fn clock(runtime: &Runtime) -> Tick {
    runtime.handle().block_on(async { Tick::now() })
}

fn advance_to(runtime: &Runtime, at: Tick) {
    runtime.handle().block_on(async {
        if Tick::now() < at {
            tokio::time::advance(at - Tick::now()).await;
        }
        assert_eq!(Tick::now(), at);
    });
}

impl<'a> Pair<'a> {
    fn new(runtimes: &'a [Arc<Runtime>; 2]) -> Self {
        // One paused current-thread runtime per worker lets the other
        // run even when a synchronous checkpoint holds a mutex.
        let now = clock(&runtimes[0]).max(clock(&runtimes[1]));
        let deadline = now + Duration::from_nanos(1);
        let signals = Signals {
            external: ProcessStartGate::new(),
            token: ProcessCancellation::new(),
            callers: Vec::new(),
        };
        let workers = std::array::from_fn(|i| {
            advance_to(&runtimes[i], now);
            Worker::start(&runtimes[i], &signals, deadline, i)
        });
        Self {
            runtimes,
            signals,
            callers: [None, None],
            workers,
            now,
            deadline,
        }
    }

    fn step(&mut self, op: Op) {
        match op {
            Op::Expire => {
                assert!(self.now < self.deadline);
                self.now = self.deadline;
                for runtime in self.runtimes {
                    advance_to(runtime, self.now);
                }
            }
            Op::AskExternal | Op::AskToken => {
                let id = usize::from(op == Op::AskToken);
                assert!(self.callers[id].is_none());
                self.callers[id] = Some(Caller::start(&self.signals, id));
            }
            Op::PublishExternal | Op::PublishToken => {
                let id = usize::from(op == Op::PublishToken);
                assert!(!self.signals.locks()[id]);
                self.callers[id].take().unwrap().publish();
            }
            Op::First | Op::Second => {
                let id = usize::from(op == Op::Second);
                self.workers[id].advance(self.now);
            }
        }
    }

    fn check(&self, node: &Node) {
        assert_eq!(self.workers.each_ref().map(|w| w.cursor), node.workers);
        assert_eq!(self.signals.locks(), [node.owner.is_some(), node.inner]);
        let flags = self.signals.flags();
        for (i, flag) in flags.into_iter().enumerate() {
            assert_eq!(flag, node.signals[i] == Signal::Set);
            assert_eq!(
                self.callers[i].is_some(),
                node.signals[i] == Signal::Waiting
            );
            let owns = matches!(
                self.workers[i].cursor,
                Cursor::Next(Point::TokenLock | Point::FinalClock | Point::Spawn)
            );
            assert_eq!(owns, node.owner == Some(i));
            assert_eq!(clock(&self.runtimes[i]) >= self.deadline, node.expired);
            self.workers[i].inspect(&self.signals.external, node.owner.is_some());
        }
        if node.edges.is_empty() {
            assert!(self.workers.iter().all(|w| w.task.is_none()));
            assert!(self.callers.iter().all(Option::is_none));
        }
    }
}

// Choose a root-to-sink path with the most unseen edges. Every edge
// points forward, so one reverse pass gives the best suffix at each node.
fn path(graph: &[Node], seen: &BTreeSet<(usize, Op)>) -> Vec<(Op, usize)> {
    let mut scores = vec![0; graph.len()];
    let mut choices = vec![None; graph.len()];
    for (index, node) in graph.iter().enumerate().rev() {
        for &(op, target) in &node.edges {
            assert!(index < target);
            let score = scores[target] + usize::from(!seen.contains(&(index, op)));
            if choices[index].is_none() || score > scores[index] {
                scores[index] = score;
                choices[index] = Some((op, target));
            }
        }
    }
    let mut result = Vec::new();
    if scores[0] > 0 {
        let mut index = 0;
        while let Some((op, target)) = choices[index] {
            result.push((op, target));
            index = target;
        }
    }
    result
}

#[test]
fn shared_process_reads_cover_every_lean_edge() {
    let graph: Vec<Node> =
        include_str!("../../../../../formal/HoiminOracle/corpus/shared-admission.jsonl")
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
    assert_eq!(graph.len(), 974);
    assert!(graph.iter().all(|node| node.schema == 1));
    let runtimes = std::array::from_fn(|_| {
        Arc::new(
            tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .start_paused(true)
                .build()
                .unwrap(),
        )
    });
    let mut seen = BTreeSet::new();
    let mut visited = BTreeSet::new();
    let mut steps = 0;
    let mut paths = 0;
    loop {
        let route = path(&graph, &seen);
        if route.is_empty() {
            break;
        }
        paths += 1;
        let mut pair = Pair::new(&runtimes);
        let mut index = 0;
        pair.check(&graph[index]);
        visited.insert(index);
        for (op, target) in route {
            pair.step(op);
            pair.check(&graph[target]);
            seen.insert((index, op));
            visited.insert(target);
            steps += 1;
            index = target;
        }
        assert_eq!(graph[index].edges, [] as [(Op, usize); 0]);
    }
    assert_eq!(visited.len(), graph.len());
    assert_eq!(
        seen.len(),
        graph.iter().map(|n| n.edges.len()).sum::<usize>()
    );
    assert_eq!((seen.len(), paths, steps), (2327, 564, 6308));
}
