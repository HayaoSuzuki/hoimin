//! Replay the Lean transfer sequence against the production reversal loop.
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::pin::Pin;
use std::task::{Context, Poll, Waker, ready};

use serde::Deserialize;
use tokio::io::{AsyncRead, AsyncSeek, AsyncWrite, ReadBuf};

use super::{finalize_truncated, reorder_truncated};

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
    block: usize,
    file: Vec<u8>,
    position: u64,
    marker: Vec<u8>,
    actions: Vec<Transfer>,
    expected: Vec<u8>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Transfer {
    writing: bool,
    offset: u64,
    bytes: Vec<u8>,
    prefixes: Vec<Vec<u8>>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Point {
    Seek(usize),
    Transfer(usize, usize),
    Flush,
    Success,
}

// All operations run synchronously on a real temporary file until the
// selected boundary. A single poll therefore reaches exactly that cut.
struct Probe<'a> {
    file: &'a mut File,
    actions: &'a [Transfer],
    point: Point,
    seeking: bool,
    stop: Point,
    suspend: bool,
    stopped: bool,
}

const FAILURE: &str = "interrupted spool reversal";

impl Probe<'_> {
    fn checkpoint(&mut self) -> Poll<io::Result<()>> {
        if self.point != self.stop {
            return Poll::Ready(Ok(()));
        }
        assert!(!self.stopped);
        self.stopped = true;
        if self.suspend {
            Poll::Pending
        } else {
            Poll::Ready(Err(io::Error::other(FAILURE)))
        }
    }

    fn transfer(&mut self, writing: bool, bytes: &mut [u8]) -> io::Result<usize> {
        let Point::Transfer(index, n) = self.point else {
            panic!("unexpected transfer at {:?}", self.point);
        };
        let action = &self.actions[index];
        assert_eq!(writing, action.writing);
        assert_eq!(bytes.len(), action.bytes.len() - n);
        assert_eq!(self.file.stream_position()?, action.offset + n as u64);
        let end = match self.stop {
            Point::Transfer(i, k) if i == index => k,
            _ => action.bytes.len(),
        };
        let count = end - n;
        assert!(count > 0);
        if writing {
            assert_eq!(bytes, &action.bytes[n..]);
            self.file.write_all(&bytes[..count])?;
        } else {
            self.file.read_exact(&mut bytes[..count])?;
            assert_eq!(&bytes[..count], &action.bytes[n..end]);
        }
        self.point = if end < action.bytes.len() {
            Point::Transfer(index, end)
        } else if index + 1 == self.actions.len() {
            Point::Flush
        } else {
            Point::Seek(index + 1)
        };
        Ok(count)
    }
}

impl AsyncSeek for Probe<'_> {
    fn start_seek(mut self: Pin<&mut Self>, position: SeekFrom) -> io::Result<()> {
        let Point::Seek(i) = self.point else {
            panic!("unexpected seek at {:?}", self.point);
        };
        assert_eq!(position, SeekFrom::Start(self.actions[i].offset));
        assert!(!self.seeking);
        self.seeking = true;
        Ok(())
    }

    fn poll_complete(mut self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<u64>> {
        if !self.seeking {
            return Poll::Ready(self.file.stream_position());
        }
        ready!(self.checkpoint())?;
        let Point::Seek(i) = self.point else {
            unreachable!()
        };
        let offset = self.actions[i].offset;
        self.point = Point::Transfer(i, 0);
        self.seeking = false;
        Poll::Ready(self.file.seek(SeekFrom::Start(offset)))
    }
}

impl AsyncRead for Probe<'_> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        _: &mut Context<'_>,
        output: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        ready!(self.checkpoint())?;
        let count = self.transfer(false, output.initialize_unfilled_to(output.remaining()))?;
        output.advance(count);
        Poll::Ready(Ok(()))
    }
}

