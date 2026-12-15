//! Compare streaming decode, raw offsets and delivered JSONL with the Lean transcript.
use std::collections::BTreeSet;
use std::io::{self, Write};
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};

use hoimin_core::{BaselineFinished, OutputSpoolRef, ProcessTermination, ResourceMode};
use serde::Deserialize;
use tokio::io::{AsyncRead, ReadBuf};

use super::{
    CHUNK_BYTES, ExportError, ReportDelivery, decode_prefix, stream_reader, terminal_text,
};
use crate::report::ReportHandler;

mod delivery;
mod utf8;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
    reads: Vec<Vec<u8>>,
    missing: u64,
    pending: Vec<u8>,
    events: Vec<Event>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Event {
    offset: usize,
    consumed: usize,
    decoded: Vec<u32>,
    rendered: Vec<u32>,
}

fn cases() -> impl Iterator<Item = Case> {
    include_str!("../../../../formal/HoiminOracle/corpus/baseline-output.jsonl")
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
}

fn string(values: &[u32]) -> String {
    values.iter().map(|&v| char::from_u32(v).unwrap()).collect()
}

#[test]
fn decoder_matches_each_lean_event_and_every_two_part_split() {
    let mut inputs = BTreeSet::new();
    let mut events = 0;
    let mut splits = 0;
    let mut unfinished = 0;
    for case in cases() {
        assert_eq!(case.schema, 1);
        assert!(inputs.insert((case.reads.clone(), case.missing)));
        let bytes = case.reads.concat();
        let mut offset = 0;
        let mut pending = Vec::new();
        let mut expected = case.events.iter();
        let mut decoded = String::new();
        for (i, read) in case.reads.iter().enumerate() {
            assert!(!read.is_empty() && read.len() <= CHUNK_BYTES);
            pending.extend_from_slice(read);
            let eof = i + 1 == case.reads.len() && case.missing == 0;
            let (text, consumed) = decode_prefix(&pending, eof);
            if consumed > 0 {
                let event = expected.next().unwrap();
                assert_eq!(event.offset, offset);
                assert_eq!(event.consumed, consumed);
                assert_eq!(text, string(&event.decoded), "{case:?}");
                assert_eq!(terminal_text(&text), string(&event.rendered), "{case:?}");
                events += 1;
            } else {
                assert_eq!(text, "");
            }
            decoded.push_str(&text);
            offset += consumed;
            pending.drain(..consumed);
            assert!(pending.len() <= 3);
        }
        assert!(expected.next().is_none());
        assert_eq!(pending, case.pending);
        assert_eq!(pending, bytes[offset..]);
        if case.missing == 0 {
            assert_eq!(pending, Vec::<u8>::new());
            assert_eq!(decoded, String::from_utf8_lossy(&bytes));
            for cut in 0..=bytes.len() {
                let (mut first, used) = decode_prefix(&bytes[..cut], false);
                assert!(cut - used <= 3);
                let (last, rest) = decode_prefix(&bytes[used..], true);
                first.push_str(&last);
                assert_eq!(first, decoded, "split {cut} of {bytes:?}");
                assert_eq!(used + rest, bytes.len());
                splits += 1;
            }
        } else if !pending.is_empty() {
            unfinished += 1;
        }
    }
    assert_eq!(
        (inputs.len(), events, splits, unfinished),
        (548, 994, 12345, 13)
    );
}

#[test]
fn every_unicode_scalar_round_trips_and_only_flushes_incomplete_bytes_at_eof() {
    let mut buffer = [0; 4];
    for scalar in char::MIN..=char::MAX {
        let encoded: &str = scalar.encode_utf8(&mut buffer);
        let bytes = encoded.as_bytes();
        let (decoded, used) = decode_prefix(bytes, false);
        assert_eq!(decoded, encoded);
        assert_eq!(used, bytes.len());
        for cut in 1..bytes.len() {
            let (pending, used) = decode_prefix(&bytes[..cut], false);
            assert_eq!(pending, "");
            assert_eq!(used, 0);
            let (flushed, used) = decode_prefix(&bytes[..cut], true);
            assert_eq!(flushed, "\u{fffd}");
            assert_eq!(used, cut);
        }
    }
}

#[derive(Default)]
struct Log {
    lines: Vec<Vec<u8>>,
    partial: Vec<u8>,
    rejected: bool,
}

struct Writer {
    log: Arc<Mutex<Log>>,
    fail_before: Option<usize>,
}

impl Write for Writer {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let mut log = self.log.lock().unwrap();
        assert!(!log.rejected, "retried a failed diagnostic");
        if self.fail_before == Some(log.lines.len()) {
            log.rejected = true;
            return Err(io::Error::other("diagnostic write failed"));
        }
        log.partial.extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        let mut log = self.log.lock().unwrap();
        let line = std::mem::take(&mut log.partial);
        if !line.is_empty() {
            assert_eq!(line.last(), Some(&b'\n'));
            log.lines.push(line);
        }
        Ok(())
    }
}

