use std::collections::{BTreeMap, BTreeSet};

use camino::{Utf8Path, Utf8PathBuf};
use hoimin_core::FingerprintInputFile;
use ignore::WalkBuilder;
use ignore::overrides::{Override, OverrideBuilder};

use crate::portable_path;
use crate::source_file::{self, PortableFileReadError};
use crate::workspace::WorkspaceManifest;

#[derive(Clone, Debug, thiserror::Error)]
pub enum FingerprintInputError {
    #[error("environment.config: {0}")]
    Environment(String),
    #[error("fingerprint preparation stopped")]
    Stopped,
    #[error("fingerprint.include.invalid_glob: {0}")]
    InvalidGlob(String),
    #[error("fingerprint.include.unmatched: {0}")]
    Unmatched(String),
    #[error("fingerprint.include.unsupported_file: {0}")]
    UnsupportedFile(String),
    #[error("fingerprint.file.invalid_path: {0}")]
    InvalidPath(String),
    #[error("fingerprint.file.not_found: {0}")]
    NotFound(String),
    #[error("fingerprint.file.unsupported_file: {0}")]
    ExactUnsupportedFile(String),
    #[error("fingerprint.file.changed: {0} changed during preparation")]
    Changed(Utf8PathBuf),
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum FingerprintInputRecheckError {
    #[error(transparent)]
    Configuration(#[from] hoimin_core::ConfigError),
    #[error(transparent)]
    Resolution(#[from] FingerprintInputError),
    #[error("resolved fingerprint input records differ from prepared configuration")]
    RecordsChanged,
}

/// Resolves root-relative fingerprint input glob patterns to sorted, hashed file records.
///
/// # Errors
///
/// Returns an error when a pattern is unsafe or invalid, matches no files, or selects a
/// non-regular, non-UTF-8, unreadable, or outside-root path. Repeated reads
/// of one normalized path must agree, even if the original bytes return.
pub fn resolve(
    root: &Utf8Path,
    patterns: &[String],
    files: &[String],
) -> Result<Vec<FingerprintInputFile>, FingerprintInputError> {
    resolve_controlled(root, patterns, files, &|| false)
}

fn resolve_controlled(
    root: &Utf8Path,
    patterns: &[String],
    files: &[String],
    stopped: &impl Fn() -> bool,
) -> Result<Vec<FingerprintInputFile>, FingerprintInputError> {
    let mut selected = resolve_patterns_controlled(root, patterns, stopped)?.selected;
    for file in files {
        check_stopped(stopped)?;
        let path = resolve_exact(file)?;
        let digest = source_file::hash_portable_file(root, &path).map_err(|error| match error {
            PortableFileReadError::NotFound => FingerprintInputError::NotFound(file.clone()),
            PortableFileReadError::Other(error) => {
                FingerprintInputError::ExactUnsupportedFile(format!("{path}: {error}"))
            }
        })?;
        // A glob selects a path without reading it. Only a previous exact
        // read supplies a digest that this observation must agree with.
        if let Some(Some(previous)) = selected.get(&path)
            && *previous != digest
        {
            return Err(FingerprintInputError::Changed(path));
        }
        selected.insert(path, Some(digest));
    }

    selected
        .into_iter()
        .map(|(path, exact_digest)| {
            check_stopped(stopped)?;
            let digest = exact_digest.map_or_else(
                || {
                    source_file::hash_portable_file(root, &path).map_err(|error| match error {
                        PortableFileReadError::NotFound => {
                            FingerprintInputError::UnsupportedFile(format!("{path}: not found"))
                        }
                        PortableFileReadError::Other(error) => {
                            FingerprintInputError::UnsupportedFile(format!("{path}: {error}"))
                        }
                    })
                },
                Ok,
            )?;
            Ok(FingerprintInputFile {
                path,
                hash: digest.to_hex().to_string(),
            })
        })
        .collect()
}

/// Include the complete allowed Python input set when project hierarchy analysis is enabled.
pub(crate) fn resolve_config(
    config: &hoimin_core::RunConfig,
) -> Result<Vec<FingerprintInputFile>, FingerprintInputError> {
    resolve_config_controlled(config, &|| false)
}

pub(crate) fn resolve_config_controlled(
    config: &hoimin_core::RunConfig,
    stopped: &impl Fn() -> bool,
) -> Result<Vec<FingerprintInputFile>, FingerprintInputError> {
    check_stopped(stopped)?;
    let mut files = config.fingerprint_files.clone();
    let definition = crate::environment_config::extend_inputs(config, &mut files)
        .map_err(FingerprintInputError::Environment)?;
    if let Some(project) = crate::analyzer::exception_project::ExceptionProject::from_config(config)
    {
        files.extend(
            project
                .files(stopped)
                .map_err(FingerprintInputError::UnsupportedFile)?
                .into_iter()
                .map(camino::Utf8PathBuf::into_string),
        );
        files.sort();
        files.dedup();
    }
    let mut records = resolve_controlled(
        &config.selection.root,
        &config.fingerprint_includes,
        &files,
        stopped,
    )?;
    if let Some(record) = definition {
        match records.binary_search_by(|entry| entry.path.cmp(&record.path)) {
            Ok(i) if records[i] != record => {
                return Err(FingerprintInputError::Environment(format!(
                    "{} changed during preparation",
                    record.path
                )));
            }
            Ok(_) => {}
            Err(i) => records.insert(i, record),
        }
    }
    Ok(records)
}

pub(crate) fn recheck_config(
    config: &hoimin_core::RunConfig,
    root: &Utf8Path,
) -> Result<(), FingerprintInputRecheckError> {
    let mut current = config.clone().into_data();
    current.selection.root = root.to_owned();
    let current = hoimin_core::RunConfig::try_from(current)?;
    if resolve_config(&current)? == config.fingerprint_inputs {
        Ok(())
    } else {
        Err(FingerprintInputRecheckError::RecordsChanged)
    }
}

pub(crate) fn recheck_manifest(
    root: &Utf8Path,
    config: &hoimin_core::RunConfig,
    initial: &WorkspaceManifest,
    copied_at_start: &BTreeSet<Utf8PathBuf>,
) -> Result<(), FingerprintInputRecheckError> {
    recheck_config(config, root)?;
    let expected = config
        .fingerprint_inputs
        .iter()
        .map(|record| (&record.path, record.hash.as_str()))
        .collect::<BTreeMap<_, _>>();
    let mut selected = BTreeMap::new();

    for pattern in &config.fingerprint_includes {
        let overrides = build_override(root, pattern)?;
        for entry in initial.entries() {
            if overrides
                .matched(root.join(&entry.path).as_std_path(), false)
                .is_whitelist()
            {
                selected.insert(&entry.path, entry.blake3.to_hex().to_string());
            }
        }
    }
    // Exact, discovered and declared inputs share the prepared canonical paths.
    for path in expected.keys() {
        if let Some(entry) = initial.entry(path) {
            selected.insert(&entry.path, entry.blake3.to_hex().to_string());
        }
    }

    if selected
        .iter()
        .any(|(path, hash)| expected.get(path).copied() != Some(hash.as_str()))
        || copied_at_start
            .iter()
            .any(|path| initial.entry(path).is_none())
    {
        Err(FingerprintInputRecheckError::RecordsChanged)
    } else {
        Ok(())
    }
}

fn resolve_exact(input: &str) -> Result<Utf8PathBuf, FingerprintInputError> {
    normalize_exact_path(input)
}

fn normalize_exact_path(input: &str) -> Result<Utf8PathBuf, FingerprintInputError> {
    let path = portable_path::from_native(input)
        .map_err(|_| FingerprintInputError::InvalidPath(input.to_owned()))?;
    if path.is_empty()
        || input.contains('\0')
        || path.starts_with('/')
        || path.split('/').any(|component| component.contains(':'))
        || path.split('/').any(|component| component == "..")
    {
        return Err(FingerprintInputError::InvalidPath(input.to_owned()));
    }
    let normalized = path
        .split('/')
        .filter(|component| !component.is_empty() && *component != ".")
        .collect::<Vec<_>>()
        .join("/");
    if normalized.is_empty() {
        return Err(FingerprintInputError::InvalidPath(input.to_owned()));
    }
    Ok(normalized.into())
}

fn validate_pattern(root: &Utf8Path, pattern: &str) -> Result<(), FingerprintInputError> {
    let slash_pattern = pattern.replace('\\', "/");
    if pattern.contains('\0')
        || Utf8Path::new(pattern).is_absolute()
        || slash_pattern.starts_with('/')
        || slash_pattern
            .split('/')
            .any(|component| component.contains(':'))
        || slash_pattern.split('/').any(|component| component == "..")
    {
        return Err(FingerprintInputError::InvalidGlob(pattern.to_owned()));
    }
    let _ = build_override(root, pattern)?;
    Ok(())
}

struct PatternState {
    pattern: String,
    overrides: Override,
    matched: bool,
    error: Option<FingerprintInputError>,
}

struct PatternResolution {
    selected: BTreeMap<Utf8PathBuf, Option<blake3::Hash>>,
    #[cfg(test)]
    walks: usize,
}

#[allow(
    clippy::too_many_lines,
    reason = "pattern compilation, one traversal, and ordered error replay stay together"
)]
#[cfg(test)]
fn resolve_patterns(
    root: &Utf8Path,
    patterns: &[String],
) -> Result<PatternResolution, FingerprintInputError> {
    resolve_patterns_controlled(root, patterns, &|| false)
}

fn check_stopped(stopped: &impl Fn() -> bool) -> Result<(), FingerprintInputError> {
    if stopped() {
        Err(FingerprintInputError::Stopped)
    } else {
        Ok(())
    }
}

#[allow(
    clippy::too_many_lines,
    reason = "pattern compilation, one traversal, and ordered error replay stay together"
)]
fn resolve_patterns_controlled(
    root: &Utf8Path,
    patterns: &[String],
    stopped: &impl Fn() -> bool,
) -> Result<PatternResolution, FingerprintInputError> {
    check_stopped(stopped)?;
    let mut states = Vec::new();
    let mut deferred_error = None;
    for pattern in patterns {
        check_stopped(stopped)?;
        if let Err(error) = validate_pattern(root, pattern) {
            deferred_error = Some(error);
            break;
        }
        states.push(PatternState {
            pattern: pattern.clone(),
            overrides: build_override(root, pattern)?,
            matched: false,
            error: None,
        });
    }
    if states.is_empty() {
        return deferred_error.map_or_else(
            || {
                Ok(PatternResolution {
                    selected: BTreeMap::new(),
                    #[cfg(test)]
                    walks: 0,
                })
            },
            Err,
        );
    }

    let mut union_builder = OverrideBuilder::new(root.as_std_path());
    for state in &states {
        if !state.pattern.starts_with('!') {
            union_builder
                .add(&state.pattern)
                .map_err(|error| FingerprintInputError::InvalidGlob(error.to_string()))?;
        }
    }
    let union = union_builder
        .build()
        .map_err(|error| FingerprintInputError::InvalidGlob(error.to_string()))?;
    let mut builder = WalkBuilder::new(root.as_std_path());
    builder
        .hidden(false)
        .ignore(false)
        .git_ignore(false)
        .git_global(false)
        .git_exclude(false)
        .parents(false)
        .follow_links(false)
        .overrides(union);

    let mut selected = BTreeMap::new();
    #[cfg(test)]
    let mut walks = 0;
    #[cfg(test)]
    {
        walks += 1;
    }
    for result in builder.build() {
        check_stopped(stopped)?;
        let entry =
            result.map_err(|error| FingerprintInputError::UnsupportedFile(error.to_string()))?;
        if entry.path() == root.as_std_path() {
            continue;
        }
        let is_directory = entry
            .file_type()
            .is_some_and(|file_type| file_type.is_dir());
        let matching = states
            .iter()
            .enumerate()
            .filter_map(|(index, state)| {
                state
                    .overrides
                    .matched(entry.path(), is_directory)
                    .is_whitelist()
                    .then_some(index)
            })
            .collect::<Vec<_>>();
        if matching.is_empty() {
            continue;
        }
        for &index in &matching {
            states[index].matched = true;
        }
        let relative = entry
            .path()
            .strip_prefix(root.as_std_path())
            .map_err(|_| {
                FingerprintInputError::UnsupportedFile("selected path is outside root".to_owned())
            })
            .and_then(|path| {
                Utf8PathBuf::from_path_buf(path.to_path_buf()).map_err(|_| {
                    FingerprintInputError::UnsupportedFile(
                        "selected path must be valid UTF-8".to_owned(),
                    )
                })
            })
            .and_then(|path| {
                portable_path::from_native(path.as_str())
                    .map(|path| Utf8PathBuf::from(path.into_owned()))
                    .map_err(|error| FingerprintInputError::UnsupportedFile(error.into_value()))
            });
        let relative = match relative {
            Ok(relative) => relative,
            Err(error) => {
                for index in matching {
                    states[index].error.get_or_insert_with(|| error.clone());
                }
                continue;
            }
        };
        let file_type = entry
            .file_type()
            .ok_or_else(|| FingerprintInputError::UnsupportedFile(relative.as_str().to_owned()))?;
        if file_type.is_dir() || file_type.is_symlink() || !file_type.is_file() {
            let error = FingerprintInputError::UnsupportedFile(relative.as_str().to_owned());
            for index in matching {
                states[index].error.get_or_insert_with(|| error.clone());
            }
            continue;
        }
        selected.entry(relative).or_insert(None);
    }
    for state in states {
        if let Some(error) = state.error {
            return Err(error);
        }
        if !state.matched {
            return Err(FingerprintInputError::Unmatched(state.pattern));
        }
    }
    if let Some(error) = deferred_error {
        return Err(error);
    }
    Ok(PatternResolution {
        selected,
        #[cfg(test)]
        walks,
    })
}

