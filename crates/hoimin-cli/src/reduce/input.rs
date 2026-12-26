use super::{ReduceArgs, runner::Stop};
pub(super) type Files = Vec<(Utf8PathBuf, Vec<u8>)>;
use camino::Utf8PathBuf;
use hoimin_core::reduce::Span;
use hoimin_core::{MutationCandidate, RunConfig};
use hoimin_python::reduce::DefinitionSource;
use serde::Serialize;
use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::sync::Arc;
use tokio::{runtime::Handle, sync::oneshot};

pub(super) struct Variant {
    pub files: Files,
    pub spans: Vec<Span>,
    pub hashes: Vec<VariantHash>,
}

#[derive(Serialize)]
pub(super) struct VariantHash {
    path: Utf8PathBuf,
    blake3: String,
}

pub(super) enum VariantFailure {
    Rejected(String),
    Stopped(Stop),
}

pub(super) struct Source {
    pub path: Utf8PathBuf,
    pub bytes: Vec<u8>,
    pub definitions: DefinitionSource,
    pub first_id: u64,
    pub offset: u64,
}

impl Source {
    pub(super) fn local_ids(&self, ids: &[u64]) -> Vec<usize> {
        let count = self.definitions.definitions().len() as u64;
        ids.iter()
            .filter(|id| **id >= self.first_id && **id < self.first_id + count)
            .map(|id| {
                usize::try_from(*id - self.first_id)
                    .expect("index is bounded by allocated definition count")
            })
            .collect()
    }
}
pub(super) struct Input {
    pub config: RunConfig,
    pub candidates: Vec<MutationCandidate>,
    pub sources: Vec<Source>,
    pub selected: Vec<u64>,
    pub kept: Vec<u64>,
    pub original: Vec<u64>,
    pub kept_spans: Vec<Span>,
    pub plan_hash: String,
    pub rate: (u128, u128),
    pub output: PathBuf,
}

#[cfg(test)]
pub(super) type BeforePlanRead = Box<dyn FnOnce() + Send>;

pub(super) fn rate(value: &str) -> Result<(u128, u128), String> {
    let (whole, fraction) = value.split_once('.').unwrap_or((value, ""));
    if whole.is_empty()
        || !whole.bytes().all(|b| b.is_ascii_digit())
        || fraction.len() > 6
        || !fraction.bytes().all(|b| b.is_ascii_digit())
    {
        return Err(
            "min-reduction must be a decimal percentage with at most six decimal places".into(),
        );
    }
    let scale = 10u128.pow(u32::try_from(fraction.len()).map_err(|e| e.to_string())?);
    let numerator = whole
        .parse::<u128>()
        .ok()
        .and_then(|v| v.checked_mul(scale))
        .and_then(|v| v.checked_add(fraction.parse::<u128>().unwrap_or(0)))
        .ok_or("invalid min-reduction")?;
    let denominator = 100 * scale;
    if !hoimin_core::reduce::valid_rate(numerator, denominator) {
        return Err("min-reduction must be strictly between 0 and 100".into());
    }
    Ok((numerator, denominator))
}

impl Input {
    pub(super) async fn prepare(
        args: Arc<ReduceArgs>,
        #[cfg(test)] before_plan_read: Option<BeforePlanRead>,
    ) -> Result<Self, String> {
        let (send_result, receive_result) = oneshot::channel();
        let (waiter, cancelled) = oneshot::channel::<()>();
        let runtime = Handle::current();
        let dispatch = tracing::dispatcher::get_default(Clone::clone);
        let span = tracing::Span::current();
        // Plan verification also waits for Tokio blocking jobs. Keep its driver
        // off both executor workers and the blocking pool it uses.
        std::thread::Builder::new()
            .name("hoimin-reduce-input".into())
            .spawn(move || {
                tracing::dispatcher::with_default(&dispatch, || {
                    span.in_scope(|| {
                        runtime.block_on(async move {
                            let result = tokio::select! {
                                biased;
                                _ = cancelled => return,
                                result = Self::prepare_inner(
                                    &args,
                                    || !send_result.is_closed(),
                                    #[cfg(test)]
                                    None,
                                    #[cfg(test)]
                                    before_plan_read,
                                ) => result,
                            };
                            let _ = send_result.send(result);
                        });
                    });
                });
            })
            .map_err(|error| format!("start reduce input verification: {error}"))?;
        let result = receive_result.await;
        drop(waiter);
        result.map_err(|error| format!("reduce input verification task: {error}"))?
    }

