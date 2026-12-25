use std::fmt::Write;

use super::*;
use crate::environment_config::Hooks;
use crate::workspace::{CopyOptions, build_validation_manifest, selected_copy_membership};

#[derive(serde::Deserialize, Debug)]
#[serde(deny_unknown_fields)]
struct Case {
    schema: u8,
    mode: String,
    selection: String,
    reload: String,
    copy: String,
    live: String,
    outcome: String,
}

fn write_files(root: &Utf8Path, edit: &str) {
    let mut project = String::new();
    for name in ["database", "queue"] {
        write!(project,
            "[tool.hoimin.environments.{name}]\ninputs=['hook.py','seed.sql']\ncreate=['{name}']\nreset=['r']\ndestroy=['d']\n"
        ).unwrap();
    }
    match edit {
        "invalid" => project.push('['),
        "project" => project.push_str("# new\n"),
        "stable" | "hook" | "seed" | "missing" | "extra" | "excluded" | "unrelated" => {}
        _ => panic!("unknown edit {edit}"),
    }
    std::fs::write(root.join("pyproject.toml"), project).unwrap();
    for (path, value) in [
        (
            "hook.py",
            (edit != "missing").then_some(if edit == "hook" { "new" } else { "old" }),
        ),
        ("seed.sql", Some(if edit == "seed" { "new" } else { "old" })),
        ("extra.sql", (edit == "extra").then_some("new")),
        ("note.txt", (edit == "unrelated").then_some("new")),
    ] {
        let path = root.join(path);
        if let Some(bytes) = value {
            std::fs::write(path, bytes).unwrap();
        } else if path.try_exists().unwrap() {
            std::fs::remove_file(path).unwrap();
        }
    }
}

fn observe(case: &Case) -> &str {
    let dir = tempfile::tempdir().unwrap();
    let root = Utf8Path::from_path(dir.path()).unwrap();
    write_files(root, "stable");
    let config = match case.selection.as_str() {
        "plain" => input_config(root, None, &[], &[]),
        "explicit" => input_config(root, None, &["pyproject.toml"], &[]),
        name @ ("database" | "queue" | "missing") => {
            input_config(root, Some(name), &[], &["*.sql"])
        }
        name => panic!("unknown selection {name}"),
    };
    let inputs = match resolve_config(&config) {
        Ok(inputs) => inputs,
        Err(FingerprintInputError::Environment(e)) if e.contains("environments.missing") => {
            return "prepare";
        }
        Err(e) => panic!("{case:?}: {e}"),
    };
    let options = CopyOptions {
        excludes: if case.copy == "excluded" {
            vec!["hook.py".into()]
        } else {
            vec![]
        },
        ..CopyOptions::default()
    };
    let copied =
        selected_copy_membership(root, &options, inputs.iter().map(|x| x.path.as_path())).unwrap();
    let config = config.with_fingerprint_inputs(inputs);
    write_files(root, &case.reload);
    let hooks = match Hooks::for_run(&config) {
        Ok(hooks) => hooks,
        Err(e) if e.contains("changed after preparation") || e.contains("invalid TOML") => {
            return "reload";
        }
        Err(e) => panic!("{case:?}: {e}"),
    };
    if let Some(hooks) = &hooks {
        assert_eq!(
            hooks.create,
            [crate::cli::command_arg(&case.selection.clone().into())]
        );
    }
    write_files(root, &case.copy);
    let manifest = build_validation_manifest(root, &options).unwrap();
    write_files(root, &case.live);
    let live = recheck_config(&config, root);
    match recheck_manifest(root, &config, &manifest, &copied) {
        Ok(()) => {
            live.unwrap();
            if hooks.is_some() {
                &case.selection
            } else {
                "plain"
            }
        }
        Err(FingerprintInputRecheckError::RecordsChanged) if live.is_ok() => "snapshot",
        Err(FingerprintInputRecheckError::RecordsChanged) => "live",
        Err(FingerprintInputRecheckError::Resolution(FingerprintInputError::Environment(e)))
            if e.contains("invalid TOML") =>
        {
            "live"
        }
        Err(FingerprintInputRecheckError::Resolution(FingerprintInputError::NotFound(path)))
            if path == "hook.py" =>
        {
            "live"
        }
        Err(e) => panic!("{case:?}: {e}"),
    }
}

#[test]
fn selection_and_preflight_match_lean() {
    let mut seen = BTreeSet::new();
    let mut mismatches = Vec::new();
    for row in include_str!("../../../../../formal/HoiminOracle/corpus/environment-selection.jsonl")
        .lines()
    {
        let case: Case = serde_json::from_str(row).unwrap();
        assert_eq!(case.schema, 1);
        assert_eq!(case.mode, "internal-fixture");
        let actual = observe(&case);
        if actual != case.outcome {
            mismatches.push((row, actual.to_owned()));
        }
        assert!(seen.insert((case.selection, case.reload, case.copy, case.live)));
    }
    assert_eq!(seen.len(), 43);
    assert!(mismatches.is_empty(), "{mismatches:#?}");
}