fn build_override(root: &Utf8Path, pattern: &str) -> Result<Override, FingerprintInputError> {
    let mut builder = OverrideBuilder::new(root.as_std_path());
    builder
        .add(pattern)
        .map_err(|error| FingerprintInputError::InvalidGlob(error.to_string()))?;
    builder
        .build()
        .map_err(|error| FingerprintInputError::InvalidGlob(error.to_string()))
}

#[cfg(test)]
mod tests {
    mod selection;

    use super::*;

    #[derive(serde::Deserialize)]
    struct PathFixture {
        schema: u32,
        mode: String,
        id: String,
        input: String,
        exact_unix: Option<String>,
        exact_windows: Option<String>,
    }

    #[test]
    fn exact_fingerprint_path_normalization_matches_lean() {
        let corpus = include_str!("../../../formal/HoiminOracle/corpus/relative-path.jsonl");
        let mut ids = BTreeSet::new();
        for row in corpus.lines() {
            let case: PathFixture = serde_json::from_str(row).unwrap();
            assert_eq!(case.schema, 1, "{}", case.id);
            assert_eq!(case.mode, "internal-fixture", "{}", case.id);
            let actual = match normalize_exact_path(&case.input) {
                Ok(path) => Some(path.into_string()),
                Err(FingerprintInputError::InvalidPath(input)) => {
                    assert_eq!(input, case.input, "{}", case.id);
                    None
                }
                Err(error) => panic!("{}: unexpected fingerprint error: {error}", case.id),
            };
            let expected = if cfg!(windows) {
                case.exact_windows
            } else {
                case.exact_unix
            };
            assert_eq!(actual, expected, "{}", case.id);
            assert!(ids.insert(case.id));
        }
        assert_eq!(ids.len(), 122);
    }

