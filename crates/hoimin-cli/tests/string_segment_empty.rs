#![cfg_attr(coverage_nightly, feature(coverage_attribute))]
#[path = "support/collecting_writer.rs"]
mod collecting_writer;
#[path = "support/jsonl_report.rs"]
mod jsonl_report;
use collecting_writer::CollectingWriter;

#[path = "support/encoded_source.rs"]
mod encoded_source;

use std::{ffi::OsString, path::PathBuf};

fn python() -> PathBuf {
    std::env::var_os("HOIMIN_OPERATOR_TEST_PYTHON").map_or_else(
        || {
            PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .join("../..")
                .join(if cfg!(windows) {
                    ".venv/Scripts/python.exe"
                } else {
                    ".venv/bin/python"
                })
        },
        PathBuf::from,
    )
}

async fn cli(arguments: Vec<OsString>) -> serde_json::Value {
    let stdout = CollectingWriter::default();
    let stderr = CollectingWriter::default();
    let code = hoimin_cli::run_with_writers(arguments, stdout.clone(), stderr.clone()).await;
    assert!(
        code == 0,
        "exit={code}: {}",
        String::from_utf8_lossy(&stderr.snapshot())
    );
    jsonl_report::from_slice(&stdout.snapshot()).unwrap()
}

async fn plan(root: &std::path::Path, selection: &[&str], test: &str) -> serde_json::Value {
    let mut args: Vec<OsString> = ["hoimin", "plan", "--root"]
        .into_iter()
        .map(Into::into)
        .collect();
    args.push(root.as_os_str().to_owned());
    args.extend(selection.iter().map(OsString::from));
    args.extend(
        [
            "--file",
            "subject.py",
            "--min-free-space",
            "1B",
            "--baseline-timeout",
            "10000",
            "--mutant-timeout",
            "10000",
            "--total-timeout",
            "30000",
            "--allow-best-effort-memory",
            "--",
        ]
        .into_iter()
        .map(OsString::from),
    );
    args.extend([
        python().into_os_string(),
        "-B".into(),
        "-c".into(),
        test.into(),
    ]);
    cli(args).await
}

fn mutated(source: &str, candidate: &serde_json::Value) -> String {
    let start = usize::try_from(candidate["span"]["start"].as_u64().unwrap()).unwrap();
    let length = usize::try_from(candidate["span"]["length"].as_u64().unwrap()).unwrap();
    assert_eq!(
        &source[start..start + length],
        candidate["original"].as_str().unwrap()
    );
    let mut result = source.to_owned();
    result.replace_range(
        start..start + length,
        candidate["replacement"].as_str().unwrap(),
    );
    result
}

async fn execute(source: &str, assertion: &str) {
    let mut child = tokio::process::Command::new(python());
    child.kill_on_drop(true).args([
        "-B", "-c",
        "import sys; assert sys.version_info[:2]in ((3, 14), (3, 15)); ns={}; exec(compile(sys.argv[1],'<mutant>','exec'),ns); exec(sys.argv[2],ns)",
        source, assertion,
    ]);
    let output = tokio::time::timeout(std::time::Duration::from_secs(15), child.output())
        .await
        .unwrap()
        .unwrap();
    assert!(
        output.status.success(),
        "{source}\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

#[tokio::test]
async fn segments_are_enabled_by_default() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(
        root.path().join("subject.py"),
        "value = f'prefix:{x}:suffix'\n",
    )
    .unwrap();
    let doc = plan(root.path(), &[], "pass").await;
    let segments: Vec<_> = doc["candidates"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|c| c["operator"] == "string_segment_empty")
        .collect();
    assert_eq!(segments.len(), 2);
    assert_eq!(segments[0]["original"], "prefix:");
    assert_eq!(segments[0]["replacement"], "");
}

#[rstest::rstest]
#[case::explicit_exclusion(vec!["--exclude-operators", "string_segment_empty"])]
#[case::another_operator_selected(vec!["--operators", "string_literal_empty"])]
#[tokio::test]
async fn segments_are_absent_when_not_selected(#[case] selection: Vec<&str>) {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(
        root.path().join("subject.py"),
        "value = f'prefix:{x}:suffix'\n",
    )
    .unwrap();

    let doc = plan(root.path(), &selection, "pass").await;

    assert!(
        doc["candidates"]
            .as_array()
            .unwrap()
            .iter()
            .all(|candidate| candidate["operator"] != "string_segment_empty")
    );
}

