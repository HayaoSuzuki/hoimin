use hoimin_cli::run_from;

#[tokio::test]
async fn reduce_help_is_available() {
    // Arrange
    let args = ["hoimin", "reduce", "--help"];
    // Act
    let code = run_from(args).await;
    // Assert
    assert_eq!(code, 0);
}

struct Project {
    root: tempfile::TempDir,
    artifacts: tempfile::TempDir,
    plan: std::path::PathBuf,
    candidate: String,
}
impl Project {
    async fn new(checks: &str) -> Self {
        let project = tempfile::tempdir().unwrap();
        let artifacts = tempfile::tempdir().unwrap();
        std::fs::write(
            project.path().join("subject.py"),
            "def value():\n    return 1\n",
        )
        .unwrap();
        std::fs::write(project.path().join("checks.py"), checks).unwrap();
        let plan = artifacts.path().join("plan.json");
        let python = std::env::var_os("PYTHON")
            .unwrap_or_else(|| if cfg!(windows) { "python" } else { "python3" }.into());
        let args = vec![
            "hoimin".into(), "plan".into(), "--root".into(), project.path().as_os_str().to_owned(),
            "--file".into(), "subject.py".into(), "--operators".into(), "integer_literal_neighbor".into(),
            "--allow-best-effort-memory".into(), "--min-free-space".into(), "1".into(),
            "--".into(), python, "-c".into(),
            "import runpy; ns=runpy.run_path('checks.py'); [v() for k,v in ns.items() if k.startswith('test_')]".into(),
        ];
        assert_eq!(
            hoimin_cli::run_with_writers(
                args,
                std::fs::File::create(&plan).unwrap(),
                std::io::stderr()
            )
            .await,
            0
        );
        let manifest: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&plan).unwrap()).unwrap();
        let candidate = manifest["candidates"][0]["id"].as_str().unwrap().into();
        Self {
            root: project,
            artifacts,
            plan,
            candidate,
        }
    }
    async fn reduce(&self, selector: &str, percent: &str, budget: &str) -> i32 {
        run_from(self.reduce_args(selector, percent, budget)).await
    }
    fn reduce_args(&self, selector: &str, percent: &str, budget: &str) -> Vec<std::ffi::OsString> {
        vec![
            "hoimin".into(),
            "reduce".into(),
            self.plan.as_os_str().to_owned(),
            "--candidate".into(),
            self.candidate.clone().into(),
            "--test".into(),
            selector.into(),
            "--total-timeout".into(),
            budget.into(),
            "--min-reduction".into(),
            percent.into(),
            "--output".into(),
            self.artifacts.path().join("reduced").into_os_string(),
        ]
    }
}
const REDUNDANT: &str = "from subject import value\nimport time\ndef test_keep():\n    assert value() == 1\ndef test_slow():\n    time.sleep(0.08)\n    assert value() == 1\n";

#[tokio::test]
async fn reduce_rejects_unit_suffixes_before_creating_artifacts() {
    let project = Project::new(REDUNDANT).await;
    let exit = project.reduce("checks.py:test_slow", "5", "10s").await;
    assert_eq!(exit, 2);
    assert!(!project.artifacts.path().join("reduced").exists());
}

#[rstest::rstest]
#[case(include_str!("../../../formal/quint/traces/reduce_preflight_failure_ownedStep_0.itf.json"))]
#[case(include_str!("../../../formal/quint/traces/reduce_preflight_failure_copyStep_0.itf.json"))]
#[tokio::test]
async fn saved_preflight_limits_report_capacity_stops(#[case] trace: &str) {
    let trace: serde_json::Value = serde_json::from_str(trace).unwrap();
    let expected = &trace["states"].as_array().unwrap().last().unwrap()["s"];
    let expected_code: i32 = expected["exit"]["#bigint"]
        .as_str()
        .unwrap()
        .parse()
        .unwrap();
    let (limit, reason) = match expected["failure"]["tag"].as_str().unwrap() {
        "OwnedLimit" => ("max_workspace_size", "workspace.size.exceeded"),
        "CopyLimit" => ("max_copy_size", "workspace.copy.limit"),
        tag => panic!("unexpected preflight failure {tag}"),
    };
    let project = Project::new(REDUNDANT).await;
    std::fs::write(project.root.path().join("support.dat"), [b'x'; 8192]).unwrap();
    let mut manifest: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&project.plan).unwrap()).unwrap();
    manifest["normalized_config"]["limits"][limit] = 1024.into();
    std::fs::write(&project.plan, serde_json::to_vec(&manifest).unwrap()).unwrap();

    let code = project.reduce("checks.py:test_slow", "5", "30000").await;

    let report = project.artifacts.path().join("reduced/report.json");
    assert_eq!(code, expected_code);
    assert!(
        !project
            .artifacts
            .path()
            .join("reduced/execution-0.bin")
            .exists()
    );
    assert_eq!(report.exists(), expected["reported"].as_bool().unwrap());
    let body: serde_json::Value = serde_json::from_slice(&std::fs::read(report).unwrap()).unwrap();
    assert_eq!(body["stop"]["exit_code"], expected_code);
    assert!(body["stop"]["reason"].as_str().unwrap().contains(reason));
}