    fn prepared_config(original_root: &Utf8Path, worker_root: &Utf8Path) -> hoimin_core::RunConfig {
        for root in [original_root, worker_root] {
            std::fs::write(root.join("settings.toml"), "value = 1\n").unwrap();
            std::fs::write(root.join("errors.py"), "class Root(Exception): pass\n").unwrap();
        }
        let config = hoimin_core::RunConfig::try_from(hoimin_core::RawRunConfig {
            root: original_root.to_owned(),
            files: vec!["errors.py".into()],
            fingerprint_files: vec!["settings.toml".into()],
            operators: vec!["exception_hierarchy".into()],
            test_argv: vec![hoimin_core::CommandArg::Unix(
                b"unused-test-command".to_vec(),
            )],
            ..hoimin_core::RawRunConfig::default()
        })
        .unwrap()
        .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
        .unwrap();
        let inputs = resolve_config(&config).unwrap();
        config.with_fingerprint_inputs(inputs)
    }

    #[test]
    fn worker_selection_preserves_explicit_error_order_and_merges_duplicate_paths() {
        let temp = tempfile::tempdir().unwrap();
        let root = Utf8Path::from_path(temp.path()).unwrap();
        let config = hoimin_core::RunConfig::try_from(hoimin_core::RawRunConfig {
            root: root.to_owned(),
            files: vec!["calc.py".into()],
            fingerprint_files: vec!["z.sql".into(), "a.sql".into()],
            operators: vec!["binary_add_sub".into()],
            test_argv: vec![hoimin_core::CommandArg::Unix(b"unused".to_vec())],
            ..hoimin_core::RawRunConfig::default()
        })
        .unwrap()
        .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
        .unwrap();
        assert!(
            matches!(resolve_config(&config), Err(FingerprintInputError::NotFound(path)) if path == "z.sql")
        );
        let mut data = config.into_data();
        data.worker_environment = Some("bad.name".into());
        assert!(matches!(
            hoimin_core::RunConfig::try_from(data.clone()),
            Err(hoimin_core::ConfigError::InvalidWorkerEnvironment)
        ));
        data.worker_environment = Some("database".into());
        let config = hoimin_core::RunConfig::try_from(data).unwrap();
        assert!(matches!(
            resolve_config(&config),
            Err(FingerprintInputError::Environment(_))
        ));
        std::fs::write(root.join("pyproject.toml"), "[tool.hoimin.environments.database]\ninputs=['./a.sql','pyproject.toml','seed']\ncreate=['c']\nreset=['r']\ndestroy=['d']").unwrap();
        for file in ["a.sql", "z.sql", "seed"] {
            std::fs::write(root.join(file), "value").unwrap();
        }
        let records = resolve_config(&config).unwrap();
        assert_eq!(
            records.iter().map(|r| r.path.as_str()).collect::<Vec<_>>(),
            ["a.sql", "pyproject.toml", "seed", "z.sql"]
        );
    }

