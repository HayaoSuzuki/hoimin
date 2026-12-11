use super::*;

#[derive(serde::Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum FixtureFrameKind {
    Data { bytes: usize },
    Skip,
    Dictionary,
    OversizedWindow,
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
    id: String,
    frames: Vec<FixtureFrameRun>,
    expected: ExpectedArchive,
}

#[derive(serde::Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum ExpectedHeader {
    Truncated,
    Dictionary,
    WindowLimit,
    Admitted { length: usize },
}

#[derive(serde::Deserialize)]
struct HeaderFixture {
    schema: u32,
    id: String,
    header: Vec<u8>,
    literal_block: bool,
    expected: ExpectedHeader,
}

#[derive(serde::Deserialize)]
#[serde(tag = "mode", rename_all = "kebab-case")]
enum FrameFixture {
    InternalFixture(ArchiveFixture),
    HeaderFixture(HeaderFixture),
}

#[test]
fn frame_boundaries_match_lean_fixtures() {
    let corpus =
        include_str!("../../../../../formal/HoiminOracle/corpus/report-archive-frame.jsonl");
    for line in corpus.lines() {
        match serde_json::from_str(line).unwrap() {
            FrameFixture::InternalFixture(case) => check_archive_fixture(case),
            FrameFixture::HeaderFixture(case) => check_header_fixture(case),
        }
    }
}

fn check_archive_fixture(case: ArchiveFixture) {
    // One-byte skippable payload, and a single-segment header with dictionary ID 1.
    let skippable = [0x50, 0x2a, 0x4d, 0x18, 1, 0, 0, 0, b'x'];
    let dictionary = [0x28, 0xb5, 0x2f, 0xfd, 0x21, 1, 0];
    let oversized = [0x28, 0xb5, 0x2f, 0xfd, 0, 0x69];
    let invalid = [0; 4];
    let id = &case.id;
    assert_eq!(case.schema, 1, "{id}");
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
            FixtureFrameKind::OversizedWindow => &oversized,
            FixtureFrameKind::Invalid => &invalid,
        };
        for _ in 0..run.count {
            archive.extend_from_slice(bytes);
        }
    }

    let mut reader =
        ArchiveReader::new(archive.as_slice(), archive.len() as u64, REVIEW_BYTES, None).unwrap();
    let mut decoded = Vec::new();
    let outcome = match reader.read_to_end(&mut decoded) {
        Ok(_) => "complete",
        Err(error) => {
            assert_eq!(error.kind(), io::ErrorKind::InvalidData, "{id}: {error}");
            match error.to_string().as_str() {
                "Zstandard report contains no data frame" => "no_data_frame",
                "Zstandard report frame limit exceeded" => "frame_limit",
                "Zstandard report requires a dictionary" => "dictionary",
                "Zstandard report window limit exceeded" => "window_limit",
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

fn check_header_fixture(case: HeaderFixture) {
    let id = &case.id;
    assert_eq!(case.schema, 1, "{id}");
    let mut archive = MAGIC.to_le_bytes().to_vec();
    archive.extend(case.header);
    if case.literal_block {
        // Last block, raw block type, one literal byte.
        archive.extend([9, 0, 0, b'x']);
    }
    let mut reader =
        ArchiveReader::new(archive.as_slice(), archive.len() as u64, REVIEW_BYTES, None).unwrap();

    let result = reader.next_frame();
    assert_eq!(reader.frames, 1, "{id}");
    let (kind, diagnostic) = match case.expected {
        ExpectedHeader::Admitted { length } => {
            assert!(result.is_ok(), "{id}: {result:?}");
            assert!(reader.saw_data, "{id}");
            let Frame::Header(header) = &reader.frame else {
                panic!("{id}: an admitted header must be pending decoding");
            };
            assert_eq!(header.position, 0, "{id}");
            assert_eq!(header.len, length, "{id}");
            assert_eq!(header.bytes[..length], archive[..length], "{id}");
            if case.literal_block {
                let mut decoded = Vec::new();
                reader.read_to_end(&mut decoded).unwrap();
                assert_eq!(decoded, b"x", "{id}");
            }
            return;
        }
        ExpectedHeader::Truncated => (io::ErrorKind::UnexpectedEof, None),
        ExpectedHeader::Dictionary => (
            io::ErrorKind::InvalidData,
            Some("Zstandard report requires a dictionary"),
        ),
        ExpectedHeader::WindowLimit => (
            io::ErrorKind::InvalidData,
            Some("Zstandard report window limit exceeded"),
        ),
    };
    let error = result.expect_err(id);
    assert_eq!(error.kind(), kind, "{id}: {error}");
    if let Some(diagnostic) = diagnostic {
        assert_eq!(error.to_string(), diagnostic, "{id}");
    }
    assert!(!reader.saw_data, "{id}");
    assert!(matches!(reader.frame, Frame::Boundary), "{id}");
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