#[rstest::rstest]
#[case("max_workspace_size")]
#[case("max_copy_size")]
#[tokio::test]
async fn saved_reserve_stops_root_creation_and_report_publication(#[case] limit: &str) {
    let project = Project::new(REDUNDANT).await;
    std::fs::write(project.root.path().join("support.dat"), [b'x'; 8192]).unwrap();
    let mut manifest: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&project.plan).unwrap()).unwrap();
    let limits = &mut manifest["normalized_config"]["limits"];
    limits[limit] = 1024.into();
    limits["min_free_space"] = u64::MAX.into();
    std::fs::write(&project.plan, serde_json::to_vec(&manifest).unwrap()).unwrap();
    let stderr = project.artifacts.path().join("stderr");

    let code = hoimin_cli::run_with_writers(
        project.reduce_args("checks.py:test_slow", "5", "30000"),
        std::io::sink(),
        std::fs::File::create(&stderr).unwrap(),
    )
    .await;

    assert_eq!(code, 4);
    let diagnostic = std::fs::read_to_string(stderr).unwrap();
    assert!(diagnostic.contains(hoimin_core::FILESYSTEM_RESERVE_REACHED));
    assert!(diagnostic.contains("setup report unavailable, disk policy exceeded"));
    let output = project.artifacts.path().join("reduced");
    assert_eq!(std::fs::read_dir(output).unwrap().count(), 0);
}

#[tokio::test]
async fn redundant_definition_produces_verified_unapplied_diff() {
    // Arrange
    let checks = format!(
        "from pathlib import Path\nimport sys\nsys.stdout.buffer.write(Path(__file__).read_bytes())\n{REDUNDANT}"
    );
    let project = Project::new(&checks).await;
    let output = project.artifacts.path().join("reduced");
    let patch_target = tempfile::tempdir().unwrap();
    let patched_path = patch_target.path().join("checks.py");
    std::fs::write(&patched_path, &checks).unwrap();
    // Act
    let code = project.reduce("checks.py:test_slow", "5", "30000").await;
    // Assert
    assert_eq!(code, 0);
    assert_eq!(
        std::fs::read(project.root.path().join("checks.py")).unwrap(),
        checks.as_bytes()
    );
    let report: serde_json::Value =
        serde_json::from_slice(&std::fs::read(output.join("report.json")).unwrap()).unwrap();
    let best = &report["best"];
    let trials = report["trials"].as_array().unwrap();
    let trial = trials
        .iter()
        .find(|trial| trial["proposal"] == *best)
        .expect("report must include the trial for its best proposal");
    let evaluated = trials
        .iter()
        .find(|trial| trial["id"] == best["id"] && trial["status"] == "evaluating")
        .expect("report must include the candidate submitted for evaluation");
    assert_eq!(evaluated["variant_hashes"], trial["variant_hashes"]);
    assert_eq!(trial["checks"]["certified"], true);
    assert_eq!(best["pairCount"], 3);
    assert_eq!(report["diff"], "proposal.diff");
    let applied = std::process::Command::new("git")
        .arg("apply")
        .arg(output.join("proposal.diff"))
        .current_dir(patch_target.path())
        .output()
        .unwrap();
    assert!(
        applied.status.success(),
        "{}",
        String::from_utf8_lossy(&applied.stderr)
    );
    let patched = std::fs::read(patched_path).unwrap();
    assert_ne!(patched, checks.as_bytes());
    assert_eq!(
        trial["variant_hashes"],
        serde_json::json!([{"path":"checks.py", "blake3":blake3::hash(&patched).to_hex().to_string()}])
    );
    let measured_sources: Vec<_> = report["observations"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|observation| {
            observation["variant"] == best["id"] && observation["mutant"].is_null()
        })
        .map(|observation| {
            std::fs::read(output.join(observation["output"].as_str().unwrap())).unwrap()
        })
        .collect();
    // Three exploration runs and three final measurements use the certified variant.
    assert_eq!(measured_sources, vec![patched; 6]);
}

