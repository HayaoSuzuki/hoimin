use std::collections::BTreeMap;
use std::fs::{File, OpenOptions};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::path::Path;
use std::sync::Arc;

use camino::Utf8Path;
use hoimin_core::{
    CandidateReadTarget, CandidateSpoolRef, ContractInvariant, MutationCandidate, contract_ensure,
};
use tempfile::NamedTempFile;
use thiserror::Error;

use crate::workspace::{DiskWriteBudget, DiskWriteClaim, DiskWriteReservation, WorkspaceError};

// Production expands each boundary directly, preserving evaluation order.
#[cfg(not(test))]
macro_rules! store_io {
    ($stage:ident, $operation:expr) => {
        $operation
    };
}
#[cfg(test)]
macro_rules! store_io {
    ($stage:ident, $operation:expr) => {
        io_faults::perform(io_faults::Stage::$stage, || $operation)
    };
}

#[cfg(test)]
mod io_faults {
    use std::cell::Cell;

    #[derive(Clone, Copy, Debug, Eq, PartialEq)]
    pub(super) enum Stage {
        CreateDefault,
        Metadata,
        SeekPrevious,
        ReadPrevious,
        SeekRecord,
        ReadRecord,
    }
    thread_local! {
        static ACTIVE: Cell<Option<Stage>> = const { Cell::new(None) };
    }
    pub(super) struct Guard(Option<Stage>);
    impl Drop for Guard {
        fn drop(&mut self) {
            ACTIVE.set(self.0);
        }
    }
    pub(super) fn arm(stage: Stage) -> Guard {
        Guard(ACTIVE.replace(Some(stage)))
    }
    pub(super) fn perform<T>(
        stage: Stage,
        operation: impl FnOnce() -> std::io::Result<T>,
    ) -> std::io::Result<T> {
        if ACTIVE.get() == Some(stage) {
            ACTIVE.set(None);
            return Err(std::io::Error::other(format!("injected {stage:?}")));
        }
        operation()
    }
}

pub const MAX_SPOOL_RECORD_BYTES: u64 = 2 * 1024 * 1024;

/// A physical JSONL record position, owned by the I/O replay layer.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct CandidateCursor {
    pub offset: u64,
    pub expected_sequence: u64,
}

impl CandidateCursor {
    pub const START: Self = Self {
        offset: 0,
        expected_sequence: 1,
    };
}

#[derive(Debug, Error)]
pub enum StoreError {
    #[error(transparent)]
    Workspace(#[from] WorkspaceError),
    #[error("candidate payload exceeds internal limit {limit} bytes")]
    PayloadLimit { limit: usize },
    #[error("candidate limit {limit} exceeded")]
    LimitExceeded { limit: u64 },
    #[error("candidate sequence mismatch: expected {expected}, got {actual}")]
    InvalidSequence { expected: u64, actual: u64 },
    #[error("candidate spool record exceeds {limit} bytes")]
    RecordTooLarge { limit: u64 },
    #[error("invalid candidate spool offset {offset}")]
    InvalidOffset { offset: u64 },
    #[error(
        "candidate spool ended before all records: expected {expected_records}, got {actual_records}"
    )]
    UnexpectedEof {
        expected_records: u64,
        actual_records: u64,
    },
    #[error("candidate spool I/O failed: {0}")]
    Io(String),
    #[error("candidate spool record is corrupt: {0}")]
    CorruptRecord(String),
    #[error("candidate replay cannot switch spool references")]
    SpoolMismatch,
    #[error("candidate {id:?} has no indexed spool record")]
    MissingCandidate { id: String },
    #[error("indexed candidate identity mismatch: expected {expected:?}, got {actual:?}")]
    CandidateIdMismatch { expected: String, actual: String },
}

/// Owns one sequential scan and positions for requested ordered candidates.
///
/// Only successful sequential reads update the index. Repeated IDs replace their
/// earlier position; indexed reads neither advance the scan nor retain bodies.
pub struct CandidateReplay {
    spool: Option<CandidateSpoolRef>,
    cursor: CandidateCursor,
    last_sequential_start: Option<CandidateCursor>,
    selected: BTreeMap<String, Option<CandidateCursor>>,
}

impl CandidateReplay {
    #[must_use]
    pub fn new(ordered_ids: impl IntoIterator<Item = String>) -> Self {
        Self {
            spool: None,
            cursor: CandidateCursor::START,
            last_sequential_start: None,
            selected: ordered_ids.into_iter().map(|id| (id, None)).collect(),
        }
    }

    /// Reads the next discovery record or directly seeks a discovered selected ID.
    ///
    /// # Errors
    ///
    /// Rejects a different spool, missing indexed IDs, mismatched identities, and
    /// the I/O or record errors reported by [`CandidateStore::replay_one`].
    pub fn read(
        &mut self,
        spool: &CandidateSpoolRef,
        target: &CandidateReadTarget,
    ) -> Result<Option<MutationCandidate>, StoreError> {
        self.last_sequential_start = None;
        match &self.spool {
            Some(bound) if bound != spool => return Err(StoreError::SpoolMismatch),
            None => self.spool = Some(spool.clone()),
            Some(_) => {}
        }
        match target {
            CandidateReadTarget::Next => {
                let Some((candidate, next)) = CandidateStore::replay_one(spool, self.cursor)?
                else {
                    return Ok(None);
                };
                if let Some(position) = self.selected.get_mut(&candidate.id) {
                    *position = Some(self.cursor);
                }
                self.last_sequential_start = Some(self.cursor);
                self.cursor = next;
                Ok(Some(candidate))
            }
            CandidateReadTarget::Id(id) => {
                let missing = || StoreError::MissingCandidate { id: id.clone() };
                let cursor = self
                    .selected
                    .get(id)
                    .copied()
                    .flatten()
                    .ok_or_else(missing)?;
                let Some((candidate, _)) = CandidateStore::replay_one(spool, cursor)? else {
                    return {
                        // Only a successful sequential read indexes a cursor, so its sequence precedes EOF in the unchanged bound spool.
                        #[cfg(coverage_nightly)]
                        {
                            (#[coverage(off)]
                            || Err(missing()))()
                        }
                        #[cfg(not(coverage_nightly))]
                        {
                            Err(missing())
                        }
                    };
                };
                if candidate.id != *id {
                    return Err(StoreError::CandidateIdMismatch {
                        expected: id.clone(),
                        actual: candidate.id,
                    });
                }
                Ok(Some(candidate))
            }
        }
    }

