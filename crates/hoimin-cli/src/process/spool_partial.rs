//! Exercise real reservation and ring writes at each modeled I/O boundary.
use std::io::{self, SeekFrom};
use std::pin::Pin;
use std::sync::{Arc, mpsc};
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
    initial_offset: u64,
    position: u64,
    cuts: Vec<Expected>,
    detached: Option<Expected>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Point {
    Write(usize),
    Flush,
    Success,
    Detached,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Expected {
    point: Point,
    offset: u64,
    seeks: Vec<u64>,
    file: Vec<u8>,
    next: Option<u64>,
    retained: u64,
    pending: u64,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Mode {
    Run,
    Suspend,
    DropQueued,
    DropReleased,
}

struct Gate {
    entered: oneshot::Sender<()>,
    release: mpsc::Receiver<()>,
}

struct InterruptedFile {
    file: File,
    point: Point,
    written: usize,
    seeks: Vec<u64>,
    pause: Option<oneshot::Sender<()>>,
    gate: Option<Gate>,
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
        ready!(Pin::new(&mut self.file).poll_flush(cx))?;
        if let Some(gate) = self.gate.take() {
            // Queue a barrier on the only blocking thread just before
            // write_ring submits claim.complete() in this same poll.
            tokio::task::spawn_blocking(move || {
                gate.entered.send(()).unwrap();
                gate.release.recv_timeout(Duration::from_secs(5)).unwrap();
            });
        }
        Poll::Ready(Ok(()))
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.file).poll_shutdown(cx)
    }
}

impl AsyncSeek for InterruptedFile {
    fn start_seek(mut self: Pin<&mut Self>, pos: SeekFrom) -> io::Result<()> {
        let SeekFrom::Start(offset) = pos else {
            panic!("expected absolute ring seek, got {pos:?}");
        };
        self.seeks.push(offset);
        Pin::new(&mut self.file).start_seek(pos)
    }

    fn poll_complete(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<u64>> {
        Pin::new(&mut self.file).poll_complete(cx)
    }
}

// The destination was cloned from the spool and shares its OS file offset.
fn descriptor_offset(admission: &SpoolAdmission) -> u64 {
    std::io::Seek::stream_position(&mut admission.destination.as_ref()).unwrap()
}

async fn prepare(
    case: &Case,
    limit: u64,
) -> (
    tempfile::TempDir,
    SpoolAdmission,
    File,
    crate::workspace::FilesystemKey,
) {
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
    assert_eq!(descriptor_offset(&admission), case.initial_offset);
    assert_eq!(std::fs::read(&path).unwrap(), case.initial_file);
    assert_eq!(
        admission.retained,
        u64::try_from(case.initial_file.len()).unwrap()
    );
    check_charges(root, &budget, key, limit, admission.retained, 0);

    (directory, admission, file, key)
}

async fn replay(case: &Case, expected: &Expected, mode: Mode) {
    // Allow the second probe even for a full file plus a full pending ring.
    let limit = case.capacity * 2 + 3;
    let (directory, mut admission, file, key) = prepare(case, limit).await;
    let root = Utf8Path::from_path(directory.path()).unwrap();
    let path = root.join("spool");
    let budget = Arc::clone(&admission.budget);
    let (tx, rx) = oneshot::channel();
    let (release, wait) = mpsc::channel();
    let detached = matches!(mode, Mode::DropQueued | Mode::DropReleased);
    let (pause, gate) = if detached {
        (
            None,
            Some(Gate {
                entered: tx,
                release: wait,
            }),
        )
    } else {
        ((mode == Mode::Suspend).then_some(tx), None)
    };
    let mut sink = InterruptedFile {
        file,
        point: if detached {
            Point::Detached
        } else {
            expected.point
        },
        written: 0,
        seeks: Vec::new(),
        pause,
        gate,
    };
    let check = |expected: &Expected| {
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
        Box::pin(admission.write_ring(&mut sink, case.capacity, case.position, &case.data));
    if mode == Mode::Run {
        let result = operation.await;
        if expected.point == Point::Success {
            assert_eq!(Some(result.unwrap()), expected.next);
        } else {
            assert_eq!(result.unwrap_err().to_string(), FAILURE);
        }
    } else {
        tokio::select! {
            biased;
            signal = rx => signal.unwrap(),
            result = &mut operation => panic!("expected suspension at {expected:?}, got {result:?}"),
        }
        check(expected);
        if mode == Mode::DropReleased {
            release.send(()).unwrap();
            // The single worker must finish the claim before this fence.
            // Keep the future alive without polling its ready join handle.
            tokio::task::spawn_blocking(|| ()).await.unwrap();
            check(case.detached.as_ref().unwrap());
            drop(operation);
        } else {
            drop(operation);
            if mode == Mode::DropQueued {
                check(expected);
                release.send(()).unwrap();
                tokio::task::spawn_blocking(|| ()).await.unwrap();
            }
        }
    }
    sink.file.flush().await.unwrap();
    let final_state = if detached {
        case.detached.as_ref().unwrap()
    } else {
        expected
    };
    check(final_state);
    assert_eq!(sink.seeks, final_state.seeks, "{case:?} {mode:?}");
    assert_eq!(
        descriptor_offset(&admission),
        final_state.offset,
        "{case:?} {mode:?}"
    );
    assert_eq!(admission.retained, final_state.retained);
    assert!(!admission.cancellation.is_cancelled());
    let count = match expected.point {
        Point::Write(n) => n,
        _ => case.data.len().min(usize::try_from(case.capacity).unwrap()),
    };
    assert_eq!(sink.written, count);
}

#[test]
fn interrupted_ring_writes_match_lean() {
    tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .max_blocking_threads(1)
        .build()
        .unwrap()
        .block_on(replay_all());
}

async fn replay_all() {
    let corpus = include_str!("../../../../formal/HoiminOracle/corpus/process-spool-partial.jsonl");
    let mut inputs = std::collections::BTreeSet::new();
    let mut counts = [0; 4];
    for line in corpus.lines() {
        let case: Case = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 3);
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
        assert_eq!(case.detached.is_some(), flush.is_some());
        if let Some(released) = &case.detached {
            assert_eq!(released.point, Point::Detached);
            assert!(released.next.is_none());
        }
        for expected in &case.cuts {
            use Mode::{DropQueued, DropReleased, Run, Suspend};
            let modes: &[Mode] = match expected.point {
                Point::Write(_) => {
                    counts[0] += 1;
                    &[Run, Suspend]
                }
                Point::Flush => {
                    counts[1] += 1;
                    &[Run, Suspend, DropQueued, DropReleased]
                }
                Point::Success => {
                    counts[2] += 1;
                    &[Run]
                }
                Point::Detached => panic!("detached observation requires a flush"),
            };
            assert_eq!(expected.next.is_some(), expected.point == Point::Success);
            for &mode in modes {
                counts[3] += 1;
                tokio::time::timeout(Duration::from_secs(5), replay(&case, expected, mode))
                    .await
                    .unwrap_or_else(|_| panic!("stalled at {case:?} {expected:?} {mode:?}"));
            }
        }
    }
    assert_eq!(inputs.len(), 88);
    assert_eq!(counts, [206, 38, 88, 652]);
}