#[rstest::rstest]
#[case::f_prefix_mark_1_suffix_mark_2_1(
    "f'prefix:{mark(1)}:suffix{mark(2)}'",
    "prefix:",
    "1:suffix2",
    "[1,2]"
)]
#[case::f_mark_1_suffix_2("f'{mark(1)}:suffix'", ":suffix", "1", "[1]")]
#[case::fr_mark_1_suffix_3("fr'\\n{{前}}{mark(1)}:suffix'", "\\n{{前}}", "1:suffix", "[1]")]
#[case::f_mark_1_4("f'''前\\n{mark(1)}後'''", "前\\n", "1後", "[1]")]
#[case::f_n_snowman_mark_1_5("f'\\N{SNOWMAN}{{}}{mark(1)}'", "\\N{SNOWMAN}{{}}", "1", "[1]")]
#[case::f_prefix_mark_1_r_mark_2_6("f'prefix:{mark(1)!r:>{mark(2)}}'", "prefix:", " 1", "[1,2]")]
#[case::f_prefix_mark_1_suffix_7(
    "f'prefix:{mark(1)=}:suffix'",
    "prefix:",
    "mark(1)=1:suffix",
    "[1]"
)]
#[case::f_mark_1_suffix_8("f'{mark(1)=}:suffix'", ":suffix", "mark(1)=1", "[1]")]
#[case::f_mark_1_9("f'{{{mark(1)}}}'", "{{", "1}", "[1]")]
#[case::f_mark_1_10("f'{mark(1)}{{}}'", "{{}}", "1", "[1]")]
#[case::f_11("f'\\\"{mark(1)}'", "\\\"", "1", "[1]")]
#[case::f_mark_1_suffix_12("f'\\\n{mark(1)}:suffix'", ":suffix", "1", "[1]")]
#[case::prefix_f_mark_1_suffix_13("'prefix' f'{mark(1)}:suffix'", "'prefix'", "1:suffix", "[1]")]
#[tokio::test]
async fn segments_keep_interpolation_evaluation_and_formatting(
    #[case] expression: &str,
    #[case] original: &str,
    #[case] expected: &str,
    #[case] events: &str,
) {
    let prelude = "events=[]\ndef mark(x):\n events.append(x)\n return x\n";

    let root = tempfile::tempdir().unwrap();
    let source = format!("{prelude}result = {expression}\n");
    std::fs::write(root.path().join("subject.py"), &source).unwrap();

    let doc = plan(
        root.path(),
        &["--operators", "string_segment_empty"],
        "pass",
    )
    .await;
    let candidates = doc["candidates"].as_array().unwrap();

    let selected = candidates
        .iter()
        .find(|candidate| candidate["original"] == original)
        .unwrap_or_else(|| panic!("{expression}: {doc}"));
    execute(
        &mutated(&source, selected),
        &format!(
            "assert result == {}, repr(result); assert events == {events}, events",
            serde_json::to_string(expected).unwrap()
        ),
    )
    .await;
    assert_eq!(
        doc["candidates"],
        plan(
            root.path(),
            &["--operators", "string_segment_empty"],
            "pass"
        )
        .await["candidates"]
    );
}

