//! Stop real reads, blocking writes and joins at the boundaries of
//! the Lean schedule. A single blocking worker gives a deterministic
//! queue and a barrier for a returned task that has not been joined.
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc;
use std::time::Duration;

use tokio::sync::oneshot;

use super::*;

#[derive(Debug, Copy, Clone, PartialEq, Eq, PartialOrd, Ord, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Gate {
    Read,
    Queued,
    Writing,
    Fragment,
    Flushing,
    Returned,
}

#[derive(Debug, Copy, Clone, PartialEq, Eq, PartialOrd, Ord, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Mode {
    Resume,
    Cancel,
    Expire,
    Abandon,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Snapshot {
    reads: usize,
    lines: usize,
    fragment: bool,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Schedule {
    schema: u8,
    input: usize,
    target: usize,
    gate: Gate,
    mode: Mode,
    fail: bool,
    before: Snapshot,
    after: Snapshot,
    result: String,
    recovery: Option<bool>,
}

#[derive(Default, Clone)]
struct Trace {
    reads: Arc<AtomicUsize>,
    wire: Arc<Mutex<Vec<u8>>>,
}

impl Trace {
    fn check(&self, expected: &Snapshot, case: &Case, header: &BaselineFinished) {
        assert_eq!(self.reads.load(Ordering::SeqCst), expected.reads);
        let bytes = self.wire.lock().unwrap();
        let mut records = bytes.split_inclusive(|&b| b == b'\n');
        let lines: Vec<_> = records.by_ref().take(expected.lines).collect();
        assert_eq!(lines.len(), expected.lines);
        for line in &lines {
            assert_eq!(line.last(), Some(&b'\n'));
        }
        check_lines(case, header, lines);
        if expected.fragment {
            assert_eq!(records.next(), Some(b"{".as_slice()));
        }
        assert_eq!(records.next(), None);
    }
}

struct PausedReader<'a> {
    inner: Reader<'a>,
    trace: Trace,
    stop: Option<(usize, oneshot::Sender<()>)>,
    yielded: bool,
}

impl AsyncRead for PausedReader<'_> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if !self.yielded {
            self.yielded = true;
            cx.waker().wake_by_ref();
            return Poll::Pending;
        }
        if let Some((target, _)) = &self.stop
            && *target == self.trace.reads.load(Ordering::SeqCst)
        {
            self.stop.take().unwrap().1.send(()).unwrap();
            cx.waker().wake_by_ref();
            return Poll::Pending;
        }
        self.yielded = false;
        let old = buf.filled().len();
        let result = Pin::new(&mut self.inner).poll_read(cx, buf);
        if buf.filled().len() > old {
            self.trace.reads.fetch_add(1, Ordering::SeqCst);
        }
        result
    }
}

struct Barrier {
    entered: oneshot::Sender<()>,
    release: mpsc::Receiver<()>,
}

impl Barrier {
    fn wait(self) {
        self.entered.send(()).unwrap();
        self.release.recv_timeout(Duration::from_secs(5)).unwrap();
    }
}

struct PausedWriter {
    trace: Trace,
    barrier: Option<Barrier>,
    gate: Gate,
    target: usize,
    line: usize,
    partial: bool,
    fail: bool,
}

impl PausedWriter {
    fn stop(&mut self) -> io::Result<()> {
        if let Some(barrier) = self.barrier.take() {
            barrier.wait();
            if self.fail {
                return Err(io::Error::other("injected diagnostic failure"));
            }
        }
        Ok(())
    }
}

impl Write for PausedWriter {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if self.line == self.target && self.gate == Gate::Fragment && !self.partial {
            self.partial = true;
            self.trace.wire.lock().unwrap().push(bytes[0]);
            return Ok(1);
        }
        if self.line == self.target && matches!(self.gate, Gate::Writing | Gate::Fragment) {
            self.stop()?;
        }
        self.trace.wire.lock().unwrap().extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        if self.line == self.target && matches!(self.gate, Gate::Flushing | Gate::Returned) {
            self.stop()?;
        }
        self.line += 1;
        Ok(())
    }
}

// A marker placed on the sole blocking worker runs after any earlier
// report task. Waiting for it never polls the stream's join handle.
async fn settle_worker() {
    tokio::task::spawn_blocking(|| {}).await.unwrap();
}