    /// A drained completion returns ownership without accepting its record into
    /// core. Rewind only that read so a stopped streaming run can read it again.
    /// Ordered discovery keeps its index; core separately owns accepted membership.
    pub(crate) fn retire_read(&mut self) {
        if let Some(cursor) = self.last_sequential_start.take() {
            self.cursor = cursor;
        }
    }
}

pub struct CandidateStore {
    payload: hoimin_python::payload::PayloadBudget,
    disk_budget: Option<Arc<DiskWriteBudget>>,
    file: NamedTempFile,
    count: u64,
    max_candidates: u64,
}

impl CandidateStore {
    /// # Errors
    ///
    /// Returns an error when the candidate limit is zero or the temporary spool file cannot be
    /// created.
    pub fn new(max_candidates: u64) -> Result<Self, StoreError> {
        if max_candidates == 0 {
            return Err(StoreError::LimitExceeded { limit: 0 });
        }
        let file =
            store_io!(CreateDefault, NamedTempFile::new()).map_err(|error| io_error(&error))?;
        Ok(Self::with_file(max_candidates, file))
    }

    /// Creates a candidate store inside a caller-owned directory.
    ///
    /// # Errors
    ///
    /// Returns an error when the candidate limit is zero or the temporary spool file cannot be
    /// created in `directory`.
    pub fn new_in(max_candidates: u64, directory: impl AsRef<Path>) -> Result<Self, StoreError> {
        if max_candidates == 0 {
            return Err(StoreError::LimitExceeded { limit: 0 });
        }
        let file = NamedTempFile::new_in(directory).map_err(|error| io_error(&error))?;
        Ok(Self::with_file(max_candidates, file))
    }

    fn with_file(max_candidates: u64, file: NamedTempFile) -> Self {
        Self {
            payload: hoimin_python::payload::PayloadBudget::default(),
            disk_budget: None,
            file,
            count: 0,
            max_candidates,
        }
    }

    pub(crate) fn with_payload(mut self, payload: hoimin_python::payload::PayloadBudget) -> Self {
        self.payload = payload;
        self
    }

    pub(super) fn with_disk_budget(mut self, budget: Arc<DiskWriteBudget>) -> Self {
        self.disk_budget = Some(budget);
        self
    }

    /// Supplies an owned file handle for deterministic I/O boundary tests only.
    #[cfg(test)]
    pub(super) fn with_test_file(max_candidates: u64, file: NamedTempFile) -> Self {
        Self::with_file(max_candidates, file)
    }

    #[must_use]
    pub fn count(&self) -> u64 {
        self.count
    }