#[rstest::rstest]
#[case("0")]
#[case("100")]
#[case("-1")]
#[case("NaN")]
#[tokio::test]
async fn invalid_percentage_is_input_error(#[case] percent: &str) {
    // Arrange
    let project = Project::new(REDUNDANT).await;
    // Act
    let code = project
        .reduce("checks.py:test_slow", percent, "10000")
        .await;
    // Assert
    assert_eq!(code, 2);
}

#[tokio::test]
async fn loss_of_original_kill_produces_no_diff() {
    // Arrange
    let project =
        Project::new("from subject import value\ndef test_only():\n    assert value() == 1\n")
            .await;
    // Act
    let code = project.reduce("checks.py:test_only", "5", "20000").await;
    // Assert
    assert_eq!(
        (
            code,
            project
                .artifacts
                .path()
                .join("reduced/proposal.diff")
                .exists()
        ),
        (0, false)
    );
}

#[tokio::test]
async fn report_failure_preserves_a_diff_the_session_did_not_publish() {
    // Arrange
    // The test child creates the conflicts after reduce opens its fresh output directory.
    let project = Project::new(REDUNDANT).await;
    let output = project.artifacts.path().join("reduced");
    let checks = format!(
        "from pathlib import Path\noutput = Path({:?})\n(output / 'proposal.diff').write_bytes(b'independent diff')\n(output / 'report.json').write_bytes(b'independent report')\ndef test_fails():\n    assert False\n",
        output.to_str().unwrap(),
    );
    std::fs::write(project.root.path().join("checks.py"), checks).unwrap();
    let stderr = project.artifacts.path().join("stderr");
    // Act
    let code = hoimin_cli::run_with_writers(
        project.reduce_args("checks.py:test_fails", "5", "20000"),
        std::io::sink(),
        std::fs::File::create(&stderr).unwrap(),
    )
    .await;
    // Assert
    assert_eq!(code, 2);
    let diagnostic = std::fs::read_to_string(stderr).unwrap();
    assert!(diagnostic.contains("original_baseline_failed"));
    assert!(diagnostic.contains("report.json unavailable"));
    assert_eq!(
        std::fs::read(output.join("report.json")).unwrap(),
        b"independent report"
    );
    assert_eq!(
        std::fs::read(output.join("proposal.diff"))
            .expect("rollback must preserve an independently created diff"),
        b"independent diff"
    );
}

#[tokio::test]
async fn editing_mutation_source_is_input_error() {
    // Arrange
    let project = Project::new(REDUNDANT).await;
    // Act
    let code = project.reduce("subject.py:value", "5", "10000").await;
    // Assert
    assert_eq!(code, 2);
}

#[rstest::rstest]
#[case("subject.py")]
#[case("helper.txt")]
#[tokio::test]
async fn changed_original_snapshot_suppresses_diff(#[case] changed: &str) {
    // Arrange
    let project = Project::new(REDUNDANT).await;
    let changed_path = project.root.path().join(changed);
    let checks = format!(
        "from pathlib import Path\nPath({:?}).write_text('changed')\n{REDUNDANT}",
        changed_path.to_str().unwrap()
    );
    std::fs::write(project.root.path().join("helper.txt"), "original").unwrap();
    std::fs::write(project.root.path().join("checks.py"), checks).unwrap();
    // Act
    let code = project.reduce("checks.py:test_slow", "5", "30000").await;
    // Assert
    assert_eq!(
        (
            code,
            project
                .artifacts
                .path()
                .join("reduced/proposal.diff")
                .exists()
        ),
        (3, false)
    );
}

