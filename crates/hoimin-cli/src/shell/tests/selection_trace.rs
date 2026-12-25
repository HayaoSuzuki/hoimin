//! Replay the observation points of the same ITF histories checked by Lean.
//! The real shell owns the decision to dispatch and to close its registry.
use super::*;
use crate::cli::{ParsedCommand, parse_from};
use crate::plan::{PlanError, VerifiedExecution};
use serde::Deserialize;
use std::fs;

#[derive(Deserialize)]
struct Trace {
    states: Vec<Row>,
}

#[derive(Deserialize)]
struct Row {
    s: State,
}

#[derive(Deserialize)]
struct Tag {
    tag: String,
}

#[derive(Deserialize)]
struct Count {
    #[serde(rename = "#bigint")]
    value: String,
}

#[derive(Deserialize)]
struct State {
    name: Tag,
    phase: Tag,
    changed: Changes,
    conflict: bool,
    reserved: Count,
    submitted: Count,
}

#[derive(Deserialize, Default, PartialEq, Eq)]
struct Changes {
    project: bool,
    seed: bool,
    hook: bool,
}

impl Trace {
    fn before(&self, phase: &str) -> &Changes {
        &self
            .states
            .iter()
            .rev()
            .find(|row| row.s.phase.tag == phase)
            .unwrap_or_else(|| panic!("unexpected success before {phase}"))
            .s
            .changed
    }

    fn last(&self) -> &State {
        &self.states.last().unwrap().s
    }

    fn outcome(&self) -> &str {
        let n = self.states.len();
        match self.last().phase.tag.as_str() {
            "Rejected" => &self.states[n - 2].s.phase.tag,
            "Closed" => "Closed",
            phase => panic!("incomplete selection history at {phase}"),
        }
    }

    fn stops_at(&self, phase: &str) -> bool {
        self.states
            .windows(2)
            .any(|p| p[0].s.phase.tag == phase && p[1].s.phase.tag == "Closing")
    }

    fn edits(&self, from: &str, to: &str) -> Vec<(Utf8PathBuf, Vec<u8>)> {
        let Some(row) = self.states.iter().rev().find(|r| r.s.phase.tag == to) else {
            return Vec::new();
        };
        files(&row.s.changed)
            .into_iter()
            .zip(files(self.before(from)))
            .filter_map(|(new, old)| (new != old).then_some(new))
            .collect()
    }
}

fn child(name: &str) -> Vec<String> {
    vec![
        std::env::current_exe()
            .unwrap()
            .into_os_string()
            .into_string()
            .unwrap(),
        "--ignored".into(),
        "--exact".into(),
        format!("shell::tests::selection_trace::{name}"),
    ]
}

fn receipt(phase: &str) {
    let id = std::env::var("HOIMIN_ENVIRONMENT_ID").unwrap();
    let mut file = fs::OpenOptions::new()
        .append(true)
        .create(true)
        .open("../calls")
        .unwrap();
    writeln!(file, "{phase} {id}").unwrap();
}

#[test]
#[ignore = "selected database create hook"]
fn database() {
    receipt("Database");
}

#[test]
#[ignore = "selected queue create hook"]
fn queue() {
    receipt("Queue");
}

#[test]
#[ignore = "reset hook on the reserved worker"]
fn reset() {
    receipt("reset");
}

#[test]
#[ignore = "release the reserved worker"]
fn destroy() {
    receipt("destroy");
}

#[test]
#[ignore = "run once on the baseline and once on the selected mutant"]
fn test_child() {
    assert!(std::path::Path::new("calc.py").is_file());
}

fn files(c: &Changes) -> [(Utf8PathBuf, Vec<u8>); 3] {
    let command = |name: &str| serde_json::to_string(&child(name)).unwrap();
    let section = |name: &str| {
        format!(
            "[tool.hoimin.environments.{name}]\ninputs=['./seed.sql','seed.sql','hook.py']\ncreate={}\nreset={}\ndestroy={}\n",
            command(name),
            command("reset"),
            command("destroy")
        )
    };
    let project = format!(
        "{}{}# changed={}\n",
        section("database"),
        section("queue"),
        c.project
    );
    [
        ("pyproject.toml".into(), project.into_bytes()),
        (
            "hook.py".into(),
            format!("# changed={}\n", c.hook).into_bytes(),
        ),
        (
            "seed.sql".into(),
            format!("-- changed={}\n", c.seed).into_bytes(),
        ),
    ]
}

