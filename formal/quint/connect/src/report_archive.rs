use hoimin_cli::progress::{InputReport, read_report};
use proptest::prelude::*;
use quint_connect::runner::{self, RunConfig};
use quint_connect::{Driver, Result, State, Step, switch};
use serde::Deserialize;

const JSONL: &[u8] =
    include_bytes!("../../../../crates/hoimin-cli/tests/golden/events/schema-v10-current.jsonl");

fn compressed(jsonl: &[u8]) -> Vec<u8> {
    zstd::stream::encode_all(jsonl, 3).unwrap()
}

fn fixture(index: u8) -> Vec<u8> {
    match index {
        0 => compressed(JSONL),
        1 => JSONL.to_vec(),
        2 => {
            let (left, right) = JSONL.split_at(JSONL.len() / 2);
            [compressed(left), compressed(right)].concat()
        }
        3 => [compressed(JSONL), vec![0x28, 0xb5, 0x2f, 0xfd]].concat(),
        4 => [compressed(JSONL), vec![0x28, 0xb5, 0x2f, 0xfd, 0, 0x70]].concat(),
        5 => compressed(b"invalid JSONL\n"),
        6 => {
            let text = std::str::from_utf8(JSONL).unwrap();
            compressed(
                text.replace("\"complete\":true", "\"complete\":false")
                    .replace("\"exit_code\":0", "\"exit_code\":4")
                    .as_bytes(),
            )
        }
        other => panic!("unknown model fixture {other}"),
    }
}

struct Bridge {
    directory: tempfile::TempDir,
    verdict: u8,
    skip_read: bool,
}

#[derive(Debug, Deserialize, PartialEq, Eq)]
struct Snapshot(u8);

impl Driver for Bridge {
    type State = Snapshot;

    fn config() -> quint_connect::Config {
        quint_connect::Config {
            state: &["verdict"],
            nondet: &["dispatch"],
        }
    }

    fn step(&mut self, step: &Step) -> Result {
        let path = self.directory.path().join("report.jsonl");
        switch!(step {
            Init => { self.verdict = 0; },
            Prepare(index:u8) => { std::fs::write(&path, fixture(index))?; },
            Advance => {},
            ReadArchive => {
                if !self.skip_read {
                    self.verdict = match read_report(&path) {
                        Ok(InputReport::Usable(_)) => 1,
                        Ok(InputReport::Unusable { .. }) => 2,
                        Err(_) => 3,
                    };
                }
            }
        })
    }
}

impl State<Bridge> for Snapshot {
    fn from_driver(driver: &Bridge) -> Result<Self> {
        Ok(Self(driver.verdict))
    }

    fn from_spec(value: itf::Value) -> Result<Self> {
        Ok(Self(u8::deserialize(value)?))
    }
}

fn replay(seed: u32, step: &str, skip_read: bool) -> Result {
    runner::run_test(
        Bridge {
            directory: tempfile::tempdir()?,
            verdict: 0,
            skip_read,
        },
        runner::Config {
            test_name: format!("report-archive seed={seed} step={step}"),
            gen_config: RunConfig {
                spec: format!(
                    "{}/../report_archive_connect.qnt",
                    env!("CARGO_MANIFEST_DIR")
                ),
                main: Some("ReportArchiveConnect".into()),
                init: None,
                step: Some(step.into()),
                max_samples: Some(4),
                max_steps: Some(12),
                seed: seed.to_string(),
            },
        },
    )
}

#[rstest::rstest]
#[case::concatenated_frames("concatenatedStep")]
#[case::bad_tail("corruptTailStep")]
#[case::oversized_later_window("laterWindowStep")]
fn generated_report_history_matches_the_public_reader(#[case] step: &str) {
    // Arrange.
    let seed = 1172;

    // Act.
    let result = replay(seed, step, false);

    // Assert.
    assert!(result.is_ok(), "{result:?}");
}

#[test]
fn generated_report_history_detects_a_skipped_read() {
    // Arrange.
    let seed = 1172;

    // Act.
    let error = replay(seed, "concatenatedStep", true).unwrap_err();

    // Assert.
    assert!(
        error.to_string().contains("State invariant failed"),
        "{error:#}"
    );
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 8, max_shrink_iters: 16, ..ProptestConfig::default() })]
    #[test]
    fn generated_archive_seeds_match_the_public_reader(seed in any::<u32>()) {
        // Arrange.
        let schedule = "step";

        // Act.
        let result = replay(seed, schedule, false);

        // Assert.
        prop_assert!(result.is_ok(), "{result:?}");
    }
}
