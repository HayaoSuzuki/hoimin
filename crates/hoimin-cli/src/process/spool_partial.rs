//! Exercise real reservation and ring writes at each modeled I/O boundary.
use std::io::{self, SeekFrom};
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll, ready};
use std::time::Duration;

use camino::Utf8Path;
use serde::Deserialize;
use tokio::fs::File;
use tokio::io::{AsyncSeek, AsyncWrite, AsyncWriteExt};
use tokio::sync::oneshot;

use super::spool_oracle::check_charges;
use super::{ProcessCancellation, SpoolAdmission};
use crate::workspace::{DiskMeter, DiskWriteBudget, RootCapability, SystemAvailableSpace};

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
    capacity: u64,
    before: Vec<Vec<u8>>,
    data: Vec<u8>,
    initial_file: Vec<u8>,
    position: u64,
    cuts: Vec<Expected>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Point {
    Write(usize),
    Flush,
    Success,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Expected {
    point: Point,
    file: Vec<u8>,
    next: Option<u64>,
    retained: u64,
    pending: u64,
}

struct InterruptedFile {
    file: File,
    point: Point,
    written: usize,
    pause: Option<oneshot::Sender<()>>,
}

const FAILURE: &str = "injected partial spool write failure";

impl InterruptedFile {
    // Drain Tokio's previously accepted bytes before exposing the cut.
    // For a suspended operation the test drops the pending future.
    fn stop<T>(&mut self, cx: &mut Context<'_>) -> Poll<io::Result<T>> {
        ready!(Pin::new(&mut self.file).poll_flush(cx))?;
        if let Some(signal) = self.pause.take() {
            signal.send(()).unwrap();
            Poll::Pending
        } else {
            Poll::Ready(Err(io::Error::other(FAILURE)))
        }
    }
}

impl AsyncWrite for InterruptedFile {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        let bytes = if let Point::Write(limit) = self.point {
            if self.written == limit {
                return self.stop(cx);
            }
            &bytes[..bytes.len().min(limit - self.written)]
        } else {
            bytes
        };
        let count = ready!(Pin::new(&mut self.file).poll_write(cx, bytes))?;
        self.written += count;
        Poll::Ready(Ok(count))
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        if self.point == Point::Flush {
            return self.stop(cx);
        }
        Pin::new(&mut self.file).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.file).poll_shutdown(cx)
    }
}

impl AsyncSeek for InterruptedFile {
    fn start_seek(mut self: Pin<&mut Self>, pos: SeekFrom) -> io::Result<()> {
        Pin::new(&mut self.file).start_seek(pos)
    }

    fn poll_complete(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<u64>> {
        Pin::new(&mut self.file).poll_complete(cx)
    }
}

async fn replay(case: &Case, expected: &Expected, suspend: bool) {
    let directory = tempfile::tempdir().unwrap();
    let root = Utf8Path::from_path(directory.path()).unwrap();
    let path = root.join("spool");
    let mut file = File::create(&path).await.unwrap();
    let destination = file.try_clone().await.unwrap().into_std().await;
    let meter = DiskMeter::new(
        vec![RootCapability::open(root).unwrap()],
        SystemAvailableSpace,
    );
    let reading = meter.measure().unwrap();
    let (&key, _) = reading.available_by_filesystem.first_key_value().unwrap();
    // The second refusal probe must fit even with a full visible file
    // and an entire ring still charged as pending.
    let limit = case.capacity * 2 + 3;
    let budget = Arc::new(DiskWriteBudget::new(
        hoimin_core::DiskPolicy {
            max_owned_bytes: limit.try_into().unwrap(),
            min_free_bytes: 1_u64.try_into().unwrap(),
        },
        Some(0),
        meter,
    ));
    let mut admission = SpoolAdmission {
        budget: Arc::clone(&budget),
        cancellation: ProcessCancellation::new(),
        failure: None,
        path: Arc::new(path.clone()),
        destination: Arc::new(destination),
        retained: 0,
    };
    let mut position = 0;
    for chunk in &case.before {
        position = admission
            .write_ring(&mut file, case.capacity, position, chunk)
            .await
            .unwrap();
    }
    file.flush().await.unwrap();
    assert_eq!(position, case.position);
    assert_eq!(std::fs::read(&path).unwrap(), case.initial_file);
    assert_eq!(
        admission.retained,
        u64::try_from(case.initial_file.len()).unwrap()
    );
    check_charges(root, &budget, key, limit, admission.retained, 0);

    let (tx, rx) = oneshot::channel();
    let mut sink = InterruptedFile {
        file,
        point: expected.point,
        written: 0,
        pause: suspend.then_some(tx),
    };
    let check = || {
        assert_eq!(
            std::fs::read(&path).unwrap(),
            expected.file,
            "{case:?} {expected:?}"
        );
        check_charges(
            root,
            &budget,
            key,
            limit,
            u64::try_from(expected.file.len()).unwrap(),
            expected.pending,
        );
    };
    let mut operation =
        Box::pin(admission.write_ring(&mut sink, case.capacity, position, &case.data));
    if suspend {
        tokio::select! {
            biased;
            signal = rx => signal.unwrap(),
            result = &mut operation => panic!("expected suspension at {expected:?}, got {result:?}"),
        }
        check();
        drop(operation);
    } else {
        let result = operation.await;
        if expected.point == Point::Success {
            assert_eq!(Some(result.unwrap()), expected.next);
        } else {
            assert_eq!(result.unwrap_err().to_string(), FAILURE);
        }
    }
    sink.file.flush().await.unwrap();
    check();
    assert_eq!(admission.retained, expected.retained);
    assert!(!admission.cancellation.is_cancelled());
    let count = match expected.point {
        Point::Write(n) => n,
        _ => case.data.len().min(usize::try_from(case.capacity).unwrap()),
    };
    assert_eq!(sink.written, count);
}

#[tokio::test]
async fn interrupted_ring_writes_match_lean() {
    let corpus = include_str!("../../../../formal/HoiminOracle/corpus/process-spool-partial.jsonl");
    let mut inputs = std::collections::BTreeSet::new();
    let mut counts = [0; 3];
    for line in corpus.lines() {
        let case: Case = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 1);
        assert!(inputs.insert((case.capacity, case.before.concat().len(), case.data.len())));
        let capacity = usize::try_from(case.capacity).unwrap();
        let writes = (0..capacity.min(case.data.len())).map(Point::Write);
        let flush =
            (case.initial_file.len() < capacity && !case.data.is_empty()).then_some(Point::Flush);
        assert!(
            case.cuts
                .iter()
                .map(|cut| cut.point)
                .eq(writes.chain(flush).chain([Point::Success]))
        );
        for expected in &case.cuts {
            match expected.point {
                Point::Write(_) => counts[0] += 1,
                Point::Flush => counts[1] += 1,
                Point::Success => counts[2] += 1,
            }
            assert_eq!(expected.next.is_some(), expected.point == Point::Success);
            for suspend in [false, true] {
                if suspend && expected.point == Point::Success {
                    continue;
                }
                tokio::time::timeout(Duration::from_secs(5), replay(&case, expected, suspend))
                    .await
                    .unwrap_or_else(|_| panic!("stalled at {case:?} {expected:?}"));
            }
        }
    }
    assert_eq!(inputs.len(), 88);
    assert_eq!(counts, [206, 38, 88]);
}
