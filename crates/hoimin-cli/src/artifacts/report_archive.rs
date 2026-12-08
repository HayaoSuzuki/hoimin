//! The saved report envelope. JSONL validation and command usability live in
//! the consumers of this stream.

use std::cell::Cell;
use std::fs::File;
use std::io::{self, BufRead, BufReader, Read};
use std::path::Path;

use zstd::stream::raw::{DParameter, Decoder, Operation};

use super::run_report::FingerprintReader;
use crate::finite_file::SnapshotReader;

#[cfg(test)]
mod oracle_tests;
#[cfg(test)]
mod stored_oracle_tests;

const MIB: u64 = 1024 * 1024;
pub(crate) const PROGRESS_BYTES: u64 = 256 * MIB;
pub(crate) const REVIEW_BYTES: u64 = 64 * MIB;
pub(crate) const WINDOW_LOG: u32 = 23;
const MAX_WINDOW: u64 = 1 << WINDOW_LOG;
const MAX_FRAMES: usize = 4096;
const MAGIC: u32 = 0xfd2f_b528;
const SKIPPABLE_MAGIC: std::ops::RangeInclusive<u32> = 0x184d_2a50..=0x184d_2a5f;
const BUFFER: usize = 16 * 1024;

pub(crate) const MAX_PROGRESS_INPUTS: usize = 128;

#[derive(Debug, thiserror::Error)]
#[error("progress {0} budget exceeded")]
struct WorkLimit(&'static str);

fn budget_error(unit: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, WorkLimit(unit))
}

pub(crate) fn is_work_limit(error: &io::Error) -> bool {
    error
        .get_ref()
        .is_some_and(<dyn std::error::Error + Send + Sync>::is::<WorkLimit>)
}

pub(crate) struct ProgressBudget {
    stored: Cell<u64>,
    decoded: Cell<u64>,
    attempts: Cell<usize>,
}

impl ProgressBudget {
    pub(crate) const fn required() -> Self {
        Self::new(2048 * MIB, MAX_PROGRESS_INPUTS)
    }

    pub(crate) const fn optional() -> Self {
        Self::new(512 * MIB, 64)
    }

    const fn new(bytes: u64, attempts: usize) -> Self {
        Self {
            stored: Cell::new(bytes),
            decoded: Cell::new(bytes),
            attempts: Cell::new(attempts),
        }
    }

    pub(crate) fn begin_attempt(&self) -> io::Result<()> {
        let left = self
            .attempts
            .get()
            .checked_sub(1)
            .ok_or_else(|| budget_error("attempt"))?;
        self.attempts.set(left);
        Ok(())
    }
}

fn invalid(reason: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, reason)
}

struct StoredReader<'a, R> {
    inner: FingerprintReader<SnapshotReader<R>>,
    work: Option<&'a Cell<u64>>,
}

impl<R: Read> Read for StoredReader<'_, R> {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        let Some(work) = self.work else {
            return self.inner.read(output);
        };
        if output.is_empty() {
            return Ok(0);
        }
        let remaining = work.get();
        if remaining == 0 {
            return match self.inner.read(&mut [0])? {
                0 => Ok(0),
                _ => Err(budget_error("stored byte")),
            };
        }
        let limit = buffer_limit(remaining, output.len());
        let count = self.inner.read(&mut output[..limit])?;
        work.set(remaining - count as u64);
        Ok(count)
    }
}

const fn buffer_limit(remaining: u64, output_capacity: usize) -> usize {
    // The conversion is lossless after comparison with a usize.
    #[allow(clippy::cast_possible_truncation)]
    if remaining < output_capacity as u64 {
        remaining as usize
    } else {
        output_capacity
    }
}

struct Header {
    bytes: [u8; 18],
    len: usize,
    position: usize,
}

enum Frame {
    Boundary,
    Header(Header),
    Data,
    End,
}

pub(crate) struct ArchiveReader<'a, R = File> {
    source: BufReader<StoredReader<'a, R>>,
    decoder: Decoder<'static>,
    remaining: u64,
    work: Option<&'a Cell<u64>>,
    frame: Frame,
    frames: usize,
    saw_data: bool,
    failed: bool,
}

