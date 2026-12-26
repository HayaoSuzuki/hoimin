//! Parse the exact bytes that participate in the plan and session fingerprint.
use std::time::Duration;

use camino::Utf8Path;
use hoimin_core::{CommandArg, FingerprintInputFile, RunConfig};

use crate::source_file::PortableFileReader;

const PROJECT: &str = "pyproject.toml";

#[derive(Debug)]
pub(crate) struct Hooks {
    pub create: Vec<CommandArg>,
    pub reset: Vec<CommandArg>,
    pub destroy: Vec<CommandArg>,
    pub timeout: Duration,
}

struct Definition {
    hooks: Hooks,
    inputs: Vec<String>,
}

struct Project {
    definition: Definition,
    record: FingerprintInputFile,
}

impl Hooks {
    pub(crate) fn for_run(config: &RunConfig) -> Result<Option<Self>, String> {
        let Some(project) = read_project(config).map_err(|e| format!("environment.config: {e}"))?
        else {
            return Ok(None);
        };
        if !config.fingerprint_inputs.contains(&project.record) {
            return Err("environment.config: pyproject.toml changed after preparation".into());
        }
        Ok(Some(project.definition.hooks))
    }
}

/// Bind the exact project bytes parsed here. Resolve declared dependencies
/// through the same portable file checks as explicit fingerprint files.
pub(crate) fn extend_inputs(
    config: &RunConfig,
    files: &mut Vec<String>,
) -> Result<Option<FingerprintInputFile>, String> {
    let Some(project) = read_project(config)? else {
        return Ok(None);
    };
    files.extend(project.definition.inputs);
    Ok(Some(project.record))
}

fn read_project(config: &RunConfig) -> Result<Option<Project>, String> {
    let Some(name) = &config.worker_environment else {
        return Ok(None);
    };
    let reader = PortableFileReader::open(&config.selection.root).map_err(|e| e.to_string())?;
    let bytes = reader
        .read_bounded(Utf8Path::new(PROJECT), 1024 * 1024)
        .map_err(
            |_| "pyproject.toml must be a readable regular file within the project (maximum 1 MiB)",
        )?;
    let text = std::str::from_utf8(&bytes).map_err(|_| "pyproject.toml must be UTF-8")?;
    Ok(Some(Project {
        definition: parse(text, name)?,
        record: FingerprintInputFile {
            path: PROJECT.into(),
            hash: blake3::hash(&bytes).to_hex().to_string(),
        },
    }))
}

fn parse(text: &str, selector: &str) -> Result<Definition, String> {
    let doc = toml_edit::Document::parse(text).map_err(|_| "invalid TOML in pyproject.toml")?;
    let key = format!("tool.hoimin.environments.{selector}");
    let table = doc
        .as_table()
        .get("tool")
        .and_then(|tool| tool.get("hoimin"))
        .and_then(|tool| tool.get("environments"))
        .and_then(|environments| environments.get(selector))
        .and_then(toml_edit::Item::as_table_like)
        .ok_or_else(|| format!("expected [{key}] in pyproject.toml"))?;
    for (name, _) in table.iter() {
        if !matches!(name, "create" | "reset" | "destroy" | "timeout" | "inputs") {
            return Err(format!("unknown {key} key {name:?}"));
        }
    }
    let inputs = table
        .get("inputs")
        .and_then(toml_edit::Item::as_array)
        .and_then(|values| {
            values
                .iter()
                .map(|v| v.as_str().map(str::to_owned))
                .collect::<Option<Vec<_>>>()
        })
        .ok_or_else(|| format!("{key}.inputs requires an array of project-relative file paths"))?;
    let command = |name: &str| {
        table
            .get(name)
            .and_then(toml_edit::Item::as_array)
            .filter(|args| {
                args.get(0)
                    .and_then(toml_edit::Value::as_str)
                    .is_some_and(|s| !s.trim().is_empty())
            })
            .and_then(|args| {
                args.iter()
                    .map(|arg| {
                        arg.as_str()
                            .filter(|s| !s.contains('\0'))
                            .map(|s| crate::cli::command_arg(&s.into()))
                    })
                    .collect::<Option<Vec<_>>>()
            })
            .ok_or_else(|| format!("{key}.{name} requires an argv array with a program"))
    };
    let timeout = match table.get("timeout") {
        None => Duration::from_secs(60),
        Some(item) => item
            .as_integer()
            .and_then(|ms| u64::try_from(ms).ok())
            .map(Duration::from_millis)
            .filter(|d| !d.is_zero() && std::time::Instant::now().checked_add(*d).is_some())
            .ok_or_else(|| {
                format!("{key}.timeout requires a positive integer in milliseconds, e.g. 60000")
            })?,
    };
    Ok(Definition {
        inputs,
        hooks: Hooks {
            create: command("create")?,
            reset: command("reset")?,
            destroy: command("destroy")?,
            timeout,
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hooks_are_opt_in_and_require_complete_commands() {
        let parse = |text: &str| parse(text, "database");
        assert!(parse("[tool.other]\nenvironment = 1").is_err());
        let config = "[tool.hoimin.environments.other]\nunknown=1\n[tool.hoimin.environments.database]\ninputs=[]\ncreate=['python','a b']\nreset=['r']\ndestroy=['d']";
        let hooks = parse(config).unwrap().hooks;
        for bad in ["", "inputs=[1]", "inputs='script.py'"] {
            assert!(parse(&config.replace("inputs=[]", bad)).is_err());
        }
        assert_eq!(hooks.create.len(), 2);
        assert_eq!(hooks.timeout, Duration::from_secs(60));
        for bad in [
            "",
            "reset=[]",
            "reset=['']",
            "reset=[1]",
            "reset='r'",
            r#"reset=["a\u0000"]"#,
        ] {
            assert!(parse(&config.replace("reset=['r']", bad)).is_err());
        }
        let explicit = parse(&format!("{config}\ntimeout=500")).unwrap();
        assert_eq!(explicit.hooks.timeout, Duration::from_millis(500));
        for bad in [
            "timeout=0",
            "timeout=-1",
            "timeout=0.5",
            "timeout='60s'",
            "timeout='60'",
            "typo=[]",
        ] {
            assert!(parse(&format!("{config}\n{bad}")).is_err());
        }
    }
}