    fn input_config(
        root: &Utf8Path,
        selector: Option<&str>,
        files: &[&str],
        patterns: &[&str],
    ) -> hoimin_core::RunConfig {
        let mut data = hoimin_core::RunConfig::try_from(hoimin_core::RawRunConfig {
            root: root.to_owned(),
            files: vec!["calc.py".into()],
            fingerprint_files: files.iter().map(|s| (*s).into()).collect(),
            fingerprint_includes: patterns.iter().map(|s| (*s).into()).collect(),
            operators: vec!["binary_add_sub".into()],
            test_argv: vec![hoimin_core::CommandArg::Unix(b"unused".to_vec())],
            ..hoimin_core::RawRunConfig::default()
        })
        .unwrap()
        .into_data();
        data.worker_environment = selector.map(str::to_owned);
        hoimin_core::RunConfig::try_from(data)
            .unwrap()
            .with_environment(hoimin_core::EnvironmentSnapshot::Untracked)
            .unwrap()
    }

    #[test]
    fn repeated_input_reads_match_lean() {
        #[derive(serde::Deserialize)]
        #[serde(deny_unknown_fields)]
        struct History {
            schema: u8,
            mode: String,
            project: [u8; 3],
            seed: [u8; 3],
            outcome: String,
            records: Vec<(String, String)>,
        }
        const PROJECT: &str = "pyproject.toml";
        const SEED: &str = "seed.sql";
        let bytes = |path: &str, v: u8| match path {
            PROJECT => format!(
                "[tool.hoimin.environments.database]\ninputs=['./seed.sql','./pyproject.toml','seed.sql']\ncreate=['c']\nreset=['r']\ndestroy=['d']\n# version {v}\n"
            ),
            SEED => format!("seed {v}\n"),
            _ => panic!("unexpected record {path}"),
        };
        let mut seen = BTreeSet::new();
        let mut mismatches = Vec::new();
        for row in
            include_str!("../../../formal/HoiminOracle/corpus/environment-inputs.jsonl").lines()
        {
            let case: History = serde_json::from_str(row).unwrap();
            assert_eq!(case.schema, 2);
            assert_eq!(case.mode, "internal-fixture");
            assert!(seen.insert((case.project, case.seed)));
            let dir = tempfile::tempdir().unwrap();
            let root = Utf8Path::from_path(dir.path()).unwrap();
            let config = input_config(root, Some("database"), &[SEED, PROJECT], &[]);
            let [parsed, p1, p2] = case.project;
            let [s0, s1, s2] = case.seed;
            std::fs::write(root.join(PROJECT), bytes(PROJECT, parsed)).unwrap();
            let reads = [
                (SEED, s0),
                (PROJECT, p1),
                (SEED, s1),
                (PROJECT, p2),
                (SEED, s2),
            ];
            // The first two checkpoints precede parsing and pattern resolution.
            let checkpoint = std::cell::Cell::new(0_usize);
            let result = resolve_config_controlled(&config, &|| {
                let i = checkpoint.get();
                checkpoint.set(i + 1);
                if let Some(index) = i.checked_sub(2)
                    && let Some(&(path, v)) = reads.get(index)
                {
                    std::fs::write(root.join(path), bytes(path, v)).unwrap();
                }
                false
            });
            let outcome = match result {
                Ok(records) => {
                    assert!(checkpoint.get() >= 2 + reads.len());
                    let expected = case
                        .records
                        .iter()
                        .map(|(path, version)| FingerprintInputFile {
                            path: path.clone().into(),
                            hash: blake3::hash(bytes(path, version.parse().unwrap()).as_bytes())
                                .to_hex()
                                .to_string(),
                        })
                        .collect::<Vec<_>>();
                    assert_eq!(records, expected, "{row}");
                    "ok".to_owned()
                }
                Err(FingerprintInputError::Changed(path)) => path.into_string(),
                Err(FingerprintInputError::Environment(msg))
                    if msg == "pyproject.toml changed during preparation" =>
                {
                    "definition".to_owned()
                }
                Err(error) => panic!("{row}: {error}"),
            };
            if outcome != case.outcome {
                mismatches.push((row, outcome));
            }
        }
        assert_eq!(seen.len(), 64);
        assert!(mismatches.is_empty(), "{mismatches:#?}");
    }

