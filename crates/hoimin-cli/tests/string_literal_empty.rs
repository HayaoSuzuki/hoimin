#![cfg_attr(coverage_nightly, feature(coverage_attribute))]
#[path = "support/collecting_writer.rs"]
mod collecting_writer;
#[path = "support/jsonl_report.rs"]
mod jsonl_report;
use collecting_writer::CollectingWriter;

#[path = "support/encoded_source.rs"]
mod encoded_source;

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::time::Duration;

fn python() -> PathBuf {
    std::env::var_os("HOIMIN_OPERATOR_TEST_PYTHON").map_or_else(
        || {
            let root = Path::new(env!("CARGO_MANIFEST_DIR"))
                .parent()
                .unwrap()
                .parent()
                .unwrap();
            root.join(if cfg!(windows) {
                ".venv/Scripts/python.exe"
            } else {
                ".venv/bin/python"
            })
        },
        PathBuf::from,
    )
}

async fn compile(source: &str) {
    let output = tokio::time::timeout(
        Duration::from_secs(15),
        tokio::process::Command::new(python())
            .args([
                "-c",
                "import sys; assert sys.version_info[:2] in ((3, 14), (3, 15)), sys.version; compile(sys.argv[1], '<neighbor>', 'exec')",
                source,
            ])
            .kill_on_drop(true)
            .output(),
    )
    .await
    .expect("CPython compiler deadline")
    .expect("CPython 3.14 or 3.15; set HOIMIN_OPERATOR_TEST_PYTHON to its executable");
    assert!(
        output.status.success(),
        "{source}\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

async fn cli(args: Vec<OsString>) -> (i32, serde_json::Value) {
    let stdout = CollectingWriter::default();
    let stderr = CollectingWriter::default();
    let code = hoimin_cli::run_with_writers(args, stdout.clone(), stderr.clone()).await;
    assert!(
        code == 0,
        "exit={code}, stderr={}",
        String::from_utf8_lossy(&stderr.snapshot())
    );
    (
        code,
        jsonl_report::from_slice(&stdout.snapshot()).expect("one JSON document"),
    )
}

async fn plan(root: &Path, operators: &str, test: &str) -> serde_json::Value {
    let args = [
        OsString::from("hoimin"),
        "plan".into(),
        "--root".into(),
        root.as_os_str().to_owned(),
        "--file".into(),
        "subject.py".into(),
        "--operators".into(),
        operators.into(),
        "--min-free-space".into(),
        "1B".into(),
        "--baseline-timeout".into(),
        "10000".into(),
        "--mutant-timeout".into(),
        "10000".into(),
        "--total-timeout".into(),
        "30000".into(),
        "--allow-best-effort-memory".into(),
        "--".into(),
        python().into_os_string(),
        "-B".into(),
        "-c".into(),
        test.into(),
    ];
    let (code, document) = cli(args.into()).await;
    assert_eq!(code, 0);
    document
}

#[rstest::rstest]
#[case::ready_1("'ready'")]
#[case::input_2("\"ready\"")]
#[case::r_3("r'\\n'")]
#[case::u_4("u'é前'")]
#[case::line1_line2_5("'''line1\nline2'''")]
#[case::u2603_6("'\\u2603'")]
#[case::ud800_7("'\\ud800'")]
#[tokio::test]
async fn string_empty_changes_complete_nonempty_literal_tokens(#[case] literal: &str) {
    let root = tempfile::tempdir().unwrap();
    let source = format!("é='outside'\ndef f():\n    return {literal}\n");
    std::fs::write(root.path().join("subject.py"), &source).unwrap();

    let doc = plan(root.path(), "string_literal_empty", "pass").await;
    let cs = doc["candidates"].as_array().unwrap();

    assert_eq!(cs.len(), 2, "{doc}");
    let c = cs.iter().find(|c| c["symbol"] == "f").unwrap();
    assert_eq!(c["original"], literal);
    assert_eq!(c["replacement"], "\"\"");
    let start = usize::try_from(c["span"]["start"].as_u64().unwrap()).unwrap();
    let end = start + usize::try_from(c["span"]["length"].as_u64().unwrap()).unwrap();
    let mut mutant = source.clone();
    mutant.replace_range(start..end, "\"\"");
    compile(&mutant).await;

    let output = tokio::process::Command::new(python())
        .args([
            "-c",
            "import sys;ns={};exec(sys.argv[1],ns);assert ns['f']()==''",
            &mutant,
        ])
        .output()
        .await
        .unwrap();

    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        doc["candidates"],
        plan(root.path(), "string_literal_empty", "pass").await["candidates"]
    );
}

#[tokio::test]
async fn string_empty_distinguishes_runtime_roles() {
    let source = concat!(
        "'module doc'\nfrom typing import Literal, TypeAlias as TA\nimport typing as ty\n",
        "type Modern = Literal['modern']\nOld: TA = Literal['old']\nOther: ty.TypeAlias = 'Forward'\nQuoted: 'TA' = Literal['quoted alias']\nParen: '(TA)' = 'str'\nQualified: '(ty . TypeAlias)' = 'str'\n",
        "x: Literal['annotation'] = 'value'\n",
        "'ordinary module expression'\n",
        "class C:\n    'class doc'\n    'ordinary class expression'\n",
        "    def f(self, x: 'Forward' = 'default') -> Literal['return annotation']:\n",
        "        'function doc'\n        'ordinary function expression'\n",
        "        if x:\n            'not a docstring'\n",
        "        print('message', end='end')\n        return 'ready'\n",
        "match x:\n    case 'pattern' if x == 'guard': pass\n",
        "empty = ''; raw_empty = r''; triple_empty = ''''''\n",
        "binary=b'bytes'; formatted=f\"{'field'}\"; template=t\"{'field'}\"\n",
        "joined='a' 'b'\n"
    );
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("subject.py"), source).unwrap();
    let doc = plan(root.path(), "string_literal_empty", "pass").await;
    let mut actual: Vec<_> = doc["candidates"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["original"].as_str().unwrap())
        .collect();
    actual.sort_unstable();
    let mut expected = vec![
        "'value'",
        "'guard'",
        "'ordinary module expression'",
        "'ordinary class expression'",
        "'default'",
        "'ordinary function expression'",
        "'not a docstring'",
        "'message'",
        "'end'",
        "'ready'",
    ];
    expected.sort_unstable();
    assert_eq!(actual, expected, "{doc}");
    for c in doc["candidates"].as_array().unwrap() {
        let start = usize::try_from(c["span"]["start"].as_u64().unwrap()).unwrap();
        let end = start + usize::try_from(c["span"]["length"].as_u64().unwrap()).unwrap();
        let mut mutant = source.to_owned();
        mutant.replace_range(start..end, "\"\"");
        compile(&mutant).await;
    }
}

