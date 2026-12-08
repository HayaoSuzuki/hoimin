use std::collections::HashMap;
use std::io::{self, BufRead, BufReader};
use std::path::{Path, PathBuf};

use super::input::InputDisposition;
use crate::artifacts::report_archive::{
    ArchiveReader, PROGRESS_BYTES, ProgressBudget, is_work_limit,
};
use crate::artifacts::run_report::FingerprintReader;

#[cfg(test)]
#[path = "duplicate/buffered_oracle_tests.rs"]
mod buffered_oracle_tests;

#[cfg(test)]
#[path = "duplicate/oracle_tests.rs"]
mod oracle_tests;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum DuplicateReason {
    SamePath,
    IdenticalBytes,
}

impl DuplicateReason {
    pub(super) fn label(self) -> &'static str {
        match self {
            Self::SamePath => "same path",
            Self::IdenticalBytes => "identical bytes",
        }
    }
}

#[derive(Debug)]
pub(super) struct DuplicateInput {
    pub(super) previous: usize,
    pub(super) reason: DuplicateReason,
}

pub(super) struct DuplicateInputs {
    paths: HashMap<PathBuf, usize>,
    fingerprints: HashMap<blake3::Hash, Vec<usize>>,
    budget: ProgressBudget,
    exhausted: bool,
}

impl Default for DuplicateInputs {
    fn default() -> Self {
        Self {
            paths: HashMap::new(),
            fingerprints: HashMap::new(),
            budget: ProgressBudget::optional(),
            exhausted: false,
        }
    }
}

impl DuplicateInputs {
    pub(super) fn observe(
        &mut self,
        path: &Path,
        fingerprint: blake3::Hash,
        inputs: &[InputDisposition],
    ) -> Option<DuplicateInput> {
        let same_path = self.paths.get(path).copied();
        let candidates = self.fingerprints.entry(fingerprint).or_default();
        let duplicate = if let Some(previous) = same_path {
            Some(DuplicateInput {
                previous,
                reason: DuplicateReason::SamePath,
            })
        } else if self.exhausted {
            None
        } else {
            let mut selected = None;
            for &index in candidates.iter() {
                match identical_regular_files(
                    &inputs[index].source,
                    path,
                    fingerprint,
                    &self.budget,
                ) {
                    Ok(true) => {
                        selected = Some(DuplicateInput {
                            previous: index,
                            reason: DuplicateReason::IdenticalBytes,
                        });
                        break;
                    }
                    Err(error) if is_work_limit(&error) => {
                        self.exhausted = true;
                        break;
                    }
                    // An unavailable optional input does not change progress results.
                    _ => {}
                }
            }
            selected
        };
        self.paths.entry(path.to_path_buf()).or_insert(inputs.len());
        candidates.push(inputs.len());
        duplicate
    }
}

fn identical_regular_files(
    left: &Path,
    right: &Path,
    fingerprint: blake3::Hash,
    budget: &ProgressBudget,
) -> io::Result<bool> {
    budget.begin_attempt()?;
    let mut left = BufReader::new(FingerprintReader::new(crate::io_faults::checked_io!(
        "progress.duplicate.open",
        ArchiveReader::open(left, PROGRESS_BYTES, Some(budget))
    )?));
    let mut right = BufReader::new(FingerprintReader::new(ArchiveReader::open(
        right,
        PROGRESS_BYTES,
        Some(budget),
    )?));
    #[cfg(test)]
    tests::run_readers_prepared_hook();
    Ok(compare_buffered(&mut left, &mut right)?
        && left.get_ref().fingerprint() == fingerprint
        && right.get_ref().fingerprint() == fingerprint)
}