fn install(root: &Utf8Path, changes: &Changes) {
    for (path, bytes) in files(changes) {
        fs::write(root.join(path), bytes).unwrap();
    }
}

async fn prepare(root: &Utf8Path, trace: &Trace) -> Result<Option<VerifiedExecution>, PlanError> {
    let mut argv = [
        "hoimin",
        "plan",
        "--root",
        root.as_str(),
        "--file",
        "calc.py",
        "--jobs",
        "1",
        "--min-free-space",
        "1B",
        "--operators",
        "binary_add_sub",
        "--allow-best-effort-memory",
    ]
    .map(OsString::from)
    .to_vec();
    let name = &trace.last().name.tag;
    if name != "Plain" {
        argv.extend(["--environment".into(), name.to_lowercase().into()]);
    }
    if trace.last().conflict {
        argv.extend(["--fingerprint-file", "seed.sql"].map(OsString::from));
    }
    argv.push("--".into());
    argv.extend(child("test_child").into_iter().map(OsString::from));
    let ParsedCommand::Plan(request) = parse_from(argv).unwrap() else {
        panic!("expected plan")
    };
    let (config, discovery) = request.into_configs().unwrap();
    if trace.last().conflict {
        // The plan API has no per-read callback. Exercise its resolver at
        // the three exact reads of a single path (versions 0, 1, 0).
        let config = prepare_run_config(config).unwrap();
        let count = std::cell::Cell::new(0);
        let result = crate::fingerprint_inputs::resolve_config_controlled(&config, &|| {
            let i = count.get();
            count.set(i + 1);
            if i == 3 || i == 4 {
                fs::write(root.join("seed.sql"), format!("-- changed={}\n", i == 3)).unwrap();
            }
            false
        });
        assert!(
            matches!(result, Err(crate::fingerprint_inputs::FingerprintInputError::Changed(ref p)) if p == "seed.sql"),
            "{result:?}"
        );
        return Ok(None);
    }
    let planned = crate::plan::create(config, discovery).await?;
    let [candidate] = planned.manifest.candidates.as_slice() else {
        panic!("expected one mutation")
    };
    let path = root.parent().unwrap().join("plan.json");
    fs::write(&path, serde_json::to_vec(&planned.manifest).unwrap()).unwrap();
    install(root, trace.before("Planned"));
    let plan = crate::plan::prepare_verify(&path, std::slice::from_ref(&candidate.id)).await?;
    Ok(Some(plan.into_execution()))
}