#[rstest::rstest]
#[case::r_prefix_suffix_1("'' r'prefix' 'suffix'", "result", "suffix")]
#[case::prefix_keep_suffix_2("('prefix' # keep\n 'suffix')", "# keep", "suffix")]
#[case::u_3("u'前' '''後'''", "result", "後")]
#[case::prefix_suffix_4("'\\\n' 'prefix' 'suffix'", "result", "suffix")]
#[tokio::test]
async fn segments_empty_one_nonempty_concat_piece_and_keep_comments(
    #[case] expression: &str,
    #[case] preserved_fragment: &str,
    #[case] expected_result: &str,
) {
    let root = tempfile::tempdir().unwrap();
    let source = format!("result = {expression}\n");
    std::fs::write(root.path().join("subject.py"), &source).unwrap();

    let doc = plan(
        root.path(),
        &["--operators", "string_segment_empty"],
        "pass",
    )
    .await;
    let candidates = doc["candidates"].as_array().unwrap();

    assert_eq!(candidates.len(), 2, "{doc}");
    let result = mutated(&source, &candidates[0]);
    assert!(result.contains(preserved_fragment));
    execute(
        &result,
        &format!(
            "assert result == {}",
            serde_json::to_string(expected_result).unwrap()
        ),
    )
    .await;
}

#[rstest::rstest]
#[case::prefix_1("'prefix'\"suffix\"", "suffix")]
#[case::prefix_2("'prefix'\"\"\"suffix\"\"\"", "suffix")]
#[case::prefix_suffix_3("'prefix''suffix'", "suffix")]
#[case::input_4("\"\"'prefix'", "")]
#[case::input_5("''\"prefix\"'suffix'", "suffix")]
#[case::f_prefix_suffix_6("f'prefix''suffix'", "suffix")]
#[case::rf_prefix_7("rf'prefix'\"suffix\"", "suffix")]
#[case::f_prefix_8("f'''prefix'''\"\"\"suffix\"\"\"", "suffix")]
#[case::prefix_f_1_9("'prefix'f'{1}'", "1")]
#[case::f_prefix_suffix_10("''f'prefix''suffix'", "suffix")]
#[tokio::test]
async fn segment_emptying_keeps_adjacent_quote_token_boundaries(
    #[case] expression: &str,
    #[case] expected_result: &str,
) {
    let root = tempfile::tempdir().unwrap();
    let source = format!("result={expression}\n");
    execute(&source, "assert isinstance(result, str)").await;
    std::fs::write(root.path().join("subject.py"), &source).unwrap();

    let doc = plan(
        root.path(),
        &["--operators", "string_segment_empty"],
        "pass",
    )
    .await;
    let cs = doc["candidates"].as_array().unwrap();

    assert!(!cs.is_empty(), "{doc}");
    execute(
        &mutated(&source, &cs[0]),
        &format!(
            "assert result == {}, repr(result)",
            serde_json::to_string(expected_result).unwrap()
        ),
    )
    .await;
}

#[rstest::rstest]
#[case::prefix_1("'prefix'\"suffix\"")]
#[case::prefix_2("'prefix'\"\"\"suffix\"\"\"")]
#[case::prefix_suffix_3("'prefix''suffix'")]
#[case::input_4("\"\"'prefix'")]
#[case::input_5("''\"prefix\"'suffix'")]
#[case::f_prefix_suffix_6("f'prefix''suffix'")]
#[case::rf_prefix_7("rf'prefix'\"suffix\"")]
#[case::f_prefix_8("f'''prefix'''\"\"\"suffix\"\"\"")]
#[case::prefix_f_1_9("'prefix'f'{1}'")]
#[case::f_prefix_suffix_10("''f'prefix''suffix'")]
#[tokio::test]
async fn segment_emptying_keeps_bare_adjacent_quote_token_boundaries(#[case] expression: &str) {
    let root = tempfile::tempdir().unwrap();
    // The same token spellings must also remain valid as a bare expression.
    let bare = format!("{expression}\n");
    // Ordinary bare strings are docstrings, so use a later expression statement.
    let bare = format!("pass\n{bare}");
    std::fs::write(root.path().join("subject.py"), &bare).unwrap();
    let doc = plan(
        root.path(),
        &["--operators", "string_segment_empty"],
        "pass",
    )
    .await;
    execute(&mutated(&bare, &doc["candidates"][0]), "pass").await;
}