    #[allow(
        clippy::too_many_lines,
        reason = "one preflight transaction validates selectors against the same immutable plan and source snapshots"
    )]
    async fn prepare_inner(
        args: &ReduceArgs,
        waiting: impl Fn() -> bool,
        #[cfg(test)] control: Option<crate::analyzer::DiscoveryControl>,
        #[cfg(test)] before_plan_read: Option<BeforePlanRead>,
    ) -> Result<Self, String> {
        let rate = rate(&args.min_reduction)?;
        #[cfg(test)]
        if let Some(before_plan_read) = before_plan_read {
            before_plan_read();
        }
        let check_waiter = || {
            if waiting() {
                Ok(())
            } else {
                Err("reduce input verification stopped".to_owned())
            }
        };
        check_waiter()?;
        let (plan, config) = crate::plan::prepare_reduce_plan(
            &args.plan,
            &args.candidate,
            #[cfg(test)]
            control,
        )
        .await
        .map_err(|e| e.to_string())?;
        check_waiter()?;
        if config.worker_environment.is_some() {
            return Err("reduce does not support plans with worker environments".into());
        }
        let ids: BTreeSet<_> = args.candidate.iter().collect();
        let candidates = plan
            .manifest
            .candidates
            .into_iter()
            .filter(|c| ids.contains(&c.id))
            .map(|c| c.candidate)
            .collect();
        let mut patterns: BTreeMap<Utf8PathBuf, (Vec<String>, Vec<String>)> = BTreeMap::new();
        for (selectors, keep) in [(&args.test, false), (&args.keep, true)] {
            for selector in selectors {
                let (file, pattern) = selector
                    .rsplit_once(':')
                    .ok_or("expected PATH:QUALNAME_GLOB selector")?;
                let path = Utf8PathBuf::from(file);
                if path.is_absolute()
                    || path
                        .components()
                        .any(|c| !matches!(c, camino::Utf8Component::Normal(_)))
                    || file.chars().any(char::is_control)
                    || pattern.is_empty()
                {
                    return Err(format!("invalid definition selector: {selector}"));
                }
                let entry = patterns.entry(path).or_default();
                if keep {
                    entry.1.push(pattern.into());
                } else {
                    entry.0.push(pattern.into());
                }
            }
        }
        let reader = crate::source_file::PortableFileReader::open(&plan.project)
            .map_err(|e| e.to_string())?;
        let mut sources = Vec::new();
        let mut selected = BTreeSet::new();
        let mut kept = BTreeSet::new();
        let mut original = Vec::new();
        let mut kept_spans = Vec::new();
        let mut offset = 0;
        for (path, (tests, keeps)) in patterns {
            check_waiter()?;
            if plan.manifest.sources.iter().any(|s| s.path == path)
                || config.fingerprint_inputs.iter().any(|s| s.path == path)
            {
                return Err(format!(
                    "{path}: reduction target overlaps mutation source or explicit fingerprint input"
                ));
            }
            let full = plan.project.join(&path);
            let canonical = std::fs::canonicalize(&full).map_err(|e| e.to_string())?;
            if canonical != full.as_std_path() {
                return Err(format!(
                    "{path}: reduction input must not traverse symlinks"
                ));
            }
            let bytes = reader
                .read_bounded(
                    &path,
                    usize::try_from(config.limits.max_copy_size.get().min(u64::MAX - 1))
                        .unwrap_or(usize::MAX),
                )
                .map_err(|e| e.to_string())?;
            check_waiter()?;
            let definitions =
                DefinitionSource::parse(&bytes).map_err(|e| format!("{path}: {e}"))?;
            let first_id = u64::try_from(original.len()).map_err(|e| e.to_string())?;
            original.extend(
                (0..definitions.definitions().len())
                    .map(|i| first_id + u64::try_from(i).expect("definition index")),
            );
            for pattern in tests {
                selected.extend(
                    definitions
                        .select(&pattern)?
                        .into_iter()
                        .map(|i| first_id + u64::try_from(i).expect("definition index")),
                );
            }
            for pattern in keeps {
                for i in definitions.select(&pattern)? {
                    let id = first_id + u64::try_from(i).map_err(|e| e.to_string())?;
                    kept.insert(id);
                    let range = &definitions.definitions()[i].range;
                    kept_spans.push(Span {
                        id,
                        lo: offset + u64::try_from(range.start).map_err(|e| e.to_string())?,
                        hi: offset + u64::try_from(range.end).map_err(|e| e.to_string())?,
                    });
                }
            }
            let next_offset = offset
                .checked_add(u64::try_from(bytes.len()).map_err(|e| e.to_string())?)
                .and_then(|o| o.checked_add(1))
                .ok_or("source span overflow")?;
            sources.push(Source {
                path,
                bytes,
                definitions,
                first_id,
                offset,
            });
            offset = next_offset;
        }
        check_waiter()?;
        selected.retain(|id| !kept.contains(id));
        // Protect a kept descendant as well as direct keep/target overlap.
        selected.retain(|id| {
            let source = sources
                .iter()
                .rev()
                .find(|s| s.first_id <= *id)
                .expect("source for ID");
            let range = &source.definitions.definitions()
                [usize::try_from(*id - source.first_id).expect("index")]
            .range;
            let span = Span {
                id: *id,
                lo: source.offset + range.start as u64,
                hi: source.offset + range.end as u64,
            };
            !kept_spans.iter().any(|k| span.overlaps(k))
        });
        check_waiter()?;
        let parent = args
            .output
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(std::path::Path::new("."));
        let parent = std::fs::canonicalize(parent).map_err(|e| e.to_string())?;
        let name = args
            .output
            .file_name()
            .ok_or("output requires a new directory name")?;
        let output = parent.join(name);
        if output.starts_with(plan.project.as_std_path()) || output.symlink_metadata().is_ok() {
            return Err("output must be a new directory outside the project".into());
        }
        Ok(Self {
            config,
            candidates,
            sources,
            selected: selected.into_iter().collect(),
            kept: kept.into_iter().collect(),
            original,
            kept_spans,
            plan_hash: plan.content_hash,
            rate,
            output,
        })
    }

    pub fn verify_sources(&self, check: impl Fn() -> Result<(), String>) -> Result<(), String> {
        check()?;
        let reader = crate::source_file::PortableFileReader::open(&self.config.selection.root)
            .map_err(|e| e.to_string())?;
        for source in &self.sources {
            check()?;
            let current = reader
                .read_bounded(&source.path, source.bytes.len())
                .map_err(|e| e.to_string())?;
            if current != source.bytes {
                return Err(format!("{}: original test source changed", source.path));
            }
        }
        Ok(())
    }

    pub fn variant(
        &self,
        removed: &[u64],
        check: &dyn Fn() -> Result<(), Stop>,
    ) -> Result<Variant, VariantFailure> {
        let check = || check().map_err(VariantFailure::Stopped);
        let mut files = Vec::new();
        let mut spans = Vec::new();
        let mut hashes = Vec::new();
        for source in &self.sources {
            check()?;
            let ids = source.local_ids(removed);
            let kept = source.local_ids(&self.kept);
            let covered = source
                .definitions
                .covered_ids(&ids)
                .map_err(VariantFailure::Rejected)?;
            for i in covered {
                let r = &source.definitions.definitions()[i].range;
                spans.push(Span {
                    id: source.first_id + i as u64,
                    lo: source.offset + r.start as u64,
                    hi: source.offset + r.end as u64,
                });
            }
            check()?;
            let bytes = source
                .definitions
                .remove(&ids, &kept)
                .map_err(VariantFailure::Rejected)?;
            let mut hash = blake3::Hasher::new();
            for chunk in bytes.chunks(1024 * 1024) {
                check()?;
                hash.update(chunk);
            }
            hashes.push(VariantHash {
                path: source.path.clone(),
                blake3: hash.finalize().to_hex().to_string(),
            });
            files.push((source.path.clone(), bytes));
        }
        check()?;
        Ok(Variant {
            files,
            spans,
            hashes,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::analyzer::DiscoveryControl;
    use crate::cli::{ParsedCommand, parse_from};
    use std::{ffi::OsString, fs, time::Duration};

    async fn create_plan(
        root: &std::path::Path,
        source: &str,
        command: &str,
    ) -> crate::plan::PlanManifest {
        let ParsedCommand::Plan(args) = parse_from([
            OsString::from("hoimin"),
            "plan".into(),
            "--root".into(),
            root.as_os_str().to_owned(),
            "--file".into(),
            source.into(),
            "--operators".into(),
            "integer_literal_neighbor".into(),
            "--allow-best-effort-memory".into(),
            "--".into(),
            "python".into(),
            "-c".into(),
            command.into(),
        ])
        .unwrap() else {
            panic!("expected plan arguments");
        };
        let (config, discovery) = args.into_configs().unwrap();
        crate::plan::create(config, discovery)
            .await
            .unwrap()
            .manifest
    }

    async fn input_stop_fixture(
        budget: &str,
    ) -> (tempfile::TempDir, tempfile::TempDir, ReduceArgs) {
        let project = tempfile::tempdir().unwrap();
        let artifacts = tempfile::tempdir().unwrap();
        let root = project.path().canonicalize().unwrap();
        fs::write(root.join("original.py"), "value = 1\n").unwrap();
        fs::write(root.join("checks.py"), "def test_value():\n    pass\n").unwrap();
        let plan = create_plan(&root, "original.py", "pass").await;
        let plan_path = artifacts.path().join("plan.json");
        fs::write(&plan_path, serde_json::to_vec(&plan).unwrap()).unwrap();
        let args = ReduceArgs {
            plan: plan_path,
            candidate: vec![plan.candidates[0].id.clone()],
            test: vec!["checks.py:test_value".into()],
            keep: vec![],
            total_timeout: budget.into(),
            min_reduction: "5".into(),
            output: artifacts.path().join("reduced"),
        };
        (project, artifacts, args)
    }

    #[test]
    fn reduce_input_can_prepare_with_one_blocking_thread() {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .max_blocking_threads(1)
            .build()
            .unwrap();
        runtime.block_on(async {
            let (_project, _artifacts, args) = input_stop_fixture("10000").await;
            let output = args.output.clone();
            let input =
                tokio::time::timeout(Duration::from_secs(3), Input::prepare(Arc::new(args), None))
                    .await
                    .expect("input verification must leave the blocking pool free for source work")
                    .unwrap();
            assert_eq!(input.selected, vec![0]);
            assert!(!output.exists());
        });
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_input_stop_deadlineWhileReadingStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_input_stop_interruptWhileReadingStep_0.itf.json"))]
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn quint_reduce_input_stop_returns_while_plan_read_is_held(#[case] trace: &str) {
        let history = crate::quint_itf::states(trace);
        let expected = &history.last().unwrap()["s"];
        let exit = match expected["session"]["tag"].as_str().unwrap() {
            "Deadline" => 4,
            "Interrupted" => 130,
            session => panic!("unexpected session {session}"),
        };
        let budget = if exit == 4 { "800" } else { "10000" };
        let (_project, _artifacts, args) = input_stop_fixture(budget).await;
        let output = args.output.clone();
        let (signals, received) = tokio::sync::mpsc::unbounded_channel();
        let interrupts = crate::interrupt::spawn_test_monitor(received, |_| {
            panic!("unexpected second interrupt")
        });
        let (entered, started) = tokio::sync::oneshot::channel();
        let (released, resumed) = tokio::sync::oneshot::channel();
        let (release, gate) = std::sync::mpsc::channel();
        let held = Box::new(move || {
            entered.send(()).unwrap();
            gate.recv_timeout(Duration::from_secs(5)).unwrap();
            released.send(()).unwrap();
        });
        let mut task = tokio::spawn(super::super::session::run_with_interrupts(
            args,
            interrupts,
            Some(held),
        ));
        tokio::time::timeout(Duration::from_secs(1), started)
            .await
            .unwrap()
            .unwrap();
        if exit == 130 {
            signals.send(Ok(())).unwrap();
        }
        let timely = tokio::time::timeout(Duration::from_millis(1600), &mut task).await;
        release.send(()).unwrap();
        tokio::time::timeout(Duration::from_secs(2), resumed)
            .await
            .unwrap()
            .unwrap();
        let Ok(outcome) = timely else {
            let _ = task.await;
            panic!("reduce waited for the held plan read after observing the stop");
        };
        assert_eq!(outcome.unwrap().unwrap(), exit);
        assert_eq!(output.exists(), expected["output"].as_bool().unwrap());
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_plan_snapshot_replacedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_plan_snapshot_removedStep_0.itf.json"))]
    #[tokio::test]
    async fn quint_reduce_plan_snapshot_survives_path_changes(#[case] trace: &str) {
        let project = tempfile::tempdir().unwrap();
        let artifacts = Arc::new(tempfile::tempdir().unwrap());
        let root = project.path().canonicalize().unwrap();
        fs::write(root.join("original.py"), "value = 1\n").unwrap();
        fs::write(root.join("replacement.py"), "value = 2\n").unwrap();
        fs::write(root.join("checks.py"), "def test_value():\n    pass\n").unwrap();
        let original = create_plan(&root, "original.py", "print('original')").await;
        let replacement = create_plan(&root, "replacement.py", "print('replacement')").await;
        let candidate = original.candidates[0].id.clone();
        assert!(replacement.candidates.iter().all(|row| row.id != candidate));
        let original_bytes = serde_json::to_vec(&original).unwrap();
        let replacement_bytes = serde_json::to_vec(&replacement).unwrap();
        let path = artifacts.path().join("plan.json");
        fs::write(&path, &original_bytes).unwrap();

        let history = crate::quint_itf::states(trace);
        let last = &history.last().unwrap()["s"];
        assert_eq!(last["phase"]["tag"], "Prepared");
        let expected = match last["prepared"]["tag"].as_str().unwrap() {
            "Original" => (&original, &original_bytes),
            "Replacement" => (&replacement, &replacement_bytes),
            snapshot => panic!("unexpected prepared snapshot {snapshot}"),
        };
        let expected_hash = blake3::hash(expected.1).to_hex();
        let expected_config = expected
            .0
            .normalized_config
            .clone()
            .into_run_config(hoimin_core::OutputConfig::default())
            .unwrap();
        let expected_candidates: Vec<_> = expected
            .0
            .candidates
            .iter()
            .filter(|row| row.id == candidate)
            .map(|row| row.candidate.clone())
            .collect();
        let changed = history
            .windows(2)
            .find(|pair| pair[0]["s"]["pathSnapshot"] != pair[1]["s"]["pathSnapshot"])
            .map(|pair| &pair[1]["s"])
            .expect("history must change the plan path");
        assert_eq!(changed["phase"]["tag"], "Validating");
        let change = changed["pathSnapshot"]["tag"].as_str().unwrap();
        let path_at_discovery = path.clone();
        let replacement_hash = blake3::hash(&replacement_bytes);
        let removed = change == "Missing";
        let change = change.to_owned();
        let control =
            DiscoveryControl::new(Arc::clone(&artifacts), move || match change.as_str() {
                "Replacement" => fs::write(&path_at_discovery, &replacement_bytes).unwrap(),
                "Missing" => fs::remove_file(&path_at_discovery).unwrap(),
                snapshot => panic!("unexpected path snapshot {snapshot}"),
            });

        let args = ReduceArgs {
            plan: path,
            candidate: vec![candidate],
            test: vec!["checks.py:test_value".to_owned()],
            keep: Vec::new(),
            total_timeout: "10000".to_owned(),
            min_reduction: "5".to_owned(),
            output: artifacts.path().join("reduced"),
        };
        let input = Input::prepare_inner(&args, || true, Some(control), None)
            .await
            .unwrap();

        if removed {
            assert!(!args.plan.exists());
        } else {
            assert_eq!(
                blake3::hash(&fs::read(&args.plan).unwrap()),
                replacement_hash
            );
        }
        assert_eq!(input.plan_hash, expected_hash.as_str());
        assert_eq!(input.config, expected_config);
        assert_eq!(input.candidates, expected_candidates);
    }
}