struct Reader<'a> {
    chunks: std::slice::Iter<'a, Vec<u8>>,
    remaining: u64,
    log: Arc<Mutex<Log>>,
    fail_read: bool,
    ended: bool,
}

impl AsyncRead for Reader<'_> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        _: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        assert!(!self.ended && !self.log.lock().unwrap().rejected);
        assert!(self.remaining > 0);
        assert_eq!(
            buf.remaining() as u64,
            self.remaining.min(CHUNK_BYTES as u64)
        );
        if let Some(bytes) = self.chunks.next() {
            buf.initialize_unfilled_to(bytes.len())
                .copy_from_slice(bytes);
            buf.advance(bytes.len());
            self.remaining -= bytes.len() as u64;
        } else {
            self.ended = true;
            if self.fail_read {
                return Poll::Ready(Err(io::Error::other("scripted read failure")));
            }
        }
        Poll::Ready(Ok(()))
    }
}

fn baseline(retained: u64) -> BaselineFinished {
    BaselineFinished {
        schema_version: hoimin_core::REPORT_SCHEMA_VERSION,
        sequence: 1,
        run_id: "baseline-oracle".into(),
        termination: ProcessTermination::Exit(1),
        elapsed_ms: 1,
        resource_mode: ResourceMode::BestEffort,
        output: OutputSpoolRef {
            token: "00000000-0000-0000-0000-000000000001".into(),
            retained,
            observed: retained,
        },
    }
}

async fn replay(case: &Case, fail_before: Option<usize>, fail_read: bool) {
    let retained = case.reads.iter().map(|b| b.len() as u64).sum::<u64>() + case.missing;
    let baseline = baseline(retained);
    let log = Arc::new(Mutex::new(Log::default()));
    let writer = Writer {
        log: log.clone(),
        fail_before,
    };
    let mut report = ReportDelivery::new(ReportHandler::new(Vec::new(), writer), Arc::new(()));
    let mut reader = Reader {
        chunks: case.reads.iter(),
        remaining: retained,
        log: log.clone(),
        fail_read,
        ended: false,
    };
    let result = stream_reader(&mut reader, &mut report, &baseline).await;
    if fail_before.is_some() {
        assert!(matches!(result, Err(ExportError::Write)));
    } else {
        assert_eq!(reader.remaining, case.missing);
        assert_eq!(reader.ended, case.missing != 0);
        if case.missing == 0 {
            assert!(result.is_ok());
        } else {
            let Err(ExportError::Read(message)) = result else {
                panic!("expected a read error")
            };
            if fail_read {
                assert_eq!(message, "scripted read failure");
            } else {
                assert_eq!(
                    message,
                    format!(
                        "baseline spool ended with {} retained bytes missing",
                        case.missing
                    )
                );
            }
        }
    }
    assert!(report.is_quiescent());
    let log = log.lock().unwrap();
    assert_eq!(log.rejected, fail_before.is_some());
    assert_eq!(log.partial, Vec::<u8>::new());
    assert_eq!(
        log.lines.len(),
        fail_before.unwrap_or(case.events.len() + 1)
    );
    check_lines(case, &baseline, log.lines.iter().map(Vec::as_slice));
}

fn check_lines<'a>(
    case: &Case,
    baseline: &BaselineFinished,
    lines: impl IntoIterator<Item = &'a [u8]>,
) {
    let retained = baseline.output.retained;
    for (i, line) in lines.into_iter().enumerate() {
        let item: serde_json::Value = serde_json::from_slice(line).unwrap();
        assert_eq!(item["kind"], "diagnostic");
        assert_eq!(item["code"], "baseline.output");
        assert_eq!(item["run_id"], baseline.run_id);
        assert_eq!(item["level"], "warning");
        let token = &baseline.output.token;
        let message = if i == 0 {
            let truncated = if retained == u64::MAX {
                "unknown"
            } else {
                "false"
            };
            format!(
                "captured baseline stdout/stderr token={token} retained={retained} observed={retained} truncated={truncated} encoding=utf-8-lossy"
            )
        } else {
            let expected = &case.events[i - 1];
            format!(
                "baseline token={token} offset={}:\n{}",
                expected.offset,
                string(&expected.rendered)
            )
        };
        assert_eq!(item["message"], message);
    }
}

#[tokio::test]
async fn scheduled_reads_and_delivery_failures_match_lean() {
    let mut failed_writes = 0;
    let mut failed_reads = 0;
    for mut case in cases() {
        replay(&case, None, false).await;
        if case.missing == 0 {
            for index in 0..=case.events.len() {
                replay(&case, Some(index), false).await;
                failed_writes += 1;
            }
        } else {
            replay(&case, None, true).await;
            failed_reads += 1;

            // Same short file, maximum declaration. The decoder must still
            // hold the suffix and request at most one chunk per read.
            case.missing = u64::MAX - case.reads.iter().map(|b| b.len() as u64).sum::<u64>();
            replay(&case, None, false).await;
            replay(&case, None, true).await;
            failed_reads += 1;
        }
    }
    assert_eq!((failed_writes, failed_reads), (1075, 340));
}