impl<'a> ArchiveReader<'a> {
    pub(crate) fn open(
        path: &Path,
        limit: u64,
        work: Option<&'a ProgressBudget>,
    ) -> io::Result<Self> {
        let file = super::open_regular_file(path)?
            .ok_or_else(|| invalid("report input is not a regular file"))?;
        let length = crate::io_faults::checked_io!("snapshot.metadata", file.metadata())?.len();
        Self::new(file, length, limit, work)
    }
}

impl<'a, R: Read> ArchiveReader<'a, R> {
    pub(crate) fn new(
        inner: R,
        length: u64,
        limit: u64,
        work: Option<&'a ProgressBudget>,
    ) -> io::Result<Self> {
        if length > limit {
            return Err(invalid("stored report byte limit exceeded"));
        }
        let mut decoder = Decoder::new()?;
        decoder.set_parameter(DParameter::WindowLogMax(WINDOW_LOG))?;
        Ok(Self {
            source: BufReader::with_capacity(
                BUFFER,
                StoredReader {
                    inner: FingerprintReader::new(SnapshotReader::with_length(inner, length)),
                    work: work.map(|budget| &budget.stored),
                },
            ),
            decoder,
            remaining: limit,
            work: work.map(|budget| &budget.decoded),
            frame: Frame::Boundary,
            frames: 0,
            saw_data: false,
            failed: false,
        })
    }

    pub(crate) fn stored_fingerprint(&self) -> blake3::Hash {
        self.source.get_ref().inner.fingerprint()
    }

    fn next_frame(&mut self) -> io::Result<()> {
        if self.source.fill_buf()?.is_empty() {
            if !self.saw_data {
                return Err(invalid("Zstandard report contains no data frame"));
            }
            self.frame = Frame::End;
            return Ok(());
        }
        if self.frames == MAX_FRAMES {
            return Err(invalid("Zstandard report frame limit exceeded"));
        }
        self.frames += 1;

        let mut bytes = [0; 18];
        self.source.read_exact(&mut bytes[..4])?;
        let magic = u32::from_le_bytes(bytes[..4].try_into().expect("frame magic is four bytes"));
        if SKIPPABLE_MAGIC.contains(&magic) {
            let mut len = [0; 4];
            self.source.read_exact(&mut len)?;
            skip(&mut self.source, u64::from(u32::from_le_bytes(len)))?;
            return Ok(());
        }
        if magic != MAGIC {
            return Err(invalid("expected Zstandard report frame"));
        }
        self.source.read_exact(&mut bytes[4..5])?;
        let descriptor = bytes[4];
        let single_segment = descriptor & 0x20 != 0;
        let dict_len = [0, 1, 2, 4][usize::from(descriptor & 0x03)];
        let dict_start = 5 + usize::from(!single_segment);
        let size_start = dict_start + dict_len;
        let size_len = [usize::from(single_segment), 2, 4, 8][usize::from(descriptor >> 6)];
        let len = size_start + size_len;
        self.source.read_exact(&mut bytes[5..len])?;
        if bytes[dict_start..size_start].iter().any(|&byte| byte != 0) {
            return Err(invalid("Zstandard report requires a dictionary"));
        }
        let window = if single_segment {
            let mut size = [0; 8];
            size[..size_len].copy_from_slice(&bytes[size_start..len]);
            u64::from_le_bytes(size) + if size_len == 2 { 256 } else { 0 }
        } else {
            let descriptor = bytes[5];
            let base = 1_u64 << (10 + (descriptor >> 3));
            base + (base / 8) * u64::from(descriptor & 0x07)
        };
        if window > MAX_WINDOW {
            return Err(invalid("Zstandard report window limit exceeded"));
        }
        self.saw_data = true;
        self.frame = Frame::Header(Header {
            bytes,
            len,
            position: 0,
        });
        Ok(())
    }

