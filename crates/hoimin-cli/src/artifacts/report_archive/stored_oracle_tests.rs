use super::{StoredReader, WorkLimit};
use crate::artifacts::run_report::FingerprintReader;
use crate::finite_file::{SnapshotReader, is_snapshot_length_change};
use std::{
    cell::Cell,
    io::{self, ErrorKind, Read},
};

#[derive(serde::Deserialize)]
struct Fixture {
    schema: u32,
    mode: String,
    id: String,
    length: u64,
    credit: Option<u64>,
    calls: Vec<Call>,
    expected: Vec<Expected>,
}

#[derive(serde::Deserialize)]
struct Call {
    capacity: usize,
    reply: Reply,
}

#[derive(Clone, Copy, serde::Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum Reply {
    Available { bytes: usize },
    Interrupted,
    IoError,
}

#[derive(serde::Deserialize)]
struct Expected {
    requested: Option<usize>,
    consumed: usize,
    hashed: usize,
    forwarded: usize,
    outcome: Outcome,
    credit: Option<u64>,
}

#[derive(Debug, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum Outcome {
    EmptyRequest,
    Data,
    Eof,
    Grew,
    Shrank,
    Interrupted,
    IoError,
    StoredLimit,
}

struct ScriptedFile<'a> {
    reply: &'a Cell<Reply>,
    requested: &'a Cell<Option<usize>>,
    consumed: &'a Cell<usize>,
}

impl Read for ScriptedFile<'_> {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        assert_eq!(self.requested.replace(Some(output.len())), None);
        let count = match self.reply.get() {
            Reply::Available { bytes } => output.len().min(bytes),
            Reply::Interrupted => return Err(ErrorKind::Interrupted.into()),
            Reply::IoError => return Err(ErrorKind::UnexpectedEof.into()),
        };
        output[..count].fill(b'x');
        self.consumed.set(count);
        Ok(count)
    }
}

fn normalize_error(error: &io::Error) -> Outcome {
    if is_snapshot_length_change(error) {
        return match error.kind() {
            ErrorKind::InvalidData => Outcome::Grew,
            ErrorKind::UnexpectedEof => Outcome::Shrank,
            kind => panic!("unexpected descriptor-change error kind: {kind:?}"),
        };
    }
    let limit = error
        .get_ref()
        .and_then(|source| source.downcast_ref::<WorkLimit>());
    if matches!(limit, Some(WorkLimit("stored byte"))) {
        assert_eq!(error.kind(), ErrorKind::InvalidData);
        return Outcome::StoredLimit;
    }
    match error.kind() {
        ErrorKind::Interrupted => Outcome::Interrupted,
        ErrorKind::UnexpectedEof => Outcome::IoError,
        kind => panic!("unexpected stored read error {kind:?}: {error}"),
    }
}

#[test]
fn stored_input_credit_and_fingerprint_match_lean_fixtures() {
    let corpus =
        include_str!("../../../../../formal/HoiminOracle/corpus/report-archive-stored.jsonl");
    for line in corpus.lines() {
        let case: Fixture = serde_json::from_str(line).unwrap();
        assert_eq!(case.schema, 1, "{}", case.id);
        assert_eq!(case.mode, "internal-fixture", "{}", case.id);
        assert_eq!(case.calls.len(), case.expected.len(), "{}", case.id);
        let requested = Cell::new(None);
        let consumed = Cell::new(0);
        let reply = Cell::new(Reply::Interrupted);
        let file = ScriptedFile {
            reply: &reply,
            requested: &requested,
            consumed: &consumed,
        };
        let work = case.credit.map(Cell::new);
        let mut reader = StoredReader {
            inner: FingerprintReader::new(SnapshotReader::with_length(file, case.length)),
            work: work.as_ref(),
        };
        let mut digest = blake3::Hasher::new();
        for (index, (call, expected)) in case.calls.into_iter().zip(case.expected).enumerate() {
            let context = format!("{} read {index}", case.id);
            let mut output = vec![0; call.capacity];
            requested.set(None);
            consumed.set(0);
            reply.set(call.reply);

            let (count, outcome) = match reader.read(&mut output) {
                Ok(0) if call.capacity == 0 => (0, Outcome::EmptyRequest),
                Ok(0) => (0, Outcome::Eof),
                Ok(count) => (count, Outcome::Data),
                Err(error) => (0, normalize_error(&error)),
            };

            assert_eq!(requested.get(), expected.requested, "{context}");
            assert_eq!(consumed.get(), expected.consumed, "{context}");
            assert_eq!(count, expected.forwarded, "{context}");
            assert_eq!(outcome, expected.outcome, "{context}");
            assert_eq!(output[..count], vec![b'x'; count], "{context}");
            assert_eq!(output[count..], vec![0; call.capacity - count], "{context}");
            assert_eq!(work.as_ref().map(Cell::get), expected.credit, "{context}");
            digest.update(&vec![b'x'; expected.hashed]);
            assert_eq!(reader.inner.fingerprint(), digest.finalize(), "{context}");
        }
    }
}