async fn wait_for_gate(
    c: &Schedule,
    mut future: Pin<&mut impl Future>,
    ready: oneshot::Receiver<()>,
    signal: &mut Option<mpsc::Sender<()>>,
) {
    if c.gate == Gate::Queued {
        std::future::poll_fn(|cx| {
            assert!(future.as_mut().poll(cx).is_pending());
            Poll::Ready(())
        })
        .await;
    } else {
        tokio::select! {
            biased;
            reached = ready => reached.unwrap(),
            _ = &mut future => panic!("missed gate {c:?}"),
        }
    }
    if c.gate == Gate::Returned {
        signal.take().unwrap().send(()).unwrap();
        settle_worker().await;
    }
}

async fn replay_schedule(c: &Schedule, case: &Case) {
    let retained = case.reads.iter().map(|b| b.len() as u64).sum::<u64>() + case.missing;
    let header = baseline(retained);
    let trace = Trace::default();
    let (entered, mut ready) = oneshot::channel();
    let (release, hold) = mpsc::channel();
    let mut barrier = Some(Barrier {
        entered,
        release: hold,
    });
    let mut signal = (c.gate != Gate::Read).then_some(release);
    if c.gate == Gate::Queued {
        let blocker = barrier.take().unwrap();
        drop(tokio::task::spawn_blocking(move || blocker.wait()));
        (&mut ready).await.unwrap();
    }
    let mut reader = PausedReader {
        inner: Reader {
            chunks: case.reads.iter(),
            remaining: retained,
            log: Arc::default(),
            fail_read: false,
            ended: false,
        },
        trace: trace.clone(),
        stop: (c.gate == Gate::Read).then(|| (c.target, barrier.take().unwrap().entered)),
        yielded: false,
    };
    let writer = PausedWriter {
        trace: trace.clone(),
        barrier,
        gate: c.gate,
        target: c.target,
        line: 0,
        partial: false,
        fail: c.fail,
    };
    let owner = Arc::new(());
    let lease = Arc::downgrade(&owner);
    let mut report = ReportDelivery::new(ReportHandler::new(Vec::new(), writer), owner);
    let mut future = Box::pin(stream_reader(&mut reader, &mut report, &header));
    wait_for_gate(c, future.as_mut(), ready, &mut signal).await;
    trace.check(&c.before, case, &header);
    assert!(lease.upgrade().is_some());
    let result = if c.mode == Mode::Resume {
        if let Some(tx) = signal.take() {
            tx.send(()).unwrap();
        }
        match future.await {
            Ok(()) => "ok",
            Err(ExportError::Write) => "write",
            Err(ExportError::Read(_)) => "read",
        }
    } else {
        drop(future);
        assert_eq!(report.is_quiescent(), c.gate == Gate::Read);
        "cancelled"
    };
    assert_eq!(result, c.result, "{c:?}");
    if c.mode == Mode::Expire {
        report.admission().restrict_to(tokio::time::Instant::now());
    }
    let recovery = if c.mode == Mode::Abandon {
        drop(report);
        assert_eq!(lease.upgrade().is_some(), signal.is_some());
        if let Some(tx) = signal {
            tx.send(()).unwrap();
        }
        settle_worker().await;
        None
    } else {
        let mut flush = Box::pin(report.flush());
        if let Some(tx) = signal {
            std::future::poll_fn(|cx| {
                assert!(flush.as_mut().poll(cx).is_pending());
                Poll::Ready(())
            })
            .await;
            trace.check(&c.before, case, &header);
            assert!(lease.upgrade().is_some());
            tx.send(()).unwrap();
        }
        let ok = flush.await.is_ok();
        assert!(report.is_quiescent());
        assert!(lease.upgrade().is_none());
        Some(ok)
    };
    assert_eq!(recovery, c.recovery, "{c:?}");
    assert!(lease.upgrade().is_none());
    trace.check(&c.after, case, &header);
}

#[test]
fn baseline_cancellation_and_late_delivery_match_lean() {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .max_blocking_threads(1)
        .build()
        .unwrap();
    let inputs: Vec<_> = cases().collect();
    let mut seen = BTreeSet::new();
    for line in
        include_str!("../../../../../formal/HoiminOracle/corpus/baseline-delivery.jsonl").lines()
    {
        let c: Schedule = serde_json::from_str(line).unwrap();
        assert_eq!(c.schema, 1);
        assert!(seen.insert((c.input, c.target, c.gate, c.mode, c.fail)));
        runtime.block_on(async {
            tokio::time::timeout(
                Duration::from_secs(10),
                replay_schedule(&c, &inputs[c.input]),
            )
            .await
            .unwrap_or_else(|_| panic!("schedule stalled: {c:?}"));
        });
    }
    assert_eq!(seen.len(), 728);
}
