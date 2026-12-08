use super::*;

#[derive(serde::Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum FixtureFrameKind {
    Data { bytes: usize },
    Skip,
    Dictionary,
    Invalid,
}

#[derive(serde::Deserialize)]
struct FixtureFrameRun {
    #[serde(flatten)]
    kind: FixtureFrameKind,
    count: usize,
}

#[derive(serde::Deserialize)]
struct ExpectedArchive {
    frames: usize,
    decoded_bytes: usize,
    saw_data: bool,
    outcome: String,
}

#[derive(serde::Deserialize)]
struct ArchiveFixture {
    schema: u32,
    mode: String,
    id: String,
    frames: Vec<FixtureFrameRun>,
    expected: ExpectedArchive,
}

#[test]
fn frame_boundaries_match_lean_fixtures() {
    let corpus =
        include_str!("../../../../../formal/HoiminOracle/corpus/report-archive-frame.jsonl");
    // One-byte skippable payload, and a single-segment header with dictionary ID 1.
    let skippable = [0x50, 0x2a, 0x4d, 0x18, 1, 0, 0, 0, b'x'];
    let dictionary = [0x28, 0xb5, 0x2f, 0xfd, 0x21, 1, 0];
    let invalid = [0; 4];
    for line in corpus.lines() {
        let case: ArchiveFixture = serde_json::from_str(line).unwrap();
        let id = &case.id;
        assert_eq!(case.schema, 1, "{id}");
        assert_eq!(case.mode, "internal-fixture", "{id}");
        let mut archive = Vec::new();
        for run in case.frames {
            let data;
            let bytes: &[u8] = match run.kind {
                FixtureFrameKind::Data { bytes } => {
                    data = crate::test_report::saved_bytes(vec![b'x'; bytes]);
                    &data
                }
                FixtureFrameKind::Skip => &skippable,
                FixtureFrameKind::Dictionary => &dictionary,
                FixtureFrameKind::Invalid => &invalid,
            };
            for _ in 0..run.count {
                archive.extend_from_slice(bytes);
            }
        }

        let mut reader =
            ArchiveReader::new(archive.as_slice(), archive.len() as u64, REVIEW_BYTES, None)
                .unwrap();
        let mut decoded = Vec::new();
        let outcome = match reader.read_to_end(&mut decoded) {
            Ok(_) => "complete",
            Err(error) => {
                assert_eq!(error.kind(), io::ErrorKind::InvalidData, "{id}: {error}");
                match error.to_string().as_str() {
                    "Zstandard report contains no data frame" => "no_data_frame",
                    "Zstandard report frame limit exceeded" => "frame_limit",
                    "Zstandard report requires a dictionary" => "dictionary",
                    "expected Zstandard report frame" => "invalid",
                    _ => panic!("{id}: unexpected reader error: {error}"),
                }
            }
        };

        assert_eq!(outcome, case.expected.outcome, "{id}");
        assert_eq!(reader.frames, case.expected.frames, "{id}");
        assert_eq!(reader.saw_data, case.expected.saw_data, "{id}");
        assert_eq!(decoded, vec![b'x'; case.expected.decoded_bytes], "{id}");
        let next = reader.read(&mut [0]);
        if case.expected.outcome == "complete" {
            assert_eq!(next.unwrap(), 0, "{id}");
        } else {
            assert_eq!(
                next.unwrap_err().to_string(),
                "report read already failed",
                "{id}"
            );
        }
    }
}

#[derive(Debug, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum ByteError {
    FileLimit,
    AggregateLimit,
    SourceError,
}

#[derive(Debug, PartialEq, Eq, serde::Deserialize)]
#[serde(untagged)]
enum ReadObservation {
    Bytes(usize),
    Error(ByteError),
}

#[derive(serde::Deserialize)]
struct ByteFixture {
    schema: u32,
    mode: String,
    id: String,
    file: u64,
    aggregate: Option<u64>,
    payload: usize,
    bad_tail: bool,
    requests: Vec<usize>,
    reads: Vec<ReadObservation>,
    file_remaining: u64,
    aggregate_remaining: Option<u64>,
}

#[test]
fn decoded_credit_matches_lean_fixtures() {
    let corpus =
        include_str!("../../../../../formal/HoiminOracle/corpus/report-archive-byte.jsonl");
    for line in corpus.lines() {
        let case: ByteFixture = serde_json::from_str(line).unwrap();
        let id = &case.id;
        assert_eq!(case.schema, 1, "{id}");
        assert_eq!(case.mode, "internal-fixture", "{id}");
        let mut archive = crate::test_report::saved_bytes(vec![b'x'; case.payload]);
        if case.bad_tail {
            archive.extend_from_slice(&[0; 4]);
        }
        let work = case.aggregate.map(|credit| {
            let work = ProgressBudget::new(REVIEW_BYTES, 0);
            work.decoded.set(credit);
            work
        });
        let mut reader = ArchiveReader::new(
            archive.as_slice(),
            archive.len() as u64,
            case.file,
            work.as_ref(),
        )
        .unwrap();

        let observed: Vec<_> = case
            .requests
            .into_iter()
            .map(|capacity| {
                let mut buffer = vec![0; capacity];
                match reader.read(&mut buffer) {
                    Ok(count) => {
                        assert_eq!(buffer[..count], vec![b'x'; count], "{id}");
                        ReadObservation::Bytes(count)
                    }
                    Err(error) if is_work_limit(&error) => {
                        let limit = error
                            .get_ref()
                            .and_then(|source| source.downcast_ref::<WorkLimit>());
                        assert!(
                            matches!(limit, Some(WorkLimit("decoded byte"))),
                            "{id}: {error}"
                        );
                        ReadObservation::Error(ByteError::AggregateLimit)
                    }
                    Err(error) => ReadObservation::Error(match error.to_string().as_str() {
                        "decoded report byte limit exceeded" => ByteError::FileLimit,
                        "expected Zstandard report frame" => ByteError::SourceError,
                        _ => panic!("{id}: unexpected reader error: {error}"),
                    }),
                }
            })
            .collect();

        assert_eq!(observed, case.reads, "{id}");
        assert_eq!(reader.remaining, case.file_remaining, "{id}");
        assert_eq!(
            work.as_ref().map(|work| work.decoded.get()),
            case.aggregate_remaining,
            "{id}"
        );
    }
}