#[tokio::test]
async fn segments_exclude_non_runtime_roles_and_interpolation_contents() {
    let root = tempfile::tempdir().unwrap();
    let source = r#""module" "docstring"
from typing import TypeAlias
Alias: TypeAlias = "Type" "Name"
type Other = "Type" "Name"
annotation: "Type" "Name"
empty = '' ''
plain = 'single'
data = b'prefix' b'suffix'
template = t'prefix:{value}'
nested = f'{f"inner:{value}"}'
spec = f'{value:{f"inner:{width}"}}'
debug = f'{value=}'
def f(arg: "Type" "Name") -> "Type" "Name":
    "function" "docstring"
    match arg:
        case "pattern" "text": pass
class C:
    "class" "docstring"
"#;
    std::fs::write(root.path().join("subject.py"), source).unwrap();
    assert_eq!(
        plan(
            root.path(),
            &["--operators", "string_segment_empty"],
            "pass"
        )
        .await["candidates"]
            .as_array()
            .unwrap(),
        &Vec::<serde_json::Value>::new()
    );
}

#[tokio::test]
async fn segments_preserve_conversion_and_dynamic_format_call_order() {
    let root = tempfile::tempdir().unwrap();
    let source = r"events=[]
class Value:
    def __repr__(self):
        events.append('repr')
        return 'é'
    def __str__(self):
        events.append('str')
        return 'é'
    def __format__(self, spec):
        events.append(('format', spec))
        return 'formatted'
def value():
    events.append('value')
    return Value()
def width():
    events.append('width')
    return 4
result = f'prefix:{value()!r:>{width()}}/{value()!s}/{value()!a}/{value():>{width()}}'
";
    std::fs::write(root.path().join("subject.py"), source).unwrap();
    let doc = plan(
        root.path(),
        &["--operators", "string_segment_empty"],
        "pass",
    )
    .await;
    let cs = doc["candidates"].as_array().unwrap();
    assert_eq!(cs.len(), 4);
    execute(&mutated(source, &cs[0]), r"assert result == '   é/é/\\xe9/formatted', repr(result)
assert events == ['value', 'repr', 'width', 'value', 'str', 'value', 'repr', 'value', 'width', ('format', '>4')], events").await;
}

#[rstest::rstest]
#[case::f_prefix_1_1_from_subject_import_state_assert_state_prefix_1_1(
    "f'prefix:{1}'",
    "from subject import state; assert state() == 'prefix:1'",
    "killed"
)]
#[case::f_prefix_1_1_from_subject_import_state_assert_state_endswith_1_2(
    "f'prefix:{1}'",
    "from subject import state; assert state().endswith('1')",
    "survived"
)]
#[case::prefix_1_2_from_subject_import_state_assert_state_prefix_1_1(
    "'prefix:' '1'",
    "from subject import state; assert state() == 'prefix:1'",
    "killed"
)]
#[case::prefix_1_2_from_subject_import_state_assert_state_endswith_1_2(
    "'prefix:' '1'",
    "from subject import state; assert state().endswith('1')",
    "survived"
)]
#[tokio::test]
async fn segment_saved_plans_distinguish_strong_and_weak_assertions(
    #[case] expression: &str,
    #[case] test: &str,
    #[case] outcome: &str,
) {
    let root = tempfile::tempdir().unwrap();
    let source = format!("def state():\n return {expression}\n");
    std::fs::write(root.path().join("subject.py"), &source).unwrap();
    let doc = plan(root.path(), &["--operators", "string_segment_empty"], test).await;
    let path = root.path().join("plan.json");
    std::fs::write(&path, serde_json::to_vec(&doc).unwrap()).unwrap();

    let report = cli(vec![
        "hoimin".into(),
        "verify".into(),
        path.into_os_string(),
        "--top".into(),
        "1".into(),
    ])
    .await;

    assert_eq!(report["baseline"]["termination"]["Exit"], 0);
    assert_eq!(report["summary"]["counts"][outcome], 1);
    assert_eq!(
        std::fs::read_to_string(root.path().join("subject.py")).unwrap(),
        source
    );
}