#[rstest::rstest]
#[case::from_subject_import_state_assert_isinstance_state_str_1(
    "from subject import state;assert isinstance(state(),str)",
    0,
    1
)]
#[case::from_subject_import_state_assert_state_ready_2(
    "from subject import state;assert state()=='ready'",
    1,
    0
)]
#[tokio::test]
async fn string_empty_saved_plan_requires_content_observation(
    #[case] test: &str,
    #[case] killed: usize,
    #[case] survived: usize,
) {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(
        root.path().join("subject.py"),
        "def state():\n    return 'ready'\n",
    )
    .unwrap();
    let doc = plan(root.path(), "string_literal_empty", test).await;
    let manifest = root.path().join("plan.json");
    std::fs::write(&manifest, serde_json::to_vec(&doc).unwrap()).unwrap();

    let (_, report) = cli(vec![
        "hoimin".into(),
        "verify".into(),
        manifest.into_os_string(),
        "--top".into(),
        "1".into(),
    ])
    .await;

    assert_eq!(report["baseline"]["termination"]["Exit"], 0);
    assert_eq!(report["summary"]["counts"]["killed"], killed);
    assert_eq!(report["summary"]["counts"]["survived"], survived);
}

#[tokio::test]
async fn escaped_newline_has_an_empty_decoded_string_value() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("subject.py"), "x='\\\n'\n").unwrap();
    assert_eq!(
        plan(root.path(), "string_literal_empty", "pass").await["candidates"]
            .as_array()
            .unwrap(),
        &Vec::<serde_json::Value>::new()
    );
}

#[rstest::rstest]
#[case::utf8_lf("\n", &encoded_source::ENCODINGS[0])]
#[case::utf8_crlf("\r\n", &encoded_source::ENCODINGS[0])]
#[case::utf8_cr("\r", &encoded_source::ENCODINGS[0])]
#[case::bom_lf("\n", &encoded_source::ENCODINGS[1])]
#[case::bom_crlf("\r\n", &encoded_source::ENCODINGS[1])]
#[case::bom_cr("\r", &encoded_source::ENCODINGS[1])]
#[case::latin1_lf("\n", &encoded_source::ENCODINGS[2])]
#[case::latin1_crlf("\r\n", &encoded_source::ENCODINGS[2])]
#[case::latin1_cr("\r", &encoded_source::ENCODINGS[2])]
#[tokio::test]
async fn string_empty_uses_decoded_value_and_exact_encoded_occurrence(
    #[case] newline: &str,
    #[case] encoding: &encoded_source::SourceEncoding,
    #[values(0usize, 1usize)] occurrence: usize,
) {
    let root = tempfile::tempdir().unwrap();
    let encoding_name = encoding.name;
    let text = format!(
        "# coding: {}{newline}# é{newline}first='same'; second='same'{newline}",
        encoding.cookie
    );
    let bytes = encoding.source(&text);
    std::fs::write(root.path().join("subject.py"), &bytes).unwrap();

    let doc = plan(root.path(), "string_literal_empty", "pass").await;
    let candidates = doc["candidates"].as_array().unwrap();

    assert_eq!(candidates.len(), 2, "{encoding_name} {newline:?}");
    let candidate = &candidates[occurrence];
    let start = usize::try_from(candidate["span"]["start"].as_u64().unwrap()).unwrap();
    let end = start + usize::try_from(candidate["span"]["length"].as_u64().unwrap()).unwrap();
    let mut mutant = bytes.clone();
    mutant.splice(start..end, b"\"\"".iter().copied());
    let encoded_mutant = serde_json::to_string(&mutant).unwrap();

    let output = tokio::process::Command::new(python()).args(["-c", "import json,sys;ns={};exec(compile(bytes(json.loads(sys.argv[1])),'<encoded>','exec'),ns);assert sorted([ns['first'],ns['second']])==['','same']", &encoded_mutant]).output().await.unwrap();

    assert_ne!(
        candidates[0]["span"]["start"],
        candidates[1]["span"]["start"]
    );
    assert_eq!(&bytes[start..end], b"'same'");
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}