async fn execute(root: &Utf8Path, trace: &Trace, verified: VerifiedExecution) -> &'static str {
    let stop = trace.stops_at("Published");
    let after_originals = trace.last().name.tag != "Plain" && trace.stops_at("Admitted");
    let after = trace.edits("Validated", "Published");
    let (mut control, pause) = if stop || !after.is_empty() {
        let (control, pause) = RunControl::with_materialization_pause(0);
        (control, Some(pause))
    } else {
        (RunControl::new(), None)
    };
    if after_originals {
        control.cancel_preparation_at = Some(RunPreparationCheckpoint::AfterOriginals);
    }
    let config = verified.config;
    let timing = PreparationToken::new(config.limits.total_timeout.get(), control.clone());
    let mut interrupts = crate::interrupt::InterruptMonitor::spawn();
    install(root, trace.before("Verified"));
    let (setup, monitor) =
        match prepare_loop_context(&config, &control, &timing, &mut interrupts).await {
            Ok(pair) => pair,
            Err(PreparationError::Failed(e))
                if e.contains("pyproject.toml changed after preparation") =>
            {
                return "Verified";
            }
            Err(e) => panic!("unexpected setup failure {e:?}"),
        };
    let stderr = CollectingWriter::default();
    let mut context = ShellContext::from_prepared(setup, Vec::new(), stderr.clone());
    context.metrics_protected_inputs = verified.manifest_inputs;
    let process = Arc::clone(&context.process);
    install(root, trace.before("Loaded"));
    let published = Arc::new(AtomicBool::new(false));
    context.workspace_mut().preflight_probe = Some(crate::workspace::PreflightProbe {
        before: trace.edits("Loaded", "Copied"),
        after: trace.edits("Copied", "Validated"),
        published: Arc::clone(&published),
    });
    let observer = control.clone();
    let root = root.to_owned();
    let controller = pause.map(|mut gate| {
        let root = root.clone();
        let control = control.clone();
        tokio::task::spawn_blocking(move || {
            gate.wait_until_entered(Duration::from_secs(10)).unwrap();
            let _release = gate.release_guard();
            for (path, bytes) in after {
                fs::write(root.join(path), bytes).unwrap();
            }
            if stop {
                control.cancel();
            }
        })
    });
    let exit = Box::pin(run_loop_context(
        config,
        context,
        control,
        verified.selection,
        Some(verified.fingerprint_copy_inputs),
        timing,
        interrupts,
        monitor,
    ))
    .await
    .into_result();
    if let Some(task) = controller {
        task.await.unwrap();
    }
    let errors = String::from_utf8(stderr.snapshot()).unwrap();
    check_leases(&root, trace, &process, &errors);
    let published = published.load(Ordering::Acquire);
    assert_eq!(
        published,
        trace.states.iter().any(|r| r.s.phase.tag == "Published"),
        "{errors}"
    );
    if errors.contains("workspace.original.changed") {
        assert_eq!(observer.max_process_tasks(), 0);
        assert_eq!(exit, Ok(2));
        return if published { "Published" } else { "Validated" };
    }
    if errors.contains("plan.fingerprint_input.changed") {
        assert_eq!(observer.max_process_tasks(), 0);
        assert_eq!(exit, Ok(2));
        return "Copied";
    }
    let stop = stop || after_originals;
    assert_eq!(exit, Ok(if stop { 130 } else { 0 }), "{errors}");
    assert_eq!(observer.max_process_tasks(), usize::from(!stop));
    "Closed"
}

fn check_leases(root: &Utf8Path, trace: &Trace, process: &ProcessHandler, errors: &str) {
    let leases = process.settled_environment_ids();
    assert_eq!(
        leases.is_some(),
        trace.last().name.tag != "Plain",
        "{errors}"
    );
    let ids = leases.unwrap_or_default();
    assert_eq!(
        ids.len().to_string(),
        trace.last().reserved.value,
        "{errors}"
    );
    assert_eq!(ids.len().to_string(), trace.last().submitted.value);
    let log = root.parent().unwrap().join("calls");
    if let [id] = ids.as_slice() {
        let calls = fs::read_to_string(log).unwrap();
        assert_eq!(
            calls,
            format!("{} {id}\nreset {id}\ndestroy {id}\n", trace.last().name.tag)
        );
    } else {
        assert!(!log.try_exists().unwrap());
    }
}

async fn replay(trace: &Trace) -> &'static str {
    let dir = tempfile::tempdir().unwrap();
    let base = Utf8Path::from_path(dir.path()).unwrap();
    let root = base.join("project");
    fs::create_dir(&root).unwrap();
    fs::write(root.join("calc.py"), "def calc(x):\n    return x + 1\n").unwrap();
    install(&root, &Changes::default());
    match prepare(&root, trace).await {
        Err(PlanError::FingerprintInput(e)) if e.contains("environments.missing") => "Planning",
        Err(PlanError::FingerprintInputChanged(_)) => "Planned",
        Err(e) => panic!("unexpected plan error {e:?}"),
        Ok(None) => "Planning",
        Ok(Some(verified)) => Box::pin(execute(&root, trace, verified)).await,
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn selection_traces_match_real_reservations() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../formal/quint/traces");
    let mut paths = fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap().path())
        .filter(|p| {
            p.file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("environment_selection_")
                && p.to_string_lossy().ends_with(".itf.json")
        })
        .collect::<Vec<_>>();
    paths.sort();
    assert_eq!(paths.len(), 18);
    for path in paths {
        let trace: Trace = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        eprintln!("checking {}", path.display());
        assert_eq!(
            Box::pin(replay(&trace)).await,
            trace.outcome(),
            "{}",
            path.display()
        );
    }
}