    #[test]
    fn recheck_uses_worker_inputs_when_original_inputs_have_changed() {
        let original = tempfile::tempdir().unwrap();
        let worker = tempfile::tempdir().unwrap();
        let original_root = Utf8Path::from_path(original.path()).unwrap();
        let worker_root = Utf8Path::from_path(worker.path()).unwrap();
        let config = prepared_config(original_root, worker_root);
        std::fs::write(original_root.join("settings.toml"), "value = 2\n").unwrap();
        std::fs::write(
            original_root.join("errors.py"),
            "class Changed(Exception): pass\n",
        )
        .unwrap();

        let result = recheck_config(&config, worker_root);

        assert!(result.is_ok());
    }

    #[rstest::rstest]
    #[case::settings_toml_1("settings.toml", "value = 3\n")]
    #[case::errors_py_2("errors.py", "class Other(Exception): pass\n")]
    fn recheck_rejects_changed_worker_input(#[case] path: &str, #[case] changed_bytes: &str) {
        let original = tempfile::tempdir().unwrap();
        let worker = tempfile::tempdir().unwrap();
        let original_root = Utf8Path::from_path(original.path()).unwrap();
        let worker_root = Utf8Path::from_path(worker.path()).unwrap();
        let config = prepared_config(original_root, worker_root);
        std::fs::write(worker_root.join(path), changed_bytes).unwrap();

        let result = recheck_config(&config, worker_root);

        assert!(
            matches!(result, Err(FingerprintInputRecheckError::RecordsChanged)),
            "{path}"
        );
    }