    /// Validates compact JSON plus one newline without allocating the encoded payload.
    pub(crate) fn record_size(candidate: &MutationCandidate) -> Result<usize, StoreError> {
        let mut counter = CountingWriter::default();
        match serde_json::to_writer(&mut counter, candidate) {
            Ok(()) => {}
            Err(error) => {
                return {
                    // The closed candidate schema has infallible primitive serializers; a fresh counter cannot overflow for resident bounded fields.
                    #[cfg(coverage_nightly)]
                    {
                        (#[coverage(off)]
                        || Err(StoreError::CorruptRecord(error.to_string())))(
                        )
                    }
                    #[cfg(not(coverage_nightly))]
                    {
                        Err(StoreError::CorruptRecord(error.to_string()))
                    }
                };
            }
        }
        if counter.bytes >= MAX_SPOOL_RECORD_BYTES {
            return Err(StoreError::RecordTooLarge {
                limit: MAX_SPOOL_RECORD_BYTES,
            });
        }
        let Some(record_size) = counter.bytes.checked_add(1) else {
            return {
                // The preceding check proves counter.bytes < 2 MiB, so adding one cannot overflow u64.
                #[cfg(coverage_nightly)]
                {
                    (#[coverage(off)]
                    || {
                        Err(StoreError::RecordTooLarge {
                            limit: MAX_SPOOL_RECORD_BYTES,
                        })
                    })()
                }
                #[cfg(not(coverage_nightly))]
                {
                    Err(StoreError::RecordTooLarge {
                        limit: MAX_SPOOL_RECORD_BYTES,
                    })
                }
            };
        };
        match usize::try_from(record_size) {
            Ok(bytes) => Ok(bytes),
            Err(_) => {
                // The record is at most 2 MiB, which fits every supported 32/64-bit usize.
                #[cfg(all(
                    coverage_nightly,
                    any(target_pointer_width = "32", target_pointer_width = "64")
                ))]
                {
                    (#[coverage(off)]
                    || {
                        Err(StoreError::RecordTooLarge {
                            limit: MAX_SPOOL_RECORD_BYTES,
                        })
                    })()
                }
                #[cfg(not(all(
                    coverage_nightly,
                    any(target_pointer_width = "32", target_pointer_width = "64")
                )))]
                {
                    Err(StoreError::RecordTooLarge {
                        limit: MAX_SPOOL_RECORD_BYTES,
                    })
                }
            }
        }
    }

    /// # Errors
    ///
    /// Returns an error when the store is full, the candidate sequence is invalid, serialization
    /// fails, the encoded record is too large, or writing the spool fails.
    pub fn push(&mut self, candidate: &MutationCandidate) -> Result<(), StoreError> {
        if self.count >= self.max_candidates {
            return Err(StoreError::LimitExceeded {
                limit: self.max_candidates,
            });
        }
        let Some(expected) = self.count.checked_add(1) else {
            return {
                // The capacity check above proves count < max_candidates <= u64::MAX.
                #[cfg(coverage_nightly)]
                {
                    (#[coverage(off)]
                    || {
                        Err(StoreError::LimitExceeded {
                            limit: self.max_candidates,
                        })
                    })()
                }
                #[cfg(not(coverage_nightly))]
                {
                    Err(StoreError::LimitExceeded {
                        limit: self.max_candidates,
                    })
                }
            };
        };
        if candidate.sequence != expected {
            return Err(StoreError::InvalidSequence {
                expected,
                actual: candidate.sequence,
            });
        }
        let record_size = Self::record_size(candidate)?;
        let _encoded = self.payload.reserve([record_size]).map_err(|error| {
            let hoimin_python::AnalysisError::PayloadLimit { limit } = error else {
                // PayloadBudget::reserve returns only AnalysisError::PayloadLimit.
                #[cfg(coverage_nightly)]
                {
                    (#[coverage(off)]
                    || unreachable!())()
                }
                #[cfg(not(coverage_nightly))]
                {
                    unreachable!()
                }
            };
            StoreError::PayloadLimit { limit }
        })?;
        let mut record = Vec::with_capacity(record_size);
        match serde_json::to_writer(&mut record, candidate) {
            Ok(()) => {}
            Err(error) => {
                return {
                    // MutationCandidate has only infallible primitive serializers and Vec writes cannot return an I/O error; allocation failure aborts.
                    #[cfg(coverage_nightly)]
                    {
                        (#[coverage(off)]
                        || Err(StoreError::CorruptRecord(error.to_string())))(
                        )
                    }
                    #[cfg(not(coverage_nightly))]
                    {
                        Err(StoreError::CorruptRecord(error.to_string()))
                    }
                };
            }
        }
        record.push(b'\n');
        self.write_record(&record)?;
        self.count = expected;
        contract_ensure!(
            "candidate_store.count.invariant",
            self.invariant(),
            (&self.count, &self.max_candidates),
        );
        Ok(())
    }

    fn write_record(&mut self, record: &[u8]) -> Result<(), StoreError> {
        let claim = self
            .disk_budget
            .as_ref()
            .map(|budget| {
                let path =
                    Utf8Path::from_path(self.file.path()).ok_or(WorkspaceError::NonUtf8Path)?;
                budget.reserve(
                    path,
                    record.len() as u64,
                    self.file.as_file(),
                    self.count == 0,
                )
            })
            .transpose()?
            .map(DiskWriteReservation::begin_write);
        let written = self.file.as_file_mut().write_all(record);
        let settled = claim.map_or(Ok(()), DiskWriteClaim::complete);
        written.map_err(|error| io_error(&error))?;
        settled?;
        Ok(())
    }

    /// # Errors
    ///
    /// Returns an error when flushing, syncing, or preserving the spool file fails.
    pub fn finish(mut self) -> Result<CandidateSpoolRef, StoreError> {
        match self.file.as_file_mut().flush() {
            Ok(()) => {}
            Err(error) => {
                return {
                    // std::fs::File has no userspace buffer; its documented flush is a no-op on Unix and Windows.
                    #[cfg(all(coverage_nightly, any(unix, windows)))]
                    {
                        (#[coverage(off)]
                        || Err(io_error(&error)))()
                    }
                    #[cfg(not(all(coverage_nightly, any(unix, windows))))]
                    {
                        Err(io_error(&error))
                    }
                };
            }
        }
        self.file
            .as_file()
            .sync_all()
            .map_err(|error| io_error(&error))?;
        let records = self.count;
        let (_file, path) = match self.file.keep() {
            Ok(parts) => parts,
            Err(error) => {
                return {
                    // The pinned tempfile Unix implementation of keep returns Ok unconditionally; Windows retains its fallible path.
                    #[cfg(all(coverage_nightly, unix))]
                    {
                        (#[coverage(off)]
                        || Err(io_error(&error.error)))()
                    }
                    #[cfg(not(all(coverage_nightly, unix)))]
                    {
                        Err(io_error(&error.error))
                    }
                };
            }
        };
        Ok(CandidateSpoolRef {
            token: path.to_string_lossy().into_owned(),
            records,
        })
    }

    /// # Errors
    ///
    /// Returns an error when the spool cannot be read, the offset or sequence is invalid, a
    /// record is oversized or corrupt, or the spool ends before its declared record count.
    pub fn replay_one(
        reference: &CandidateSpoolRef,
        cursor: CandidateCursor,
    ) -> Result<Option<(MutationCandidate, CandidateCursor)>, StoreError> {
        if cursor.expected_sequence == 0 {
            return Err(StoreError::InvalidSequence {
                expected: 1,
                actual: 0,
            });
        }
        let mut file = OpenOptions::new()
            .read(true)
            .open(&reference.token)
            .map_err(|error| io_error(&error))?;
        let length = store_io!(Metadata, file.metadata())
            .map_err(|error| io_error(&error))?
            .len();
        if cursor.offset > length {
            return Err(StoreError::InvalidOffset {
                offset: cursor.offset,
            });
        }
        if cursor.offset != 0 {
            store_io!(SeekPrevious, file.seek(SeekFrom::Start(cursor.offset - 1)))
                .map_err(|error| io_error(&error))?;
            let mut previous = [0_u8; 1];
            store_io!(ReadPrevious, file.read_exact(&mut previous))
                .map_err(|error| io_error(&error))?;
            if previous[0] != b'\n' {
                return Err(StoreError::InvalidOffset {
                    offset: cursor.offset,
                });
            }
        }
        if cursor.offset == length {
            let actual_records = cursor.expected_sequence - 1;
            return match actual_records.cmp(&reference.records) {
                std::cmp::Ordering::Less => Err(StoreError::UnexpectedEof {
                    expected_records: reference.records,
                    actual_records,
                }),
                std::cmp::Ordering::Equal => Ok(None),
                std::cmp::Ordering::Greater => Err(StoreError::InvalidSequence {
                    expected: reference.records,
                    actual: actual_records,
                }),
            };
        }
        store_io!(SeekRecord, file.seek(SeekFrom::Start(cursor.offset)))
            .map_err(|error| io_error(&error))?;
        read_one_bounded(file, reference, cursor)
    }
}