    fn decode(&mut self, output: &mut [u8]) -> io::Result<usize> {
        loop {
            let status = match &mut self.frame {
                Frame::End => return Ok(0),
                Frame::Boundary => {
                    self.next_frame()?;
                    continue;
                }
                Frame::Header(header) => {
                    let status = self
                        .decoder
                        .run_on_buffers(&header.bytes[header.position..header.len], output)?;
                    header.position += status.bytes_read;
                    if header.position == header.len {
                        self.frame = Frame::Data;
                    }
                    status
                }
                Frame::Data => {
                    let status = self
                        .decoder
                        .run_on_buffers(self.source.fill_buf()?, output)?;
                    self.source.consume(status.bytes_read);
                    status
                }
            };
            if status.remaining == 0 {
                self.frame = Frame::Boundary;
            } else if status.bytes_read == 0 && status.bytes_written == 0 {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "incomplete Zstandard report frame",
                ));
            }
            if status.bytes_written != 0 {
                return Ok(status.bytes_written);
            }
        }
    }

    fn read_bounded(&mut self, output: &mut [u8]) -> io::Result<usize> {
        let available = self.remaining.min(self.work.map_or(u64::MAX, Cell::get));
        if available == 0 {
            return if self.decode(&mut [0])? == 0 {
                Ok(0)
            } else if self.remaining == 0 {
                Err(invalid("decoded report byte limit exceeded"))
            } else {
                Err(budget_error("decoded byte"))
            };
        }
        let limit = buffer_limit(available, output.len());
        let count = self.decode(&mut output[..limit])?;
        self.remaining -= count as u64;
        if let Some(work) = self.work {
            work.set(work.get() - count as u64);
        }
        Ok(count)
    }
}

impl<R: Read> Read for ArchiveReader<'_, R> {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        if output.is_empty() {
            return Ok(0);
        }
        if self.failed {
            return Err(invalid("report read already failed"));
        }
        let result = self.read_bounded(output);
        self.failed = result.is_err();
        result
    }
}

