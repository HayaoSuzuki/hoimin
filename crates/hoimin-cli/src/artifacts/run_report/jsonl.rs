use std::io::{self, BufRead, Read};
use std::path::Path;

use hoimin_core::{OutputEvent, ReportSequence, RunStarted};

use super::{ReportPayloads, ReportReadError, ReportRunEvent, check_schema, invalid_structure};

const MAX_LINE_BYTES: usize = 16 * 1024 * 1024;
const MAX_DEPTH: u8 = 64;
const MAX_IDENTITIES: usize = 100_000;

pub(super) const PROGRESS_RETAINED_BYTES: usize = 128 * 1024 * 1024;
pub(super) const REVIEW_RETAINED_BYTES: usize = 64 * 1024 * 1024;

fn line_length(current: usize, additional: usize) -> io::Result<usize> {
    current
        .checked_add(additional)
        .filter(|&length| length <= MAX_LINE_BYTES)
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "JSONL line byte limit exceeded"))
}

#[derive(Default)]
struct Nesting {
    depth: u8,
    in_string: bool,
    escaped: bool,
}

impl Nesting {
    fn consume(&mut self, bytes: &[u8]) -> io::Result<()> {
        for &byte in bytes {
            if self.in_string {
                if self.escaped {
                    self.escaped = false;
                } else if byte == b'\\' {
                    self.escaped = true;
                } else if byte == b'"' {
                    self.in_string = false;
                }
                continue;
            }
            match byte {
                b'"' => self.in_string = true,
                b'[' | b'{' => {
                    if self.depth == MAX_DEPTH {
                        return Err(io::Error::new(
                            io::ErrorKind::InvalidData,
                            "JSONL nesting limit exceeded",
                        ));
                    }
                    self.depth += 1;
                }
                b']' | b'}' => self.depth = self.depth.saturating_sub(1),
                _ => {}
            }
        }
        Ok(())
    }
}

/// Expose one physical line as an independent JSON input without retaining its
/// bytes. Very long lines have no additional raw-line allocation; event payload
/// decoding retains at most the current event in addition to finished mutants.
struct LineReader<'a, R> {
    reader: &'a mut R,
    ended: bool,
    length: usize,
    nesting: Nesting,
}

impl<R: BufRead> Read for LineReader<'_, R> {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        if self.ended || output.is_empty() {
            return Ok(0);
        }
        let available = self.reader.fill_buf()?;
        let available = &available[..available.len().min(output.len())];
        let line_end = available.iter().position(|byte| *byte == b'\n');
        let count = line_end.map_or(available.len(), |end| end + 1);
        let payload_len = line_end.unwrap_or(count);
        self.length = line_length(self.length, payload_len)?;
        self.nesting.consume(&available[..payload_len])?;
        output[..count].copy_from_slice(&available[..count]);
        self.ended = line_end.is_some_and(|end| count == end + 1);
        self.reader.consume(count);
        Ok(count)
    }
}

// Skip blank lines and indentation without accumulating whitespace. The event
// parser must still reach the end of its physical line, rejecting trailing JSON.
fn read_event<T: serde::de::DeserializeOwned>(
    path: &Path,
    reader: &mut impl BufRead,
) -> Result<Option<(T, usize)>, ReportReadError> {
    let mut length = 0;
    loop {
        let available = reader
            .fill_buf()
            .map_err(|source| super::read_error(path, source))?;
        if available.is_empty() {
            return Ok(None);
        }
        let whitespace = available
            .iter()
            .take_while(|byte| matches!(byte, b' ' | b'\t' | b'\r'))
            .count();
        let following = available.get(whitespace).copied();
        length =
            line_length(length, whitespace).map_err(|source| super::read_error(path, source))?;
        if following == Some(b'\n') {
            reader.consume(whitespace + 1);
            length = 0;
        } else {
            reader.consume(whitespace);
        }
        if following.is_some_and(|byte| byte != b'\n') {
            break;
        }
    }
    let mut line = LineReader {
        reader,
        ended: false,
        length,
        nesting: Nesting::default(),
    };
    let event = serde_json::from_reader(&mut line).map_err(|source| ReportReadError::Parse {
        path: path.to_path_buf(),
        source,
    })?;
    Ok(Some((event, line.length)))
}

fn retain(path: &Path, remaining: &mut usize, bytes: usize) -> Result<(), ReportReadError> {
    *remaining = remaining
        .checked_sub(bytes)
        .ok_or_else(|| invalid_structure(path, "retained report byte limit exceeded"))?;
    Ok(())
}

pub(super) fn read_payloads<C: serde::de::DeserializeOwned>(
    path: &Path,
    mut reader: impl BufRead,
    mut retained: usize,
) -> Result<ReportPayloads<C>, ReportReadError> {
    let (run, length): (ReportRunEvent<C>, _) = read_event(path, &mut reader)?
        .ok_or_else(|| invalid_structure(path, "JSONL report requires run_started"))?;
    check_schema(path, run.schema_version())?;
    retain(path, &mut retained, length)?;
    let started = run.value();
    // Progress validates the closed config descendants without requiring a full
    // RunConfig. ReportSequence consumes only header identity.
    let header = RunStarted::minimal(
        started.run_id.clone(),
        started.sequence,
        started.resource_control.clone(),
    );
    let mut sequence = ReportSequence::new();
    sequence
        .observe(&OutputEvent::RunStarted(header))
        .map_err(|source| ReportReadError::InvalidResult {
            path: path.to_path_buf(),
            source,
        })?;
    let mut baseline = None;
    let mut mutants = Vec::new();
    let mut summary = None;
    let mut saw_mutant = false;
    let mut identities = 0;
    while let Some((event, length)) = read_event::<OutputEvent>(path, &mut reader)? {
        check_schema(path, event.schema_version())?;
        sequence
            .validate(&event)
            .map_err(|source| ReportReadError::InvalidResult {
                path: path.to_path_buf(),
                source,
            })?;
        if matches!(event, OutputEvent::MutantStarted(_)) {
            if identities == MAX_IDENTITIES {
                return Err(invalid_structure(
                    path,
                    "report candidate identity limit exceeded",
                ));
            }
            identities += 1;
        }
        if !matches!(event, OutputEvent::Diagnostic(_)) {
            retain(path, &mut retained, length)?;
        }
        sequence
            .observe(&event)
            .map_err(|source| ReportReadError::InvalidResult {
                path: path.to_path_buf(),
                source,
            })?;
        match event {
            OutputEvent::BaselineFinished(value) => {
                if baseline.is_some() || saw_mutant {
                    return Err(invalid_structure(
                        path,
                        "baseline must occur once before mutant events",
                    ));
                }
                baseline = Some(value);
            }
            OutputEvent::MutantStarted(_) => {
                if baseline.is_none() {
                    return Err(invalid_structure(
                        path,
                        "mutant events require a preceding baseline",
                    ));
                }
                saw_mutant = true;
            }
            OutputEvent::MutantFinished(value) => mutants.push(value),
            OutputEvent::RunFinished(value) => summary = Some(value),
            OutputEvent::Diagnostic(_) => {}
            OutputEvent::RunStarted(_) => {
                unreachable!("ReportSequence rejects duplicate run starts")
            }
        }
    }
    let summary =
        summary.ok_or_else(|| invalid_structure(path, "JSONL report requires run_finished"))?;
    Ok(ReportPayloads {
        run,
        baseline,
        mutants,
        summary,
    })
}