fn compare_buffered(left: &mut impl BufRead, right: &mut impl BufRead) -> io::Result<bool> {
    loop {
        let left_bytes = left.fill_buf()?;
        let right_bytes = right.fill_buf()?;
        if left_bytes.is_empty() || right_bytes.is_empty() {
            return Ok(left_bytes.is_empty() && right_bytes.is_empty());
        }
        let count = left_bytes.len().min(right_bytes.len());
        if left_bytes[..count] != right_bytes[..count] {
            return Ok(false);
        }
        left.consume(count);
        right.consume(count);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_report::{read_saved, write_saved};

    thread_local! {
        static READERS_PREPARED: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
            std::cell::RefCell::new(None);
    }

    fn on_readers_prepared(action: impl FnOnce() + 'static) {
        READERS_PREPARED.with(|hook| {
            assert!(hook.borrow_mut().replace(Box::new(action)).is_none());
        });
    }

    pub(super) fn run_readers_prepared_hook() {
        let action = READERS_PREPARED.with(|hook| hook.borrow_mut().take());
        if let Some(action) = action {
            action();
        }
    }

    fn append_after_readers_prepared(paths: Vec<PathBuf>) {
        on_readers_prepared(move || {
            use std::io::Write;
            for path in paths {
                std::fs::OpenOptions::new()
                    .append(true)
                    .open(path)
                    .unwrap()
                    .write_all(&[b'x'; 128])
                    .unwrap();
            }
        });
    }

    #[rstest::rstest]
    #[case::left(0)]
    #[case::right(1)]
    fn confirmation_rejects_append_after_readers_are_prepared(#[case] side: usize) {
        let fixture = tempfile::tempdir().unwrap();
        let first = fixture.path().join("first");
        let second = fixture.path().join("second");
        write_saved(&first, b"same");
        write_saved(&second, b"same");
        append_after_readers_prepared(vec![[first.clone(), second.clone()][side].clone()]);

        let actual_0 = identical_regular_files(
            &first,
            &second,
            blake3::hash(b"same"),
            &ProgressBudget::optional(),
        );

        assert_eq!(actual_0.unwrap_err().kind(), io::ErrorKind::InvalidData);
    }

    #[test]
    fn append_confirmation_failure_omits_optional_annotation() {
        let fixture = tempfile::tempdir().unwrap();
        let first = fixture.path().join("first");
        let second = fixture.path().join("second");
        write_saved(&first, b"same");
        write_saved(&second, b"same");
        let fingerprint = blake3::hash(b"same");
        let mut tracker = DuplicateInputs::default();

        assert!(tracker.observe(&first, fingerprint, &[]).is_none());
        let inputs = [input(first.clone())];
        append_after_readers_prepared(vec![first, second.clone()]);
        assert!(tracker.observe(&second, fingerprint, &inputs).is_none());
    }

    #[rstest::rstest]
    #[case::left(0)]
    #[case::right(1)]
    fn confirmation_rejects_truncate_after_readers_are_prepared(#[case] side: usize) {
        let fixture = tempfile::tempdir().unwrap();
        let first = fixture.path().join("first");
        let second = fixture.path().join("second");
        write_saved(&first, b"same");
        write_saved(&second, b"same");
        let path = [first.clone(), second.clone()][side].clone();
        on_readers_prepared(move || {
            std::fs::write(path, b"").unwrap();
        });

        let actual_0 = identical_regular_files(
            &first,
            &second,
            blake3::hash(b"same"),
            &ProgressBudget::optional(),
        );

        assert_eq!(actual_0.unwrap_err().kind(), io::ErrorKind::UnexpectedEof);
    }

    #[test]
    fn hard_link_confirmation_rejects_append_after_readers_are_prepared() {
        let fixture = tempfile::tempdir().unwrap();
        let first = fixture.path().join("first");
        let second = fixture.path().join("second");
        write_saved(&first, b"same");
        std::fs::hard_link(&first, &second).unwrap();

        assert!(
            identical_regular_files(
                &first,
                &second,
                blake3::hash(b"same"),
                &ProgressBudget::optional()
            )
            .unwrap()
        );
        append_after_readers_prepared(vec![first.clone()]);
        assert_eq!(
            identical_regular_files(
                &first,
                &second,
                blake3::hash(b"same"),
                &ProgressBudget::optional()
            )
            .unwrap_err()
            .kind(),
            io::ErrorKind::InvalidData
        );
    }

    fn input(path: PathBuf) -> InputDisposition {
        InputDisposition {
            source: path,
            reason: None,
            duplicate: None,
        }
    }

    #[cfg(unix)]
    #[test]
    fn confirmation_open_rejects_fifo_without_waiting_for_a_writer() {
        use std::os::unix::fs::OpenOptionsExt;
        use std::sync::mpsc;
        use std::time::Duration;
        let fixture = tempfile::tempdir().unwrap();
        let fifo = fixture.path().join("replaced-report");
        let c_path = std::ffi::CString::new(fifo.as_os_str().as_encoded_bytes()).unwrap();
        // SAFETY: c_path is a valid NUL-terminated fixture path; mkfifo retains no pointer.
        let fifo_created = unsafe { libc::mkfifo(c_path.as_ptr(), 0o600) };
        let (sender, receiver) = mpsc::channel();
        let worker_path = fifo.clone();
        let worker = std::thread::spawn(move || {
            let rejected = ArchiveReader::open(&worker_path, PROGRESS_BYTES, None).is_err();
            sender.send(rejected).unwrap();
        });
        let result = receiver.recv_timeout(Duration::from_secs(1));
        // Release a broken blocking opener before failing, leaving no stuck
        // thread or FIFO behind in the test process.
        let _rescue = result.is_err().then(
            // Only a broken blocking opener reaches this watchdog rescue; a passing test
            // must reject the FIFO without waiting for a writer.
            #[cfg_attr(coverage_nightly, coverage(off))]
            || {
                std::fs::OpenOptions::new()
                    .read(true)
                    .write(true)
                    .custom_flags(libc::O_NONBLOCK)
                    .open(&fifo)
                    .unwrap()
            },
        );
        worker.join().unwrap();
        assert_eq!(fifo_created, 0);
        assert_eq!(
            result,
            Ok(true),
            "optional confirmation waited for a FIFO writer"
        );
    }

    #[test]
    fn digest_collision_requires_exact_bytes_and_keeps_distinct_candidates() {
        let fixture = tempfile::tempdir().unwrap();
        let first = fixture.path().join("first");
        let different = fixture.path().join("different");
        let copy = fixture.path().join("copy");
        write_saved(&first, b"same prefix a");
        write_saved(&different, b"same prefix b");
        write_saved(&copy, b"same prefix b");
        let forced_collision = blake3::hash(b"same prefix b");
        let mut tracker = DuplicateInputs::default();
        let mut inputs = Vec::new();

        assert!(tracker.observe(&first, forced_collision, &inputs).is_none());
        inputs.push(input(first));
        assert!(
            tracker
                .observe(&different, forced_collision, &inputs)
                .is_none()
        );
        inputs.push(input(different));
        let duplicate = tracker.observe(&copy, forced_collision, &inputs).unwrap();
        assert_eq!(duplicate.previous, 1);
        assert_eq!(duplicate.reason, DuplicateReason::IdenticalBytes);
    }

    #[rstest::rstest]
    #[case::same(|bytes: &[u8]| bytes.to_vec(), true)]
    #[case::last_byte(|bytes: &[u8]| { let mut changed = bytes.to_vec(); *changed.last_mut().unwrap() = b'y'; changed }, false)]
    #[case::shortened(|bytes: &[u8]| bytes[..bytes.len() - 1].to_vec(), false)]
    fn exact_comparison_checks_the_entire_file(
        #[case] other_bytes: fn(&[u8]) -> Vec<u8>,
        #[case] expected: bool,
    ) {
        let fixture = tempfile::tempdir().unwrap();
        let first = fixture.path().join("first");
        let other = fixture.path().join("other");
        let bytes = vec![b'x'; 32 * 1024 + 1];
        write_saved(&first, &bytes);
        write_saved(&other, other_bytes(&bytes));
        assert_eq!(
            identical_regular_files(
                &first,
                &other,
                blake3::hash(&bytes),
                &ProgressBudget::optional()
            )
            .unwrap(),
            expected
        );
    }

    #[test]
    fn a_directory_is_not_identical_to_a_regular_file() {
        let fixture = tempfile::tempdir().unwrap();
        let file = fixture.path().join("file");
        write_saved(&file, b"payload");
        let fingerprint = blake3::hash(b"payload");
        let mut tracker = DuplicateInputs::default();
        assert!(tracker.observe(&file, fingerprint, &[]).is_none());
        let inputs = [input(file)];

        let duplicate = tracker.observe(fixture.path(), fingerprint, &inputs);

        assert!(duplicate.is_none());
        #[cfg(unix)]
        assert!(
            identical_regular_files(
                &inputs[0].source,
                fixture.path(),
                fingerprint,
                &ProgressBudget::optional()
            )
            .is_err()
        );
    }

    #[rstest::rstest]
    #[case::left(0)]
    #[case::right(1)]
    fn exact_comparison_preserves_an_input_open_failure(#[case] side: usize) {
        let fixture = tempfile::tempdir().unwrap();
        let first = fixture.path().join("first");
        let second = fixture.path().join("second");
        write_saved(&first, b"same");
        write_saved(&second, b"same");
        std::fs::remove_file([&first, &second][side]).unwrap();

        let actual_0 = identical_regular_files(
            &first,
            &second,
            blake3::hash(b"same"),
            &ProgressBudget::optional(),
        );

        assert_eq!(actual_0.unwrap_err().kind(), io::ErrorKind::NotFound);
    }

    #[rstest::rstest]
    #[case::left(0)]
    #[case::right(1)]
    fn snapshot_initialization_failure_preserves_both_input_files(#[case] side: usize) {
        let fixture = tempfile::tempdir().unwrap();
        let first = fixture.path().join("first");
        let second = fixture.path().join("second");
        write_saved(&first, b"same");
        write_saved(&second, b"same");
        let fault = crate::io_faults::arm_after("snapshot.metadata", side);
        let result = identical_regular_files(
            &first,
            &second,
            blake3::hash(b"same"),
            &ProgressBudget::optional(),
        );

        let actual_0 = fault.triggered();
        let actual_2 = read_saved(&first);
        let actual_3 = read_saved(&second);
        let actual_4 = identical_regular_files(
            &first,
            &second,
            blake3::hash(b"same"),
            &ProgressBudget::optional(),
        );

        assert!(actual_0, "snapshot metadata boundary was not checked");
        assert!(
            matches!(result, Err(error) if error.kind() == io::ErrorKind::Other && error.to_string().contains("snapshot.metadata"))
        );
        assert_eq!(actual_2, b"same");
        assert_eq!(actual_3, b"same");
        assert!(actual_4.unwrap());
    }

    #[test]
    fn unavailable_confirmation_does_not_add_input_failure() {
        let fixture = tempfile::tempdir().unwrap();
        let first = fixture.path().join("first");
        let second = fixture.path().join("second");
        write_saved(&first, b"same");
        write_saved(&second, b"same");
        let fingerprint = blake3::hash(b"same");
        let mut tracker = DuplicateInputs::default();

        assert!(tracker.observe(&first, fingerprint, &[]).is_none());
        std::fs::remove_file(&first).unwrap();
        assert!(
            tracker
                .observe(&second, fingerprint, &[input(first)])
                .is_none()
        );
    }

    #[test]
    fn equal_rereads_still_need_the_initial_fingerprint() {
        // Arrange. Both rereads change to the same byte sequence with the same encoded length.
        let directory = tempfile::tempdir().unwrap();
        let first = directory.path().join("first");
        let second = directory.path().join("second");
        write_saved(&first, b"old!");
        write_saved(&second, b"old!");
        let before = [first.clone(), second.clone()];
        on_readers_prepared(move || {
            for path in before {
                write_saved(path, b"new!");
            }
        });
        let budget = ProgressBudget::optional();

        // Act.
        let result = identical_regular_files(&first, &second, blake3::hash(b"old!"), &budget);

        // Assert.
        assert!(!result.unwrap());
    }

    #[test]
    fn changed_duplicate_rereads_preserve_progress_comparisons() {
        use crate::artifacts::run_report::test_support::{current_report_view, jsonl_bytes};
        use crate::cli::ProgressArgs;
        use std::num::NonZeroUsize;

        let directory = tempfile::tempdir().unwrap();
        let paths = [
            directory.path().join("first.zst"),
            directory.path().join("second.zst"),
        ];
        let mut report = current_report_view();
        let complete = jsonl_bytes(&report);
        for path in &paths {
            write_saved(path, &complete);
        }
        let run = || {
            let mut stdout = Vec::new();
            let mut stderr = Vec::new();
            crate::progress::run(
                ProgressArgs {
                    reports: paths.to_vec(),
                    patience: NonZeroUsize::new(2).unwrap(),
                    details: true,
                    details_limit: 10,
                },
                &mut stdout,
                &mut stderr,
            )
            .unwrap();
            (stdout, String::from_utf8(stderr).unwrap())
        };
        let (original_result, original_warnings) = run();
        assert!(original_warnings.contains("identical bytes"));
        let original: serde_json::Value = serde_json::from_slice(&original_result).unwrap();
        assert_eq!(original["comparisons"][0]["common"], 1);

        report["summary"]["complete"] = false.into();
        report["summary"]["exit_code"] = 4.into();
        let incomplete = jsonl_bytes(&report);
        let updated_paths = paths.clone();
        let change = crate::io_faults::arm_action("progress.duplicate.open", 0, move || {
            for path in updated_paths {
                write_saved(&path, &incomplete);
            }
            Ok(())
        });

        let (comparison_after_edit, warnings_after_edit) = run();

        assert!(change.triggered());
        assert!(warnings_after_edit.is_empty(), "{warnings_after_edit}");
        assert_eq!(comparison_after_edit, original_result);
        let (new_result, new_warnings) = run();
        assert!(new_warnings.contains("identical bytes"));
        let new_report: serde_json::Value = serde_json::from_slice(&new_result).unwrap();
        for input in new_report["inputs"].as_array().unwrap() {
            assert_eq!(input["usable"], false);
            assert_eq!(input["reason"], "incomplete");
        }
    }
}