impl ContractInvariant for CandidateStore {
    fn invariant(&self) -> bool {
        self.count <= self.max_candidates
    }
}

fn read_one_bounded(
    file: File,
    reference: &CandidateSpoolRef,
    cursor: CandidateCursor,
) -> Result<Option<(MutationCandidate, CandidateCursor)>, StoreError> {
    let mut line = Vec::new();
    let mut reader = BufReader::new(file).take(MAX_SPOOL_RECORD_BYTES + 1);
    let read = store_io!(ReadRecord, reader.read_until(b'\n', &mut line))
        .map_err(|error| io_error(&error))?;
    #[cfg(test)]
    if read > 0 {
        RECORD_READS.set(RECORD_READS.get() + 1);
    }
    if read == 0 {
        return Err(StoreError::UnexpectedEof {
            expected_records: reference.records,
            actual_records: cursor.expected_sequence - 1,
        });
    }
    if read as u64 > MAX_SPOOL_RECORD_BYTES {
        return Err(StoreError::RecordTooLarge {
            limit: MAX_SPOOL_RECORD_BYTES,
        });
    }
    if line.last() != Some(&b'\n') {
        return Err(StoreError::UnexpectedEof {
            expected_records: reference.records,
            actual_records: cursor.expected_sequence - 1,
        });
    }
    line.pop();
    let candidate: MutationCandidate = serde_json::from_slice(&line)
        .map_err(|error| StoreError::CorruptRecord(error.to_string()))?;
    if candidate.sequence != cursor.expected_sequence {
        return Err(StoreError::InvalidSequence {
            expected: cursor.expected_sequence,
            actual: candidate.sequence,
        });
    }
    if candidate.sequence > reference.records {
        return Err(StoreError::InvalidSequence {
            expected: reference.records,
            actual: candidate.sequence,
        });
    }
    let next_cursor = advance_cursor(cursor, read as u64)?;
    Ok(Some((candidate, next_cursor)))
}

fn advance_cursor(cursor: CandidateCursor, read: u64) -> Result<CandidateCursor, StoreError> {
    let next_offset = cursor
        .offset
        .checked_add(read)
        .ok_or(StoreError::InvalidOffset {
            offset: cursor.offset,
        })?;
    let next_sequence =
        cursor
            .expected_sequence
            .checked_add(1)
            .ok_or(StoreError::InvalidSequence {
                expected: cursor.expected_sequence,
                actual: cursor.expected_sequence,
            })?;
    Ok(CandidateCursor {
        offset: next_offset,
        expected_sequence: next_sequence,
    })
}

fn io_error(error: &std::io::Error) -> StoreError {
    StoreError::Io(error.to_string())
}

#[derive(Default)]
struct CountingWriter {
    bytes: u64,
}

impl Write for CountingWriter {
    fn write(&mut self, buffer: &[u8]) -> std::io::Result<usize> {
        self.bytes = self
            .bytes
            .checked_add(buffer.len() as u64)
            .ok_or_else(|| std::io::Error::other("serialized record size overflow"))?;
        Ok(buffer.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

#[cfg(test)]
thread_local! {
    // Count record work in the bounded reader, including indexed seeks and
    // malformed records, rather than counting calls to the replay facade.
    static RECORD_READS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

#[cfg(test)]
#[path = "store_replay_tests.rs"]
mod replay_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use camino::Utf8PathBuf;
    use hoimin_core::ByteSpan;
    use proptest::prelude::*;

    #[derive(Clone, Debug)]
    struct CandidateSeed {
        path_segment: String,
        original: String,
        replacement: String,
        symbol: Option<String>,
        operator: &'static str,
        span_start: u64,
        span_length: u64,
        line: u32,
        column: u32,
    }

    struct FinishedSpool(CandidateSpoolRef);

    impl Drop for FinishedSpool {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0.token);
        }
    }

    fn unicode_text(length: std::ops::RangeInclusive<usize>) -> impl Strategy<Value = String> {
        prop::collection::vec(
            prop::sample::select(vec![
                'a', 'Z', '0', 'é', '雪', '中', '🧪', 'λ', '"', '\\', '\n', '\t',
            ]),
            length,
        )
        .prop_map(|characters| characters.into_iter().collect())
    }

    fn path_segment() -> impl Strategy<Value = String> {
        prop::collection::vec(
            prop::sample::select(vec!['a', 'Z', '0', 'é', '雪', '中', '🧪', 'λ', '_', '-']),
            1..=12,
        )
        .prop_map(|characters| characters.into_iter().collect())
    }

    fn candidate_seed() -> impl Strategy<Value = CandidateSeed> {
        (
            path_segment(),
            unicode_text(1..=20),
            unicode_text(1..=20),
            prop::option::of(unicode_text(1..=16)),
            prop::sample::select(vec![
                "binary_add_sub",
                "compare_eq_ne",
                "type_nullable_remove",
            ]),
            0_u64..4_096,
            0_u64..128,
            1_u32..1_024,
            0_u32..256,
        )
            .prop_map(
                |(
                    path_segment,
                    original,
                    replacement,
                    symbol,
                    operator,
                    span_start,
                    span_length,
                    line,
                    column,
                )| CandidateSeed {
                    path_segment,
                    original,
                    replacement: format!("替{replacement}"),
                    symbol,
                    operator,
                    span_start,
                    span_length,
                    line,
                    column,
                },
            )
    }

    fn ordered_candidates() -> impl Strategy<Value = Vec<MutationCandidate>> {
        prop::collection::vec(candidate_seed(), 1..=16).prop_map(|seeds| {
            seeds
                .into_iter()
                .enumerate()
                .map(|(index, seed)| {
                    let sequence = u64::try_from(index + 1).expect("fixture length fits u64");
                    MutationCandidate {
                        id: format!("候補-{sequence}-🧪"),
                        sequence,
                        path: Utf8PathBuf::from(format!("src/{}-{sequence}.py", seed.path_segment)),
                        span: ByteSpan {
                            start: seed.span_start,
                            length: seed.span_length,
                        },
                        original: seed.original,
                        replacement: seed.replacement,
                        operator: seed.operator.to_owned(),
                        line: seed.line,
                        column: seed.column,
                        symbol: seed.symbol,
                        file_hash: format!("{sequence:064x}"),
                    }
                })
                .collect()
        })
    }

    fn finish_candidates(candidates: &[MutationCandidate]) -> FinishedSpool {
        let mut store = CandidateStore::new(
            u64::try_from(candidates.len()).expect("property vector length fits u64"),
        )
        .unwrap();
        for candidate in candidates {
            store.push(candidate).unwrap();
        }
        FinishedSpool(store.finish().unwrap())
    }

    fn replay_from(
        reference: &CandidateSpoolRef,
        mut cursor: CandidateCursor,
    ) -> Vec<MutationCandidate> {
        let mut replayed = Vec::new();
        while let Some((candidate, next_cursor)) =
            CandidateStore::replay_one(reference, cursor).unwrap()
        {
            replayed.push(candidate);
            cursor = next_cursor;
        }
        replayed
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(128))]