#[rstest::rstest]
#[case::lf_utf8("\n", &encoded_source::ENCODINGS[0])]
#[case::lf_bom("\n", &encoded_source::ENCODINGS[1])]
#[case::lf_latin1("\n", &encoded_source::ENCODINGS[2])]
#[case::crlf_utf8("\r\n", &encoded_source::ENCODINGS[0])]
#[case::crlf_bom("\r\n", &encoded_source::ENCODINGS[1])]
#[case::crlf_latin1("\r\n", &encoded_source::ENCODINGS[2])]
#[case::cr_utf8("\r", &encoded_source::ENCODINGS[0])]
#[case::cr_bom("\r", &encoded_source::ENCODINGS[1])]
#[case::cr_latin1("\r", &encoded_source::ENCODINGS[2])]
#[tokio::test]
async fn segment_spans_use_original_encoding_and_newlines(
    #[case] newline: &str,
    #[case] encoding: &encoded_source::SourceEncoding,
) {
    let root = tempfile::tempdir().unwrap();
    let encoding_name = encoding.name;
    let text = format!(
        "# coding: {}{newline}# é{newline}value=1{newline}result=f'é{{value}}:suffix'{newline}",
        encoding.cookie
    );
    let mut bytes = encoding.source(&text);
    std::fs::write(root.path().join("subject.py"), &bytes).unwrap();

    let doc = plan(
        root.path(),
        &["--operators", "string_segment_empty"],
        "pass",
    )
    .await;
    let cs = doc["candidates"].as_array().unwrap();

    assert_eq!(cs.len(), 2, "{encoding_name} {newline:?}: {doc}");
    let start = usize::try_from(cs[0]["span"]["start"].as_u64().unwrap()).unwrap();
    let len = usize::try_from(cs[0]["span"]["length"].as_u64().unwrap()).unwrap();
    assert_eq!(&bytes[start..start + len], (encoding.encode)("é"));
    bytes.drain(start..start + len);
    let code = format!(
        "import json; ns={{}}; exec(compile(bytes(json.loads({})), '<encoded>', 'exec'),ns); assert ns['result']=='1:suffix'",
        serde_json::to_string(&serde_json::to_string(&bytes).unwrap()).unwrap()
    );
    execute("", &code).await;
}

#[rstest::rstest]
#[case::invalid_offset(|_: &std::path::Path, document: &mut serde_json::Value| document["candidates"][0]["span"]["start"]=0.into(), "plan.candidate.invalid")]
#[case::changed_source(|root: &std::path::Path, _: &mut serde_json::Value| std::fs::write(root.join("subject.py"),"result=f'changed:{1}'\n").unwrap(), "plan.source.changed")]
#[tokio::test]
async fn segment_plan_rejects_changed_source_and_invalid_offsets(
    #[case] invalidate: fn(&std::path::Path, &mut serde_json::Value),
    #[case] expected_error: &str,
) {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("subject.py"), "result=f'prefix:{1}'\n").unwrap();
    let mut doc = plan(
        root.path(),
        &["--operators", "string_segment_empty"],
        "pass",
    )
    .await;
    invalidate(root.path(), &mut doc);
    let path = root.path().join("plan.json");
    std::fs::write(&path, serde_json::to_vec(&doc).unwrap()).unwrap();
    let stdout = CollectingWriter::default();
    let stderr = CollectingWriter::default();
    let code = hoimin_cli::run_with_writers(
        vec![
            "hoimin".into(),
            "verify".into(),
            path.into_os_string(),
            "--top".into(),
            "1".into(),
        ],
        stdout.clone(),
        stderr.clone(),
    )
    .await;
    assert_eq!(code, 2, "{}", String::from_utf8_lossy(&stderr.snapshot()));
    assert!(String::from_utf8_lossy(&stderr.snapshot()).contains(expected_error));
}