#[tokio::test]
async fn grouped_failure_is_split_without_combining_independent_deletions() {
    // Arrange
    let project=Project::new("from subject import value\nimport time\ndef test_a():\n    time.sleep(0.08)\n    assert value() == 1\ndef test_b():\n    time.sleep(0.08)\n    assert value() == 1\n").await;
    // Act
    let code = project.reduce("checks.py:test_*", "5", "30000").await;
    // Assert
    let report: serde_json::Value = serde_json::from_slice(
        &std::fs::read(project.artifacts.path().join("reduced/report.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(
        (code, report["best"]["removed"].as_array().unwrap().len()),
        (0, 1)
    );
}

#[tokio::test]
async fn total_deadline_stops_original_execution_without_diff() {
    // Arrange
    let project = Project::new("import time\ndef test_wait():\n    time.sleep(5)\n").await;
    // Act
    let code = project.reduce("checks.py:test_wait", "5", "200").await;
    // Assert
    assert_eq!(
        (
            code,
            project
                .artifacts
                .path()
                .join("reduced/proposal.diff")
                .exists()
        ),
        (4, false)
    );
}

#[rstest::rstest]
#[case("def test_fail():\n    assert False\n", "checks.py:test_fail")]
#[case("def test_no_kill():\n    pass\n", "checks.py:test_no_kill")]
#[tokio::test]
async fn unusable_original_suite_never_starts_reduction(
    #[case] checks: &str,
    #[case] selector: &str,
) {
    // Arrange
    let project = Project::new(checks).await;
    // Act
    let code = project.reduce(selector, "5", "10000").await;
    // Assert
    assert_eq!(
        (
            code,
            project
                .artifacts
                .path()
                .join("reduced/proposal.diff")
                .exists()
        ),
        (2, false)
    );
}

#[tokio::test]
async fn insufficient_confirmation_reserve_is_reported_as_incomplete() {
    // Arrange
    let project = Project::new(REDUNDANT).await;
    // Act
    let code = project.reduce("checks.py:test_slow", "5", "700").await;
    // Assert
    assert_eq!(
        (
            code,
            project
                .artifacts
                .path()
                .join("reduced/proposal.diff")
                .exists()
        ),
        (4, false)
    );
}

#[tokio::test]
async fn reduction_preserves_workspace_execution_metadata() {
    // Arrange
    let project = Project::new(concat!(
        "from subject import value\n",
        "import os, time\n",
        "assert os.environ['HOIMIN_RUN_ID']\n",
        "assert os.path.samefile(os.environ['HOIMIN_WORKER_ROOT'], os.getcwd())\n",
        "def test_keep():\n",
        "    assert os.getenv('HOIMIN_MUTANT_ID') is None or value() == 1\n",
        "def test_slow():\n",
        "    time.sleep(0.08)\n",
        "    assert os.getenv('HOIMIN_MUTANT_ID') is None or value() == 1\n",
    ))
    .await;
    // Act
    let code = project.reduce("checks.py:test_slow", "5", "30000").await;
    // Assert
    assert_eq!(
        (
            code,
            project
                .artifacts
                .path()
                .join("reduced/proposal.diff")
                .exists()
        ),
        (0, true)
    );
}

fn mutant_timeouts(report: &serde_json::Value) -> std::collections::BTreeSet<u64> {
    report["observations"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|observation| !observation["mutant"].is_null())
        .map(|observation| observation["timeout_ns"].as_u64().unwrap())
        .collect()
}

#[rstest::rstest]
#[case(hoimin_core::MutantTimeout::Auto)]
#[case(hoimin_core::MutantTimeout::Fixed(hoimin_core::NonZeroDuration::new(std::time::Duration::from_millis(1234)).unwrap()))]
#[tokio::test]
async fn selected_timeout_is_frozen_for_every_mutant_execution(
    #[case] policy: hoimin_core::MutantTimeout,
) {
    // Arrange
    let project = Project::new(REDUNDANT).await;
    let mut manifest: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&project.plan).unwrap()).unwrap();
    manifest["normalized_config"]["limits"]["mutant_timeout"] =
        serde_json::to_value(policy).unwrap();
    std::fs::write(&project.plan, serde_json::to_vec(&manifest).unwrap()).unwrap();
    // Act
    let code = project.reduce("checks.py:test_slow", "5", "30000").await;
    // Assert
    let report: serde_json::Value = serde_json::from_slice(
        &std::fs::read(project.artifacts.path().join("reduced/report.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(code, 0);
    assert_eq!(
        mutant_timeouts(&report),
        std::collections::BTreeSet::from([report["frozen_mutant_timeout_ns"].as_u64().unwrap()])
    );
}