fn skip(reader: &mut impl BufRead, mut remaining: u64) -> io::Result<()> {
    while remaining != 0 {
        let count = buffer_limit(remaining, reader.fill_buf()?.len());
        if count == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "incomplete Zstandard skippable frame",
            ));
        }
        reader.consume(count);
        remaining -= count as u64;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pad_with_skippable_frame(stored: &mut Vec<u8>, end: usize) {
        let skip_size = u32::try_from(end - stored.len() - 8).unwrap();
        stored.extend_from_slice(&SKIPPABLE_MAGIC.start().to_le_bytes());
        stored.extend_from_slice(&skip_size.to_le_bytes());
        stored.resize(end, 0);
    }

    #[rstest::rstest]
    #[case::exact(1024, true)]
    #[case::one_byte_over(1025, false)]
    fn decoded_limit_only_forwards_the_allowed_prefix(#[case] size: usize, #[case] accepted: bool) {
        // Arrange.
        let payload = vec![b'x'; size];
        let encoded = crate::test_report::saved_bytes(payload);
        let mut report =
            ArchiveReader::new(encoded.as_slice(), encoded.len() as u64, 1024, None).unwrap();
        let mut decoded = Vec::new();

        // Act.
        let result = report.read_to_end(&mut decoded);

        // Assert.
        assert_eq!(result.is_ok(), accepted, "{result:?}");
        assert_eq!(decoded, vec![b'x'; 1024]);
    }

    #[test]
    fn same_length_archive_rewrite_can_mix_frames_from_two_versions() {
        use std::io::Write;

        let encode = |first: &[u8], second: &[u8]| {
            let mut stored = crate::test_report::saved_bytes(first);
            // Place the second data frame in the next input buffer.
            pad_with_skippable_frame(&mut stored, BUFFER);
            stored.extend_from_slice(&crate::test_report::saved_bytes(second));
            stored
        };
        let original = encode(b"north\n", b"east\n");
        let replacement = encode(b"south\n", b"west\n");
        assert_eq!(original.len(), replacement.len());

        let directory = tempfile::tempdir().unwrap();
        let input = directory.path().join("input");
        std::fs::write(&input, &original).unwrap();
        let work = ProgressBudget::new(original.len() as u64, 1);
        let mut reader = ArchiveReader::open(&input, PROGRESS_BYTES, Some(&work)).unwrap();
        let mut prefix = [0; b"north\n".len()];
        reader.read_exact(&mut prefix).unwrap();
        assert_eq!(&prefix, b"north\n");
        assert_eq!(
            reader.stored_fingerprint(),
            blake3::hash(&original[..BUFFER])
        );

        File::options()
            .write(true)
            .open(input)
            .unwrap()
            .write_all(&replacement)
            .unwrap();

        let mut suffix = Vec::new();
        reader.read_to_end(&mut suffix).unwrap();
        assert_eq!(suffix, b"west\n");
        assert_eq!(work.stored.get(), 0);
        let mut observed = blake3::Hasher::new();
        observed.update(&original[..BUFFER]);
        observed.update(&replacement[BUFFER..]);
        assert_eq!(reader.stored_fingerprint(), observed.finalize());
        assert_ne!(reader.stored_fingerprint(), blake3::hash(&original));
        assert_ne!(reader.stored_fingerprint(), blake3::hash(&replacement));
    }

    #[rstest::rstest]
    #[case::same_run_id("schema-v10-current", true)]
    #[case::different_run_id("another-run", false)]
    fn same_length_rewrite_respects_run_id_validation(
        #[case] replacement_id: &str,
        #[case] accepted: bool,
    ) {
        use crate::artifacts::run_report::test_support::{current_report_view, jsonl_bytes};
        use crate::artifacts::run_report::{ReportReadError, read_progress_archive, read_report};
        use std::io::Write;

        let encode = |report: &serde_json::Value| {
            let jsonl = jsonl_bytes(report);
            let summary_start = jsonl.iter().rposition(|&byte| byte == b'\n').unwrap() + 1;
            let mut stored = crate::test_report::saved_bytes(&jsonl[..summary_start]);
            pad_with_skippable_frame(&mut stored, BUFFER);
            stored.extend_from_slice(&crate::test_report::saved_bytes(&jsonl[summary_start..]));
            pad_with_skippable_frame(&mut stored, 2 * BUFFER);
            stored
        };
        let original = current_report_view();
        let mut replacement = original.clone();
        for section in ["run", "baseline", "summary"] {
            replacement[section]["run_id"] = replacement_id.into();
        }
        for mutant in replacement["mutants"].as_array_mut().unwrap() {
            mutant["run_id"] = replacement_id.into();
        }
        replacement["baseline"]["elapsed_ms"] = 22.into();
        replacement["summary"]["resolved_mutant_timeout"]["secs"] = 7.into();

        let directory = tempfile::tempdir().unwrap();
        let input = directory.path().join("report.zst");
        std::fs::write(&input, encode(&original)).unwrap();
        let unchanged_original = read_report(&input).unwrap();
        let mut reader = ArchiveReader::open(&input, PROGRESS_BYTES, None).unwrap();
        // Replay the first stored read at precisely the boundary before the summary.
        assert_eq!(reader.source.fill_buf().unwrap().len(), BUFFER);
        File::options()
            .write(true)
            .open(&input)
            .unwrap()
            .write_all(&encode(&replacement))
            .unwrap();
        let unchanged_replacement = read_report(&input).unwrap();

        let result = read_progress_archive(&input, reader);
        if accepted {
            let (report, _) = result.unwrap();
            assert_eq!(report.baseline, unchanged_original.baseline);
            assert_ne!(report.baseline, unchanged_replacement.baseline);
            assert_eq!(report.summary, unchanged_replacement.summary);
            assert_ne!(report.summary, unchanged_original.summary);
        } else {
            let ReportReadError::InvalidResult {
                source: hoimin_core::ReportSequenceError::RunIdMismatch { expected, received },
                ..
            } = result.unwrap_err()
            else {
                panic!("expected the rewritten summary's run ID to be rejected");
            };
            assert_eq!(expected, unchanged_original.run_id);
            assert_eq!(received, unchanged_replacement.run_id);
        }
    }

    #[cfg(unix)]
    #[test]
    fn replacing_an_input_path_does_not_change_the_open_archive() {
        // Arrange.
        let directory = tempfile::tempdir().unwrap();
        let input = directory.path().join("input");
        crate::test_report::write_saved(&input, b"opened");
        let mut reader = ArchiveReader::open(&input, PROGRESS_BYTES, None).unwrap();
        std::fs::rename(&input, directory.path().join("opened")).unwrap();
        std::fs::write(&input, b"replacement").unwrap();
        let mut decoded = Vec::new();

        // Act.
        reader.read_to_end(&mut decoded).unwrap();

        // Assert.
        assert_eq!(decoded, b"opened");
    }
}