        #[test]
        fn accepted_count_matches_independently_counted_finished_records(
            candidates in ordered_candidates()
        ) {
            // Arrange.
            let expected = u64::try_from(candidates.len()).unwrap();
            let mut store = CandidateStore::new(expected).unwrap();

            // Act.
            for candidate in &candidates {
                store.push(candidate).unwrap();
            }
            let accepted = store.count();
            let spool = FinishedSpool(store.finish().unwrap());
            let serialized = std::fs::read_to_string(&spool.0.token).unwrap();

            // Assert: independent input and file observations agree with the public count.
            prop_assert_eq!(accepted, expected);
            prop_assert_eq!(spool.0.records, expected);
            prop_assert_eq!(u64::try_from(serialized.lines().count()).unwrap(), expected);
        }

        #[test]
        fn ordered_unicode_candidates_round_trip_from_every_record_offset(
            candidates in ordered_candidates()
        ) {
            let spool = finish_candidates(&candidates);
            let mut cursor = CandidateCursor::START;
            let mut replayed = Vec::new();
            let mut observed_cursors = Vec::new();

            while let Some((candidate, next_cursor)) =
                CandidateStore::replay_one(&spool.0, cursor).unwrap()
            {
                replayed.push(candidate);
                cursor = next_cursor;
                observed_cursors.push((replayed.len(), next_cursor));
            }

            prop_assert_eq!(&replayed, &candidates);
            prop_assert_eq!(CandidateStore::replay_one(&spool.0, cursor).unwrap(), None);
            for (index, observed_cursor) in observed_cursors {
                prop_assert_eq!(
                    replay_from(&spool.0, observed_cursor),
                    candidates[index..].to_vec()
                );
            }
        }
    }

    #[rstest::rstest]
    #[case::input_1_2_1(1, 2)]
    #[case::input_2_1_2(2, 1)]
    #[case::input_2_3_3(2, 3)]
    fn rejected_push_preserves_accepted_count_and_file_contents(
        #[case] capacity: u64,
        #[case] sequence: u64,
    ) {
        // a valid prefix followed by a full-store or invalid-sequence request.
        let mut store = CandidateStore::new(capacity).unwrap();
        let mut candidate = candidate_with_payload_len(512);
        store.push(&candidate).unwrap();
        candidate.sequence = sequence;
        let before = std::fs::read(store.file.path()).unwrap();

        let result = store.push(&candidate);

        // rejected input neither accepts a record nor changes the stored prefix.
        if capacity == 1 {
            assert!(matches!(
                result,
                Err(StoreError::LimitExceeded { limit: 1 })
            ));
        } else {
            assert!(
                matches!(result, Err(StoreError::InvalidSequence { expected: 2, actual }) if actual == sequence)
            );
        }
        assert_eq!(store.count(), 1);
        assert_eq!(std::fs::read(store.file.path()).unwrap(), before);
    }

    #[test]
    fn replay_does_not_parse_the_previous_record() {
        let mut first = candidate_with_payload_len(512);
        first.id = "first".to_owned();
        let mut second = candidate_with_payload_len(512);
        second.id = "second".to_owned();
        second.sequence = 2;
        let spool = finish_candidates(&[first, second]);

        let (_, second_cursor) = CandidateStore::replay_one(&spool.0, CandidateCursor::START)
            .unwrap()
            .unwrap();
        let mut bytes = std::fs::read(&spool.0.token).unwrap();
        bytes[..usize::try_from(second_cursor.offset - 1).unwrap()].fill(b'!');
        std::fs::write(&spool.0.token, bytes).unwrap();

        let (replayed, _) = CandidateStore::replay_one(&spool.0, second_cursor)
            .unwrap()
            .unwrap();

        assert_eq!(replayed.sequence, 2);
    }

    #[test]
    fn cursor_advancement_rejects_integer_overflow() {
        assert!(matches!(
            advance_cursor(
                CandidateCursor {
                    offset: u64::MAX,
                    expected_sequence: 1,
                },
                1,
            ),
            Err(StoreError::InvalidOffset { offset: u64::MAX })
        ));
        assert!(matches!(
            advance_cursor(
                CandidateCursor {
                    offset: 0,
                    expected_sequence: u64::MAX,
                },
                1,
            ),
            Err(StoreError::InvalidSequence {
                expected: u64::MAX,
                actual: u64::MAX,
            })
        ));
    }

    #[rstest::rstest]
    #[case::max_spool_record_bytes_2_1(0)]
    #[case::max_spool_record_bytes_1_2(1)]
    fn serialized_payload_boundaries_include_the_newline_exactly_once_scenario_1(
        #[case] scenario_index: usize,
    ) {
        let payload_length = [MAX_SPOOL_RECORD_BYTES - 2, MAX_SPOOL_RECORD_BYTES - 1]
            .into_iter()
            .nth(scenario_index)
            .unwrap();

        let candidate = candidate_with_payload_len(payload_length);

        assert_eq!(serialized_len(&candidate), payload_length);
        let mut store = CandidateStore::new(1).unwrap();

        store.push(&candidate).unwrap();
        let spool = FinishedSpool(store.finish().unwrap());

        assert_eq!(
            std::fs::metadata(&spool.0.token).unwrap().len(),
            payload_length + 1
        );
    }

    #[test]
    fn serialized_payload_boundaries_include_the_newline_exactly_once() {
        let exact_limit = candidate_with_payload_len(MAX_SPOOL_RECORD_BYTES);
        assert_eq!(serialized_len(&exact_limit), MAX_SPOOL_RECORD_BYTES);
        let mut store = CandidateStore::new(1).unwrap();
        assert!(matches!(
            store.push(&exact_limit),
            Err(StoreError::RecordTooLarge {
                limit: MAX_SPOOL_RECORD_BYTES
            })
        ));
        assert_eq!(store.count(), 0);
        assert_eq!(store.file.as_file().metadata().unwrap().len(), 0);
    }

    #[test]
    fn push_writes_one_complete_jsonl_record() {
        let candidate = candidate_with_payload_len(512);
        let mut expected = serde_json::to_vec(&candidate).unwrap();
        expected.push(b'\n');
        let mut store = CandidateStore::new(1).unwrap();

        store.push(&candidate).unwrap();

        assert_eq!(store.file.as_file().metadata().unwrap().len(), 513);
        let spool = FinishedSpool(store.finish().unwrap());
        assert_eq!(std::fs::read(&spool.0.token).unwrap(), expected);
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/candidate_spool_capacity_fitsStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/candidate_spool_capacity_ownedBoundaryStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/candidate_spool_capacity_firstRecordBoundaryStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/candidate_spool_capacity_filesystemBoundaryStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/candidate_spool_capacity_invalidSequenceStep_0.itf.json"))]
    fn quint_candidate_spool_admits_complete_records_before_writing(#[case] trace: &str) {
        use crate::quint_itf::{number, states};
        use crate::workspace::{DiskMeter, RootCapability, SystemAvailableSpace};
        use std::num::NonZeroU64;

        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let input = &expected["input"];
        let read = |field: &str| number(&input[field]);
        let directory = tempfile::tempdir().unwrap();
        let path = Utf8Path::from_path(directory.path()).unwrap();
        std::fs::write(
            path.join("owned"),
            vec![0; usize::try_from(read("outside")).unwrap()],
        )
        .unwrap();
        let budget = DiskWriteBudget::new(
            hoimin_core::DiskPolicy {
                max_owned_bytes: read("maxOwned").try_into().unwrap(),
                min_free_bytes: if read("free") - read("minFree") == 513 {
                    NonZeroU64::MAX
                } else {
                    NonZeroU64::MIN
                },
            },
            None,
            DiskMeter::new(
                vec![RootCapability::open(path).unwrap()],
                SystemAvailableSpace,
            ),
        );
        let mut store = CandidateStore::new_in(2, path)
            .unwrap()
            .with_disk_budget(Arc::new(budget));
        let mut candidate = candidate_with_payload_len(512);
        let mut candidates = Vec::new();
        for expected in history.iter().skip(2).map(|state| &state["s"]) {
            candidate.sequence = if candidates.is_empty() {
                1
            } else {
                read("second")
            };
            let outcome = match store.push(&candidate) {
                Ok(()) => {
                    candidates.push(candidate.clone());
                    "Written"
                }
                Err(StoreError::InvalidSequence { .. }) => "SequenceMismatch",
                Err(StoreError::Workspace(WorkspaceError::OwnedWorkspaceLimit { .. })) => {
                    "OwnedLimit"
                }
                Err(StoreError::Workspace(WorkspaceError::CopyFilesystemReserve { .. })) => {
                    "FilesystemReserve"
                }
                Err(error) => panic!("append failed: {error}"),
            };
            assert_eq!(expected["outcome"]["tag"], outcome);
            assert_eq!(store.count(), number(&expected["committed"]));
            assert_eq!(
                store.file.as_file().metadata().unwrap().len(),
                number(&expected["length"])
            );
        }
        if expected["published"] == true {
            let spool = FinishedSpool(store.finish().unwrap());
            assert_eq!(replay_from(&spool.0, CandidateCursor::START), candidates);
        } else {
            let unfinished = store.file.path().to_owned();
            drop(store);
            assert!(!unfinished.exists());
        }
    }

    #[test]
    fn push_write_error_keeps_count_and_tempfile_cleanup() {
        let temporary = NamedTempFile::new().unwrap();
        let path = temporary.path().to_owned();
        let (_file, temp_path) = temporary.into_parts();
        let read_only = OpenOptions::new().read(true).open(&path).unwrap();
        let mut store =
            CandidateStore::with_file(1, NamedTempFile::from_parts(read_only, temp_path));

        assert!(matches!(
            store.push(&candidate_with_payload_len(512)),
            Err(StoreError::Io(_))
        ));
        assert_eq!(store.count(), 0);
        assert_eq!(store.file.as_file().metadata().unwrap().len(), 0);

        drop(store);
        assert!(!path.exists());
    }

    #[rstest::rstest]
    #[case::max_spool_record_bytes_2_1(0)]
    #[case::max_spool_record_bytes_1_2(1)]
    #[case::max_spool_record_bytes_3(2)]
    fn shared_record_size_matches_encoded_escaped_unicode_boundaries(
        #[case] scenario_index: usize,
    ) {
        let (payload_length, expected_size) = [
            (
                MAX_SPOOL_RECORD_BYTES - 2,
                Ok(usize::try_from(MAX_SPOOL_RECORD_BYTES - 1).unwrap()),
            ),
            (
                MAX_SPOOL_RECORD_BYTES - 1,
                Ok(usize::try_from(MAX_SPOOL_RECORD_BYTES).unwrap()),
            ),
            (MAX_SPOOL_RECORD_BYTES, Err(MAX_SPOOL_RECORD_BYTES)),
        ]
        .into_iter()
        .nth(scenario_index)
        .unwrap();
        let mut candidate = candidate_with_payload_len(payload_length);
        candidate.original = "\n\t\"\\雪🧪".to_owned();
        let padding = usize::try_from(payload_length - serialized_len(&candidate)).unwrap();
        candidate.original.push_str(&"a".repeat(padding));
        let mut encoded = serde_json::to_vec(&candidate).unwrap();
        encoded.push(b'\n');
        let result = CandidateStore::record_size(&candidate);
        let actual_size = result.map_err(|error| {
            let StoreError::RecordTooLarge { limit } = error else {
                // Reached only when the checked error-classification assertion fails.
                #[cfg(coverage_nightly)]
                {
                    (#[coverage(off)]
                    || panic!("record-size failure lost its typed limit: {error}"))(
                    )
                }
                #[cfg(not(coverage_nightly))]
                {
                    panic!("record-size failure lost its typed limit: {error}")
                }
            };
            limit
        });

        let actual_0 = u64::try_from(encoded.len());

        assert_eq!(actual_0.unwrap(), payload_length + 1);
        assert_eq!(actual_size, expected_size);
    }

    fn candidate_with_payload_len(target: u64) -> MutationCandidate {
        let mut candidate = MutationCandidate {
            id: "boundary".to_owned(),
            sequence: 1,
            path: "src/boundary.py".into(),
            span: ByteSpan {
                start: 0,
                length: 1,
            },
            original: String::new(),
            replacement: "-".to_owned(),
            operator: "binary_add_sub".to_owned(),
            line: 1,
            column: 0,
            symbol: Some("boundary".to_owned()),
            file_hash: "0".repeat(64),
        };
        let base = serialized_len(&candidate);
        assert!(target >= base, "target must fit the fixed record fields");
        let padding = usize::try_from(target - base).expect("spool limit fits usize");
        assert!(
            padding <= usize::try_from(MAX_SPOOL_RECORD_BYTES).unwrap(),
            "padding remains bounded by the production record limit"
        );
        candidate.original = "x".repeat(padding);
        assert_eq!(serialized_len(&candidate), target);
        candidate
    }

    fn serialized_len(candidate: &MutationCandidate) -> u64 {
        u64::try_from(serde_json::to_vec(candidate).unwrap().len())
            .expect("serialized boundary fixture length fits u64")
    }

    #[rstest::rstest]
    #[case::temporary(|| CandidateStore::new(0))]
    #[case::owned_directory(|| CandidateStore::new_in(0, Path::new("unopened-directory")))]
    fn zero_capacity_is_rejected_before_spool_creation(
        #[case] build: fn() -> Result<CandidateStore, StoreError>,
    ) {
        let actual_0 = build();

        assert!(matches!(
            actual_0,
            Err(StoreError::LimitExceeded { limit: 0 })
        ));
    }

    #[test]
    fn counting_writer_rejects_overflow_without_changing_the_count() {
        let mut writer = CountingWriter { bytes: u64::MAX };

        let actual_0 = writer.write(b"x");

        assert_eq!(actual_0.unwrap_err().kind(), std::io::ErrorKind::Other);
        assert_eq!(writer.bytes, u64::MAX);
    }

    #[test]
    fn counting_writer_flush_preserves_the_count() {
        let mut writer = CountingWriter { bytes: 17 };

        writer.flush().unwrap();

        assert_eq!(writer.bytes, 17);
    }

    #[test]
    fn bounded_reader_rejects_eof_before_the_declared_record() {
        let file = NamedTempFile::new().unwrap();
        let reference = CandidateSpoolRef {
            token: file.path().to_string_lossy().into_owned(),
            records: 1,
        };
        let reader = File::open(file.path()).unwrap();

        let actual_0 = read_one_bounded(reader, &reference, CandidateCursor::START);

        assert!(matches!(
            actual_0,
            Err(StoreError::UnexpectedEof {
                expected_records: 1,
                actual_records: 0
            })
        ));
    }

    #[test]
    fn bounded_reader_rejects_a_record_above_the_physical_limit() {
        let file = NamedTempFile::new().unwrap();
        std::fs::write(
            file.path(),
            vec![b'x'; usize::try_from(MAX_SPOOL_RECORD_BYTES + 1).unwrap()],
        )
        .unwrap();
        let reference = CandidateSpoolRef {
            token: file.path().to_string_lossy().into_owned(),
            records: 1,
        };
        let reader = File::open(file.path()).unwrap();

        let actual_0 = read_one_bounded(reader, &reference, CandidateCursor::START);

        assert!(matches!(
            actual_0,
            Err(StoreError::RecordTooLarge {
                limit: MAX_SPOOL_RECORD_BYTES
            })
        ));
    }

    #[test]
    fn bounded_reader_rejects_a_sequence_above_the_declared_record_count() {
        let file = NamedTempFile::new().unwrap();
        let mut bytes = serde_json::to_vec(&candidate_with_payload_len(512)).unwrap();
        bytes.push(b'\n');
        std::fs::write(file.path(), bytes).unwrap();
        let reference = CandidateSpoolRef {
            token: file.path().to_string_lossy().into_owned(),
            records: 0,
        };
        let reader = File::open(file.path()).unwrap();

        let actual_0 = read_one_bounded(reader, &reference, CandidateCursor::START);

        assert!(matches!(
            actual_0,
            Err(StoreError::InvalidSequence {
                expected: 0,
                actual: 1
            })
        ));
    }

    #[cfg(unix)]
    #[test]
    fn bounded_reader_reports_directory_read_failure() {
        let directory = tempfile::tempdir().unwrap();
        let reader = File::open(directory.path()).unwrap();
        let reference = CandidateSpoolRef {
            token: directory.path().to_string_lossy().into_owned(),
            records: 1,
        };

        let actual_0 = read_one_bounded(reader, &reference, CandidateCursor::START);

        assert!(matches!(actual_0, Err(StoreError::Io(_))));
    }

    #[cfg(unix)]
    #[test]
    fn finish_reports_unsyncable_owned_handle_and_cleans_the_temp_path() {
        let temporary = NamedTempFile::new().unwrap();
        let path = temporary.path().to_owned();
        let (_file, temp_path) = temporary.into_parts();
        let device = OpenOptions::new().write(true).open("/dev/null").unwrap();
        let store = CandidateStore::with_file(1, NamedTempFile::from_parts(device, temp_path));

        let actual_0 = store.finish();
        let actual_1 = path.exists();

        assert!(matches!(actual_0, Err(StoreError::Io(_))));
        assert!(!actual_1);
    }

    #[rstest::rstest]
    #[case::zero_sequence(0, 0, "candidate sequence mismatch")]
    #[case::after_end(u64::MAX, 1, "invalid candidate spool offset")]
    #[case::inside_record(1, 1, "invalid candidate spool offset")]
    #[case::too_many_records(513, 3, "candidate sequence mismatch")]
    fn replay_rejects_invalid_physical_cursor_coordinates(
        #[case] offset: u64,
        #[case] expected_sequence: u64,
        #[case] diagnostic: &str,
    ) {
        let spool = finish_candidates(&[candidate_with_payload_len(512)]);

        let error = CandidateStore::replay_one(
            &spool.0,
            CandidateCursor {
                offset,
                expected_sequence,
            },
        )
        .unwrap_err();

        assert!(error.to_string().contains(diagnostic));
    }

    #[rstest::rstest]
    #[case::malformed_json(b"{\n", "record is corrupt")]
    #[case::unterminated(b"{", "ended before all records")]
    fn replay_rejects_malformed_physical_record(#[case] bytes: &[u8], #[case] diagnostic: &str) {
        let file = NamedTempFile::new().unwrap();
        std::fs::write(file.path(), bytes).unwrap();
        let reference = CandidateSpoolRef {
            token: file.path().to_string_lossy().into_owned(),
            records: 1,
        };

        let actual_0 = CandidateStore::replay_one(&reference, CandidateCursor::START);

        assert!(actual_0.unwrap_err().to_string().contains(diagnostic));
    }

    #[test]
    fn replay_reports_missing_spool_file() {
        let directory = tempfile::tempdir().unwrap();
        let reference = CandidateSpoolRef {
            token: directory
                .path()
                .join("absent")
                .to_string_lossy()
                .into_owned(),
            records: 1,
        };

        let actual_0 = CandidateStore::replay_one(&reference, CandidateCursor::START);

        assert!(matches!(actual_0, Err(StoreError::Io(_))));
    }

    #[test]
    fn bounded_reader_rejects_a_wrong_expected_sequence() {
        let file = NamedTempFile::new().unwrap();
        let mut candidate = candidate_with_payload_len(512);
        candidate.sequence = 2;
        let mut bytes = serde_json::to_vec(&candidate).unwrap();
        bytes.push(b'\n');
        std::fs::write(file.path(), bytes).unwrap();
        let reference = CandidateSpoolRef {
            token: file.path().to_string_lossy().into_owned(),
            records: 2,
        };

        let actual_0 = CandidateStore::replay_one(&reference, CandidateCursor::START);

        assert!(matches!(
            actual_0,
            Err(StoreError::InvalidSequence {
                expected: 1,
                actual: 2
            })
        ));
    }

    #[cfg(unix)]
    #[test]
    fn replay_reports_failure_reading_the_previous_boundary_byte() {
        let directory = tempfile::tempdir().unwrap();
        let reference = CandidateSpoolRef {
            token: directory.path().to_string_lossy().into_owned(),
            records: 1,
        };

        let actual_0 = CandidateStore::replay_one(
            &reference,
            CandidateCursor {
                offset: 1,
                expected_sequence: 1,
            },
        );

        assert!(matches!(actual_0, Err(StoreError::Io(_))));
    }

    #[test]
    fn injected_default_creation_failure_is_typed_and_scoped() {
        let error = {
            let _fault = io_faults::arm(io_faults::Stage::CreateDefault);
            CandidateStore::new(1).err().unwrap()
        };
        let actual_1 = CandidateStore::new(1);

        assert!(error.to_string().contains("injected CreateDefault"));
        assert!(actual_1.is_ok());
    }

    #[rstest::rstest]
    #[case::metadata(io_faults::Stage::Metadata)]
    #[case::previous_seek(io_faults::Stage::SeekPrevious)]
    #[case::previous_read(io_faults::Stage::ReadPrevious)]
    #[case::record_seek(io_faults::Stage::SeekRecord)]
    #[case::record_read(io_faults::Stage::ReadRecord)]
    fn injected_replay_failure_does_not_change_the_owned_spool(#[case] stage: io_faults::Stage) {
        let first = candidate_with_payload_len(512);
        let mut second = first.clone();
        second.sequence = 2;
        let spool = finish_candidates(&[first, second]);
        let before = std::fs::read(&spool.0.token).unwrap();
        let cursor = CandidateCursor {
            offset: 513,
            expected_sequence: 2,
        };

        let error = {
            let _fault = io_faults::arm(stage);
            CandidateStore::replay_one(&spool.0, cursor).unwrap_err()
        };
        let actual_1 = std::fs::read(&spool.0.token);
        let actual_2 = CandidateStore::replay_one(&spool.0, cursor);

        assert!(error.to_string().contains(&format!("injected {stage:?}")));
        assert_eq!(actual_1.unwrap(), before);
        assert_eq!(actual_2.unwrap().unwrap().0.sequence, 2);
    }

    #[test]
    fn replay_reports_sequence_overflow_without_allocating_a_large_spool() {
        let file = NamedTempFile::new().unwrap();
        let mut candidate = candidate_with_payload_len(512);
        candidate.sequence = u64::MAX;
        let mut bytes = serde_json::to_vec(&candidate).unwrap();
        bytes.push(b'\n');
        std::fs::write(file.path(), bytes).unwrap();
        let reference = CandidateSpoolRef {
            token: file.path().to_string_lossy().into_owned(),
            records: u64::MAX,
        };
        let cursor = CandidateCursor {
            offset: 0,
            expected_sequence: u64::MAX,
        };

        let actual_0 = CandidateStore::replay_one(&reference, cursor);

        assert!(matches!(
            actual_0,
            Err(StoreError::InvalidSequence {
                expected: u64::MAX,
                actual: u64::MAX
            })
        ));
    }
}