#[rstest::rstest]
#[case::empty_bytes(
    "bytes_literal_empty",
    "value = (b'left' # keep\n rb'right')",
    "b\"\" # keep\n b\"\"",
    "assert type(value) is bytes and value == b'leftright'",
    "assert type(value) is bytes and value == b''"
)]
#[case::float_next(
    "float_literal_neighbor",
    "value = -1.0",
    "(-9.999999999999999e-1)",
    "assert type(value) is float and value == -1.0",
    "import math; assert type(value) is float and value == math.nextafter(-1.0, math.inf)"
)]
#[case::large_integer(
    "integer_literal_neighbor",
    "value = -0x1_00000000_00000000",
    "(-0x10000000000000001)",
    "assert type(value) is int and value == -(2**64)",
    "assert type(value) is int and value == -(2**64)-1"
)]
#[case::ascii_conversion(
    "fstring_conversion_swap",
    "value = f'{chr(233)!r}'",
    "a",
    "assert value == repr(chr(233))",
    "assert value == ascii(chr(233)) and value != repr(chr(233))"
)]
#[case::format_removal(
    "fstring_format_spec_remove",
    "events = []\ndef width():\n events.append('width')\n return 5\nvalue = f'{2:>{width()}}'",
    ":{\"\" if True else ((width()),)}",
    "assert value == '    2' and events == ['width']",
    "assert value == '2' and events == []"
)]
#[case::format_removal_keeps_closure(
    "fstring_format_spec_remove",
    "def outer():\n x = 4\n def inner():\n  result = f'{1:{x}}'\n  return result, 'x' in locals()\n return inner()\nvalue = outer()",
    ":{\"\" if True else ((x),)}",
    "assert value == ('   1', True)",
    "assert value == ('1', True)"
)]
#[case::format_removal_keeps_super_class_cell(
    "fstring_format_spec_remove",
    "class Parent:\n def width(self): return 4\nclass Child(Parent):\n def render(self):\n  result = f'{1:>{super().width()}}'\n  return result, '__class__' in locals()\nvalue = Child().render()",
    ":{\"\" if True else ((super().width()),)}",
    "assert value == ('   1', True)",
    "assert value == ('1', True)"
)]
#[case::format_removal_activates_debug_repr(
    "fstring_format_spec_remove",
    "class Item:\n def __repr__(self): return 'repr'\n def __format__(self, spec): return spec\nitem = Item()\nwidth = '>3'\nvalue = f'{item=:{width}}'",
    "!r:{\"\" if True else ((width),)}",
    "assert value == 'item=>3'",
    "assert value == 'item=repr'"
)]
#[case::format_width(
    "fstring_format_value_neighbor",
    "value = f'{2:>4d}'",
    "5",
    "assert value == '   2'",
    "assert value == '    2'"
)]
#[case::format_precision(
    "fstring_format_value_neighbor",
    "width = 8\nvalue = f'{1.25:0{width}.2f}'",
    "1",
    "assert value == '00001.25'",
    "assert value == '000001.2'"
)]
#[tokio::test]
async fn literal_edits_change_the_observed_value(
    #[case] operator: &str,
    #[case] source: &str,
    #[case] replacement: &str,
    #[case] baseline: &str,
    #[case] expected: &str,
) {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("subject.py"), source).unwrap();

    let doc = plan(root.path(), &["--operators", operator], "pass").await;
    let candidates: Vec<_> = doc["candidates"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|candidate| candidate["replacement"] == replacement)
        .collect();
    assert_eq!(candidates.len(), 1, "{source}: {doc}");
    execute(source, baseline).await;
    execute(&mutated(source, candidates[0]), expected).await;
}

#[tokio::test]
async fn added_decimal_digit_stays_within_cpython_compilation_limits() {
    let root = tempfile::tempdir().unwrap();
    let source = format!("value = {}\n", "9".repeat(4300));
    std::fs::write(root.path().join("subject.py"), &source).unwrap();

    let doc = plan(
        root.path(),
        &["--operators", "integer_literal_neighbor"],
        "pass",
    )
    .await;
    let candidates = doc["candidates"].as_array().unwrap();
    assert_eq!(candidates.len(), 2);
    let original = "assert value == 10**4300 - 1";
    let incremented = "assert value == 10**4300";
    execute(&source, original).await;
    execute(&mutated(&source, &candidates[1]), incremented).await;
}
