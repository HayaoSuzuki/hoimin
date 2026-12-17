//! Parse the exact bytes that participate in the plan and session fingerprint.
use std::time::Duration;

use camino::Utf8Path;
use hoimin_core::{CommandArg, FingerprintInputFile, RunConfig};

use crate::source_file::{PortableFileReadError, PortableFileReader};

pub(crate) const PROJECT: &str = "pyproject.toml";

#[derive(Debug)]
pub(crate) struct Hooks {
    pub create: Vec<CommandArg>,
    pub reset: Vec<CommandArg>,
    pub destroy: Vec<CommandArg>,
    pub timeout: Duration,
}

impl Hooks {
    pub(crate) fn for_run(config: &RunConfig) -> Result<Option<Self>, String> {
        let Some(expected) = config.fingerprint_inputs.iter().find(|r| r.path == PROJECT) else {
            // Preflight rechecks the entire input set before dispatch.
            return Ok(None);
        };
        let Some((hooks, record)) = read_project(&config.selection.root)? else {
            return Err("environment.config: pyproject.toml removed after preparation".into());
        };
        if expected != &record {
            return Err("environment.config: pyproject.toml changed after preparation".into());
        }
        Ok(hooks)
    }
}

pub(crate) fn fingerprint(root: &Utf8Path) -> Result<Option<FingerprintInputFile>, String> {
    Ok(read_project(root)?.and_then(|(hooks, record)| hooks.map(|_| record)))
}

fn read_project(root: &Utf8Path) -> Result<Option<(Option<Hooks>, FingerprintInputFile)>, String> {
    if !root.join(PROJECT).try_exists().map_err(|e| e.to_string())? {
        return Ok(None);
    }
    let reader = PortableFileReader::open(root).map_err(|e| e.to_string())?;
    let bytes =
        match reader.read_bounded(Utf8Path::new(PROJECT), 1024 * 1024) {
            Ok(bytes) => bytes,
            Err(PortableFileReadError::NotFound) => return Ok(None),
            Err(PortableFileReadError::Other(_)) => return Err(
                "pyproject.toml must be a readable regular file within the project (maximum 1 MiB)"
                    .into(),
            ),
        };
    let text = std::str::from_utf8(&bytes).map_err(|_| "pyproject.toml must be UTF-8")?;
    Ok(Some((
        parse(text)?,
        FingerprintInputFile {
            path: PROJECT.into(),
            hash: blake3::hash(&bytes).to_hex().to_string(),
        },
    )))
}

fn parse(text: &str) -> Result<Option<Hooks>, String> {
    let doc = toml_edit::Document::parse(text).map_err(|_| "invalid TOML in pyproject.toml")?;
    let Some(item) = doc
        .as_table()
        .get("tool")
        .and_then(|tool| tool.get("hoimin"))
        .and_then(|tool| tool.get("environment"))
    else {
        return Ok(None);
    };
    let table = item
        .as_table_like()
        .ok_or("tool.hoimin.environment must be a table")?;
    for (name, _) in table.iter() {
        if !matches!(name, "create" | "reset" | "destroy" | "timeout") {
            return Err(format!("unknown tool.hoimin.environment key {name:?}"));
        }
    }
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
            .ok_or_else(|| {
                format!("tool.hoimin.environment.{name} requires an argv array with a program")
            })
    };
    let timeout = match table.get("timeout") {
        None => Duration::from_secs(60),
        Some(item) => item
            .as_str()
            .and_then(|text| humantime::parse_duration(text).ok())
            .filter(|d| !d.is_zero() && std::time::Instant::now().checked_add(*d).is_some())
            .ok_or("tool.hoimin.environment.timeout requires a positive duration")?,
    };
    Ok(Some(Hooks {
        create: command("create")?,
        reset: command("reset")?,
        destroy: command("destroy")?,
        timeout,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hooks_are_opt_in_and_require_complete_commands() {
        assert!(parse("[tool.other]\nenvironment = 1").unwrap().is_none());
        let config =
            "[tool.hoimin.environment]\ncreate=['python','a b']\nreset=['r']\ndestroy=['d']";
        let hooks = parse(config).unwrap().unwrap();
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
        for bad in ["timeout='0s'", "timeout=60", "typo=[]"] {
            assert!(parse(&format!("{config}\n{bad}")).is_err());
        }
    }
}