impl AsyncWrite for Probe<'_> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        _: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        ready!(self.checkpoint())?;
        Poll::Ready(self.transfer(true, &mut bytes.to_vec()))
    }

    fn poll_flush(mut self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        assert_eq!(self.point, Point::Flush);
        ready!(self.checkpoint())?;
        self.point = Point::Success;
        Poll::Ready(self.file.flush())
    }

    fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        panic!("unexpected shutdown")
    }
}

fn replay(file: &mut File, case: &Case, stop: Point, suspend: bool, expected: &[u8]) {
    file.rewind().unwrap();
    file.write_all(&case.file).unwrap();
    let mut probe = Probe {
        file,
        actions: &case.actions,
        point: if case.actions.is_empty() {
            Point::Flush
        } else {
            Point::Seek(0)
        },
        seeking: false,
        stop,
        suspend,
        stopped: false,
    };
    let result = {
        let mut operation = std::pin::pin!(reorder_truncated(
            &mut probe,
            case.file.len() as u64,
            case.position,
            &case.marker,
            case.block
        ));
        operation
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
    };
    assert_eq!(probe.point, stop);
    assert_eq!(probe.stopped, stop != Point::Success);
    match result {
        Poll::Pending => assert!(suspend),
        Poll::Ready(Err(e)) => {
            assert!(!suspend);
            assert_eq!(e.to_string(), FAILURE);
        }
        Poll::Ready(Ok(())) => assert_eq!(stop, Point::Success),
    }
    assert_eq!(expected.len(), case.file.len());
    file.rewind().unwrap();
    let mut actual = Vec::new();
    file.read_to_end(&mut actual).unwrap();
    assert_eq!(actual, expected, "{stop:?} {case:?}");
}

fn cases() -> impl Iterator<Item = Case> {
    include_str!("../../../../formal/HoiminOracle/corpus/process-spool-reversal.jsonl")
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
}

#[test]
fn reversal_prefixes_match_lean() {
    let mut inputs = std::collections::BTreeSet::new();
    let (mut seeks, mut reads, mut writes) = (0, 0, 0);
    for case in cases() {
        assert_eq!(case.schema, 1);
        assert!(case.block > 0 && case.block <= super::PIPE_CHUNK_BYTES);
        assert!(inputs.insert((case.block, case.file.len(), case.position)));
        let mut file = tempfile::tempfile().unwrap();
        replay(&mut file, &case, Point::Success, false, &case.expected);
        for (i, action) in case.actions.iter().enumerate() {
            assert_eq!(action.prefixes.len(), action.bytes.len());
            seeks += 1;
            if action.writing {
                writes += action.bytes.len();
            } else {
                reads += action.bytes.len();
            }
            for suspend in [false, true] {
                replay(
                    &mut file,
                    &case,
                    Point::Seek(i),
                    suspend,
                    &action.prefixes[0],
                );
                for (n, expected) in action.prefixes.iter().enumerate() {
                    replay(&mut file, &case, Point::Transfer(i, n), suspend, expected);
                }
            }
        }
        for suspend in [false, true] {
            replay(&mut file, &case, Point::Flush, suspend, &case.expected);
        }
    }
    assert_eq!((inputs.len(), seeks, reads, writes), (86, 952, 626, 830));
}

#[tokio::test]
async fn tokio_finalizer_checks_length_before_reordering() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("ring");
    for case in cases() {
        let capacity = case.file.len() as u64;
        for len in [capacity, capacity - 1, capacity + 1] {
            let mut initial = case.file.clone();
            initial.resize(usize::try_from(len).unwrap(), 252);
            std::fs::write(&path, &initial).unwrap();
            let mut file = tokio::fs::OpenOptions::new()
                .read(true)
                .write(true)
                .open(&path)
                .await
                .unwrap();
            let result = finalize_truncated(&mut file, capacity, case.position, &case.marker).await;
            if len == capacity {
                result.unwrap();
                assert_eq!(std::fs::read(&path).unwrap(), case.expected);
            } else {
                assert_eq!(result.unwrap_err().kind(), io::ErrorKind::InvalidData);
                assert_eq!(std::fs::read(&path).unwrap(), initial);
            }
        }
    }
}