    #[test]
    fn recheck_preserves_prepared_configuration() {
        let original = tempfile::tempdir().unwrap();
        let worker = tempfile::tempdir().unwrap();
        let original_root = Utf8Path::from_path(original.path()).unwrap();
        let worker_root = Utf8Path::from_path(worker.path()).unwrap();
        let config = prepared_config(original_root, worker_root);
        let expected = config.clone();

        recheck_config(&config, worker_root).unwrap();

        assert_eq!(config, expected);
    }

    #[rstest::rstest]
    #[case::input_0_1(0)]
    #[case::input_64_2(64)]
    fn pattern_count_and_unrelated_tree_size_do_not_multiply_walks_scenario_1(
        #[case] unrelated: usize,
        #[values(0, 1, 2)] scenario_index: usize,
    ) {
        let directory = tempfile::tempdir().unwrap();
        std::fs::write(directory.path().join("a.toml"), "a").unwrap();
        std::fs::create_dir(directory.path().join("unrelated")).unwrap();
        for index in 0..unrelated {
            std::fs::write(
                directory
                    .path()
                    .join("unrelated")
                    .join(format!("{index}.txt")),
                "x",
            )
            .unwrap();
        }
        let root = Utf8Path::from_path(directory.path()).unwrap();

        assert_eq!(resolve_patterns(root, &[]).unwrap().walks, 0);

        let count = [1, 2, 4].into_iter().nth(scenario_index).unwrap();

        let patterns = std::iter::repeat_n("*.toml".to_owned(), count).collect::<Vec<_>>();
        let resolution = resolve_patterns(root, &patterns).unwrap();
        assert_eq!(
            resolution.walks, 1,
            "patterns={count}, unrelated={unrelated}"
        );
        assert_eq!(
            resolution.selected.keys().collect::<Vec<_>>(),
            [Utf8Path::new("a.toml")]
        );
    }

    #[rstest::rstest]
    #[case::input_0_1(0)]
    #[case::input_64_2(64)]
    fn pattern_count_and_unrelated_tree_size_do_not_multiply_walks(#[case] unrelated: usize) {
        let directory = tempfile::tempdir().unwrap();
        std::fs::write(directory.path().join("a.toml"), "a").unwrap();
        std::fs::create_dir(directory.path().join("unrelated")).unwrap();
        for index in 0..unrelated {
            std::fs::write(
                directory
                    .path()
                    .join("unrelated")
                    .join(format!("{index}.txt")),
                "x",
            )
            .unwrap();
        }
        let root = Utf8Path::from_path(directory.path()).unwrap();

        assert_eq!(resolve_patterns(root, &[]).unwrap().walks, 0);
    }
}
