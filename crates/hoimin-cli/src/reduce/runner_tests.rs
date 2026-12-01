use super::*;
use crate::reduce::ReduceArgs;
use crate::reduce::artifacts::ARTIFACT_STAGE_PREFIX;
use crate::reduce::final_report::encode_report;
use crate::reduce::session::{
    DiffRenderer, FinalizationStops, finish_runner, publish_final_artifacts,
    resolve_final_integrity,
};
use hoimin_core::DiskPolicy;
use std::sync::atomic::{AtomicBool, Ordering};

fn arm_trial_fault(
    runner: &mut Runner,
    point: &'static str,
    action: impl FnOnce() -> std::io::Result<()> + Send + 'static,
) -> Arc<AtomicBool> {
    let reached = Arc::new(AtomicBool::new(false));
    let recorded = Arc::clone(&reached);
    runner.trial_io_fault = Some((
        point,
        Box::new(move || {
            recorded.store(true, Ordering::Release);
            action()
        }),
    ));
    reached
}

async fn runner_fixture() -> (tempfile::TempDir, tempfile::TempDir, Runner) {
    runner_with_command(vec!["unused-test-command".into()]).await
}

async fn runner_with_command(
    command: Vec<OsString>,
) -> (tempfile::TempDir, tempfile::TempDir, Runner) {
    let (project, output, input) = runner_input(command).await;
    let artifacts = Artifacts::create(&input.output).unwrap();
    let start = Instant::now();
    let runner = Runner::new_for_test(
        &input,
        artifacts,
        start,
        start + Duration::from_secs(60),
        output.path().to_path_buf(),
        crate::interrupt::InterruptMonitor::spawn(),
        None,
    )
    .await
    .unwrap();
    (project, output, runner)
}

async fn runner_input(command: Vec<OsString>) -> (tempfile::TempDir, tempfile::TempDir, Input) {
    runner_input_with_disk_limits(command, 1, None).await
}

pub(super) async fn runner_input_with_disk_limits(
    command: Vec<OsString>,
    reserve: u64,
    max_owned_bytes: Option<u64>,
) -> (tempfile::TempDir, tempfile::TempDir, Input) {
    let project = tempfile::tempdir().unwrap();
    let output = tempfile::tempdir().unwrap();
    std::fs::write(project.path().join("subject.py"), "value = 1\n").unwrap();
    std::fs::write(project.path().join("checks.py"), "def test_value(): pass\n").unwrap();
    let plan = output.path().join("plan.json");
    let mut args = vec![
        "hoimin".into(),
        "plan".into(),
        "--root".into(),
        project.path().as_os_str().to_owned(),
        "--file".into(),
        "subject.py".into(),
        "--operators".into(),
        "integer_literal_neighbor".into(),
        "--allow-best-effort-memory".into(),
        "--min-free-space".into(),
        reserve.to_string().into(),
    ];
    if let Some(limit) = max_owned_bytes {
        args.extend(["--max-workspace-size".into(), limit.to_string().into()]);
    }
    args.push("--".into());
    args.extend(command);
    assert_eq!(
        crate::run_with_writers(args, std::fs::File::create(&plan).unwrap(), std::io::sink()).await,
        0
    );
    let manifest: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&plan).unwrap()).unwrap();
    let input = Input::prepare(
        Arc::new(ReduceArgs {
            plan,
            candidate: vec![manifest["candidates"][0]["id"].as_str().unwrap().to_owned()],
            test: vec!["checks.py:test_value".into()],
            keep: vec![],
            total_timeout: "60s".into(),
            min_reduction: "5".into(),
            output: output.path().join("reduction"),
        }),
        None,
    )
    .await
    .unwrap();
    (project, output, input)
}

fn has_child_with_prefix(root: &camino::Utf8Path, prefix: &str) -> bool {
    std::fs::read_dir(root).unwrap().any(|entry| {
        entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with(prefix)
    })
}

#[rstest::rstest]
#[case::metadata("metadata", include_str!("../../../../formal/quint/traces/reduce_preparation_capacity_metadataStep_0.itf.json"))]
#[case::output("output", include_str!("../../../../formal/quint/traces/reduce_preparation_capacity_outputStep_0.itf.json"))]
#[case::between_copies("between", include_str!("../../../../formal/quint/traces/reduce_preparation_capacity_workerRecheckStep_0.itf.json"))]
#[tokio::test]
async fn preparation_admits_copies_against_all_owned_bytes(
    #[case] occupied: &str,
    #[case] trace: &str,
) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let marker_bytes = {
        let parent = tempfile::tempdir().unwrap();
        let coordinator = crate::workspace::ManagedRootCoordinator::open(
            camino::Utf8Path::from_path(parent.path()).unwrap(),
        )
        .unwrap();
        let output = tempfile::tempdir().unwrap();
        let output = crate::workspace::RootCapability::open(
            camino::Utf8Path::from_path(output.path()).unwrap(),
        )
        .unwrap();
        let budget = crate::workspace::RunRootMarkerBudget::measure(
            &output,
            DiskPolicy {
                max_owned_bytes: std::num::NonZeroU64::MAX,
                min_free_bytes: 1.try_into().unwrap(),
            },
        )
        .unwrap();
        let root = ManagedRunRoot::create_with_marker_budget(
            &coordinator,
            crate::workspace::OwnerKind::PublicExecution,
            Some(budget),
        )
        .unwrap();
        let meter = DiskMeter::new(vec![root.disk_capability().unwrap()], SystemAvailableSpace);
        meter.measure().unwrap().owned_bytes
    };
    // The reservation projects the largest decimal encoding of two u64 lease identifiers.
    let marker_allowance = marker_bytes + 40;
    let limit = if occupied == "metadata" {
        marker_allowance + 1
    } else {
        4096
    };
    let (project, output, input) =
        runner_input_with_disk_limits(vec!["unused-test-command".into()], 1, Some(limit)).await;
    std::fs::write(project.path().join("support.dat"), [b'x'; 64]).unwrap();
    let artifacts = Artifacts::create(&input.output).unwrap();
    let occupied_file = vec![b'x'; usize::try_from(limit - marker_allowance - 1).unwrap()];
    if occupied == "output" {
        artifacts.write("occupied", &occupied_file).unwrap();
    }
    let (observed, observation) = std::sync::mpsc::channel();
    let during = (occupied == "between").then(|| artifacts.clone());
    let start = Instant::now();

    let result = Runner::new_for_test(
        &input,
        artifacts,
        start,
        start + Duration::from_secs(30),
        output.path().to_path_buf(),
        crate::interrupt::InterruptMonitor::spawn(),
        Some(PreparationHook::AfterPreflight(Box::new(move |root| {
            assert!(has_child_with_prefix(root.path(), "snapshot-"));
            if let Some(artifacts) = during {
                artifacts.write("occupied", &occupied_file).unwrap();
            }
            observed.send(()).unwrap();
        }))),
    )
    .await;

    let failure = match result {
        Ok(mut runner) => {
            runner.finish_execution(None).await.unwrap();
            runner.close().await.unwrap();
            panic!("preparation copied data beyond the owned-byte limit");
        }
        Err(failure) => failure,
    };
    assert_eq!(
        observation.try_recv().is_ok(),
        expected["snapshot"].as_bool().unwrap()
    );
    assert_eq!(
        failure.stop.exit_code,
        i32::try_from(crate::quint_itf::number(&expected["exitCode"])).unwrap()
    );
    assert!(
        failure
            .stop
            .reason
            .contains(hoimin_core::WORKSPACE_SIZE_EXCEEDED)
    );
}

#[rstest::rstest]
#[case::refused(false)]
#[case::reclaims(true)]
#[tokio::test]
async fn trial_remeasures_owned_bytes_after_reclaim_before_writing(#[case] reclaims: bool) {
    let limit = 8192;
    let python = std::env::var_os("PYTHON")
        .unwrap_or_else(|| if cfg!(windows) { "python" } else { "python3" }.into());
    let (_project, output, input) =
        runner_input_with_disk_limits(vec![python, "-c".into(), "pass".into()], 1, Some(limit))
            .await;
    let artifacts = Artifacts::create(&input.output).unwrap();
    let start = Instant::now();
    let mut runner = Runner::new_for_test(
        &input,
        artifacts,
        start,
        start + Duration::from_secs(30),
        output.path().to_path_buf(),
        crate::interrupt::InterruptMonitor::spawn(),
        None,
    )
    .await
    .unwrap();
    let remaining = limit - runner.measure().unwrap().owned_bytes;
    assert!(remaining >= 4096);
    let worker = runner.workspace.worker_mut(0).unwrap();
    let path = worker.root().join("checks.py");
    if reclaims {
        let old = vec![b'#'; usize::try_from(remaining - 1024).unwrap()];
        worker.write("checks.py", &old).unwrap();
    }
    let scanned = arm_trial_fault(&mut runner, "workspace.write.owned.measure", move || {
        assert_eq!(std::fs::metadata(path)?.len(), 0);
        Ok(())
    });
    let size = if reclaims { 4096 } else { limit };
    let files = Arc::new(vec![(
        Utf8PathBuf::from("checks.py"),
        vec![b'#'; usize::try_from(size).unwrap()],
    )]);

    let result = runner
        .execute(0, Arc::clone(&files), None, Duration::from_secs(5))
        .await;
    let contents = runner
        .workspace
        .worker(0)
        .unwrap()
        .read("checks.py")
        .unwrap();
    runner
        .finish_execution(result.as_ref().err())
        .await
        .unwrap();
    runner.close().await.unwrap();

    assert!(scanned.load(Ordering::Acquire));
    if reclaims {
        result.unwrap();
        assert_eq!(contents, files[0].1);
    } else {
        let stop = result.unwrap_err();
        assert_eq!(stop.exit_code, 4, "{stop:?}");
        assert!(stop.reason.contains(hoimin_core::WORKSPACE_SIZE_EXCEEDED));
        assert!(
            contents.is_empty(),
            "wrote {} bytes before rejecting",
            contents.len()
        );
    }
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_worker_write_reserve_restoreStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_worker_write_reserve_editStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_worker_write_reserve_mutationStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_worker_write_reserve_reclaimedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_worker_write_reserve_measurementFailedStep_0.itf.json"))]
#[tokio::test]
async fn quint_reduce_worker_write_reserve_guards_each_operation(#[case] trace: &str) {
    let states = crate::quint_itf::states(trace);
    let expected = &states.last().unwrap()["s"];
    let stage = expected["operation"]["tag"].as_str().unwrap();
    let measured = expected["measured"].as_bool().unwrap();
    let written = expected["written"].as_bool().unwrap();
    let python = std::env::var_os("PYTHON")
        .unwrap_or_else(|| if cfg!(windows) { "python" } else { "python3" }.into());
    let (_project, output, input) = runner_input(vec![python, "-c".into(), "pass".into()]).await;
    let artifacts = Artifacts::create(&input.output).unwrap();
    let start = Instant::now();
    let mut runner = Runner::new_for_test(
        &input,
        artifacts,
        start,
        start + Duration::from_secs(30),
        output.path().to_path_buf(),
        crate::interrupt::InterruptMonitor::spawn(),
        None,
    )
    .await
    .unwrap();
    let worker = runner.workspace.worker_mut(0).unwrap();
    if stage == "Restore" {
        worker.write("checks.py", b"changed").unwrap();
    }
    if !written {
        worker.set_test_write_reserve(std::num::NonZeroU64::MAX);
    }
    let file = if stage == "Mutation" {
        "subject.py"
    } else {
        "checks.py"
    };
    let destination = worker.root().join(file);
    let sampled = arm_trial_fault(&mut runner, "worker.reserve.measure", move || {
        assert_eq!(std::fs::metadata(destination)?.len(), 0);
        if measured {
            Ok(())
        } else {
            Err(std::io::Error::other("capacity sample failed"))
        }
    });
    let files = (stage == "Edit").then(|| (Utf8PathBuf::from(file), b"edited".to_vec()));
    let candidate = (stage == "Mutation").then_some(&input.candidates[0]);

    let result = runner
        .execute(
            0,
            Arc::new(files.into_iter().collect()),
            candidate,
            Duration::from_secs(5),
        )
        .await;
    assert!(sampled.load(Ordering::Acquire));
    if !written && stage == "Restore" {
        assert!(runner.workspace.worker(0).is_none());
    } else {
        let worker = runner.workspace.worker(0).unwrap();
        let payload: &[u8] = if written { b"edited" } else { b"" };
        assert_eq!(worker.read(file).unwrap(), payload);
    }
    runner
        .finish_execution(result.as_ref().err())
        .await
        .unwrap();
    runner.close().await.unwrap();

    let launched = expected["phase"]["tag"] == "Launched";
    assert_eq!(!runner.observations.is_empty(), launched);
    if launched {
        result.unwrap();
    } else {
        let stop = result.unwrap_err();
        let code = i32::try_from(crate::quint_itf::number(&expected["stop"])).unwrap();
        assert_eq!(stop.exit_code, code, "{stop:?}");
        let reason = if measured {
            hoimin_core::FILESYSTEM_RESERVE_REACHED
        } else {
            "capacity sample failed"
        };
        assert!(stop.reason.contains(reason));
    }
}

#[tokio::test]
async fn output_growth_stops_before_exceeding_workspace_capacity() {
    let limit = 32 * 1024;
    let python = std::env::var_os("PYTHON")
        .unwrap_or_else(|| if cfg!(windows) { "python" } else { "python3" }.into());
    let command = vec![
        python,
        "-c".into(),
        "import sys; sys.stdout.buffer.write(b'x' * 65536); sys.stdout.flush()".into(),
    ];
    let (_project, output, input) = runner_input_with_disk_limits(command, 1, Some(limit)).await;
    let artifacts = Artifacts::create(&input.output).unwrap();
    let start = Instant::now();
    let mut runner = Runner::new_for_test(
        &input,
        artifacts,
        start,
        start + Duration::from_secs(30),
        output.path().to_path_buf(),
        crate::interrupt::InterruptMonitor::spawn(),
        None,
    )
    .await
    .unwrap();

    let stop = runner
        .execute(0, Arc::new(Vec::new()), None, Duration::from_secs(10))
        .await
        .unwrap_err();
    let spool = runner.spool.as_ref().unwrap();
    let written: u64 = std::fs::read_dir(spool.path())
        .unwrap()
        .map(|entry| entry.unwrap().metadata().unwrap().len())
        .sum();
    let owned = runner.disk_meter().unwrap().measure().unwrap().owned_bytes;
    runner.finish_execution(Some(&stop)).await.unwrap();
    runner.close().await.unwrap();

    assert!(
        written > 0 && owned < limit,
        "output wrote {written} bytes, aggregate {owned}, limit {limit}"
    );
    assert_eq!(stop.exit_code, 4);
    assert!(
        stop.reason.contains(hoimin_core::WORKSPACE_SIZE_EXCEEDED),
        "{stop:?}"
    );
}

#[tokio::test]
async fn preparation_checks_reserve_before_writing_the_snapshot() {
    let (_project, output, input) =
        runner_input_with_disk_limits(vec!["unused-test-command".into()], u64::MAX, None).await;
    let artifacts = Artifacts::create(&input.output).unwrap();
    let (observed, observation) = std::sync::mpsc::channel();
    let start = Instant::now();

    let failure = match Runner::new_for_test(
        &input,
        artifacts,
        start,
        start + Duration::from_secs(30),
        output.path().to_path_buf(),
        crate::interrupt::InterruptMonitor::spawn(),
        Some(PreparationHook::AfterPreflight(Box::new(move |root| {
            assert!(has_child_with_prefix(root.path(), "snapshot-"));
            observed.send(()).unwrap();
        }))),
    )
    .await
    {
        Ok(mut runner) => {
            runner.finish_execution(None).await.unwrap();
            runner.close().await.unwrap();
            panic!("prepared a runner below the filesystem reserve");
        }
        Err(failure) => failure,
    };

    assert!(observation.try_recv().is_err());
    assert_eq!(failure.stop.exit_code, 4);
    assert!(
        failure
            .stop
            .reason
            .contains(hoimin_core::FILESYSTEM_RESERVE_REACHED)
    );
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_workspace_preparation_graceStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_workspace_preparation_retainedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_workspace_preparation_interruptGraceStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_workspace_preparation_interruptRetainedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_workspace_preparation_monitorGraceStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_workspace_preparation_monitorRetainedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_workspace_preparation_monitorInterruptedStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_preparation_ends_without_transferring_late_workspace(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let beyond_grace = expected["root"]["tag"] == "Recoverable";
    let interrupted = expected["cause"]["tag"] == "Interrupted";
    let holding_monitor = history
        .iter()
        .any(|row| row["s"]["owner"]["tag"] == "StartingMonitor");
    let (_project, output, input) = runner_input(vec!["unused-test-command".into()]).await;
    let artifacts = Artifacts::create(&input.output).unwrap();
    let start = Instant::now();
    let deadline = start
        + if interrupted {
            Duration::from_secs(60)
        } else {
            Duration::from_secs(if holding_monitor { 2 } else { 1 })
        };
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    let interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected second interrupt"));
    let (started, mut started_rx) = tokio::sync::oneshot::channel();
    let (release, gate) = std::sync::mpsc::channel();
    let pause = move |root: &ManagedRunRoot| {
        started.send(root.path().to_owned()).unwrap();
        gate.recv_timeout(Duration::from_secs(5)).unwrap();
    };
    let hook = if holding_monitor {
        PreparationHook::BeforeMonitor(Box::new(move |root| {
            pause(root);
            Ok(())
        }))
    } else {
        PreparationHook::AfterPreflight(Box::new(pause))
    };
    let parent = output.path().to_path_buf();
    let mut prepare = tokio::spawn(async move {
        Runner::new_for_test(
            &input,
            artifacts,
            start,
            deadline,
            parent,
            interrupts,
            Some(hook),
        )
        .await
    });
    let root = tokio::select! {
        _ = &mut prepare => panic!("preparation returned before reaching the held startup step"),
        root = &mut started_rx => root.unwrap(),
    };
    assert!(has_child_with_prefix(&root, "snapshot-"));
    assert_eq!(has_child_with_prefix(&root, "worker-"), holding_monitor);
    let stopped_at = if interrupted {
        signals.send(Ok(())).unwrap();
        Instant::now()
    } else {
        deadline
    };
    let cleanup_cutoff = stopped_at + SHUTDOWN_GRACE + Duration::from_millis(250);
    let settled = if beyond_grace {
        Some(tokio::time::timeout_at(cleanup_cutoff, &mut prepare).await)
    } else {
        tokio::select! {
            () = tokio::time::sleep_until(stopped_at + Duration::from_millis(50)) => {},
            _ = &mut prepare => panic!("preparation returned while its owner was held within grace"),
        }
        None
    };
    assert!(root.exists());
    assert!(!crate::workspace::cleanup_marker_authorized(&root));
    release.send(()).unwrap();
    let returned_while_held = settled.as_ref().is_some_and(Result::is_ok);
    let result = match settled {
        Some(Ok(result)) => result,
        _ => tokio::time::timeout(Duration::from_secs(3), &mut prepare)
            .await
            .unwrap(),
    }
    .unwrap();
    assert_eq!(returned_while_held, beyond_grace);
    assert_eq!(expected["waiter"]["tag"], "Stopped");
    let expected_stop = if interrupted {
        (130, "cancelled")
    } else {
        (4, "total_timeout")
    };
    assert_preparation_rolled_back(result, expected_stop, &root, beyond_grace, holding_monitor)
        .await;
}

#[test]
fn quint_reduce_workspace_preparation_drop_queued() {
    use std::future::Future;
    use std::task::{Context, Waker};

    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_workspace_preparation_droppedQueuedStep_0.itf.json"
    ));
    let expected = &history.last().unwrap()["s"];
    let runtime = tokio::runtime::Builder::new_current_thread()
        .max_blocking_threads(1)
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let (_project, _output, input) = runner_input(vec!["unused-test-command".into()]).await;
        let artifacts = Artifacts::create(&input.output).unwrap();
        let preparation_parent = tempfile::tempdir().unwrap();
        let (entered, entered_rx) = tokio::sync::oneshot::channel();
        let (release, gate) = std::sync::mpsc::channel();
        let blocker = tokio::task::spawn_blocking(move || {
            entered.send(()).unwrap();
            gate.recv_timeout(Duration::from_secs(5)).unwrap();
        });
        tokio::time::timeout(Duration::from_secs(2), entered_rx)
            .await
            .unwrap()
            .unwrap();

        let start = Instant::now();
        let (_signals, received) = tokio::sync::mpsc::unbounded_channel();
        let interrupts = crate::interrupt::spawn_test_monitor(received, |_| {
            panic!("unexpected second interrupt")
        });
        let (started, started_rx) = tokio::sync::oneshot::channel();
        let hook = PreparationHook::AfterPreflight(Box::new(move |_| started.send(()).unwrap()));
        let mut preparation = Box::pin(Runner::new_for_test(
            &input,
            artifacts,
            start,
            start + Duration::from_secs(60),
            preparation_parent.path().to_path_buf(),
            interrupts,
            Some(hook),
        ));
        assert!(
            preparation
                .as_mut()
                .poll(&mut Context::from_waker(Waker::noop()))
                .is_pending()
        );
        drop(preparation);
        release.send(()).unwrap();
        blocker.await.unwrap();

        let settled = tokio::time::timeout(Duration::from_secs(2), started_rx)
            .await
            .expect("abandoned preparation settled");
        assert_eq!(
            settled.is_err(),
            expected["owner"]["tag"] == "NotStarted",
            "abandoned preparation started"
        );
        assert_eq!(
            std::fs::read_dir(preparation_parent.path())
                .unwrap()
                .next()
                .is_none(),
            expected["root"]["tag"] == "Absent",
            "abandoned preparation created a managed namespace"
        );
    });
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum UnreadPreparation {
    Abandoned,
    ShutdownAfterDrop,
    ParkedUntilDeadline,
}

struct PreparationReadyWake(tokio::sync::Notify);

impl std::task::Wake for PreparationReadyWake {
    fn wake(self: Arc<Self>) {
        self.0.notify_one();
    }
}

#[rstest::rstest]
#[case::runtime_kept_alive(UnreadPreparation::Abandoned, include_str!("../../../../formal/quint/traces/reduce_workspace_preparation_droppedReadyStep_0.itf.json"))]
#[case::runtime_shutdown(UnreadPreparation::ShutdownAfterDrop, include_str!("../../../../formal/quint/traces/reduce_workspace_preparation_droppedReadyStep_0.itf.json"))]
#[case::parked_until_deadline(UnreadPreparation::ParkedUntilDeadline, include_str!("../../../../formal/quint/traces/reduce_workspace_preparation_parkedDeadlineStep_0.itf.json"))]
#[test]
fn quint_reduce_workspace_preparation_unread_ready(
    #[case] unread: UnreadPreparation,
    #[case] trace: &str,
) {
    use std::future::Future;
    use std::task::{Context, Waker};

    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let reaches_deadline = unread == UnreadPreparation::ParkedUntilDeadline;
    if reaches_deadline {
        assert!(history.iter().any(|row| {
            row["s"]["owner"]["tag"] == "RolledBack" && row["s"]["waiter"]["tag"] == "Waiting"
        }));
        assert_eq!(expected["cause"]["tag"], "Deadline");
    }
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let (_project, _parent, root, probe) = runtime.block_on(async {
        let (project, parent, input) = runner_input(vec!["unused-test-command".into()]).await;
        let artifacts = Artifacts::create(&input.output).unwrap();
        let start = Instant::now();
        let deadline = start + Duration::from_secs(if reaches_deadline { 4 } else { 60 });
        let (_signals, received) = tokio::sync::mpsc::unbounded_channel();
        let interrupts = crate::interrupt::spawn_test_monitor(received, |_| {
            panic!("unexpected second interrupt")
        });
        let (entered, entered_rx) = tokio::sync::oneshot::channel();
        let (release, gate) = std::sync::mpsc::channel();
        let hook = PreparationHook::BeforeMonitor(Box::new(move |root| {
            entered.send(root.path().to_owned()).unwrap();
            gate.recv_timeout(Duration::from_secs(5))
                .map_err(std::io::Error::other)
        }));
        let mut preparation = Box::pin(Runner::new_for_test(
            &input,
            artifacts,
            start,
            deadline,
            parent.path().to_path_buf(),
            interrupts,
            Some(hook),
        ));
        let ready = Arc::new(PreparationReadyWake(tokio::sync::Notify::new()));
        let waker = Waker::from(Arc::clone(&ready));
        assert!(
            preparation
                .as_mut()
                .poll(&mut Context::from_waker(&waker))
                .is_pending()
        );
        let root = tokio::time::timeout(Duration::from_secs(2), entered_rx)
            .await
            .expect("worker reached monitor startup")
            .unwrap();
        release.send(()).unwrap();
        tokio::time::timeout(Duration::from_secs(2), ready.0.notified())
            .await
            .expect("worker finished with an unread preparation result");
        assert!(Instant::now() < deadline);
        assert!(root.exists());

        let probe = crate::io_faults::arm_action("ready.reserved.open", 0, || Ok(()));
        let parked = if reaches_deadline {
            Some(preparation)
        } else {
            drop(preparation);
            None
        };
        if unread != UnreadPreparation::ShutdownAfterDrop {
            let cleanup_limit = if reaches_deadline {
                deadline + Duration::from_secs(4)
            } else {
                Instant::now() + Duration::from_secs(4)
            };
            tokio::time::timeout_at(cleanup_limit, async {
                while root.exists() {
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
            })
            .await
            .expect("unread workspace preparation was rolled back");
        }
        if let Some(parked) = parked {
            // Observe the timeout only after the native worker settled on its own.
            let result = tokio::time::timeout(Duration::from_secs(2), parked)
                .await
                .expect("parked waiter observes its deadline");
            assert_preparation_rolled_back(result, (4, "total_timeout"), &root, false, true).await;
        }
        (project, parent, root, probe)
    });
    drop(runtime);

    let cleanup_limit = std::time::Instant::now() + Duration::from_secs(4);
    while root.exists() && std::time::Instant::now() < cleanup_limit {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(root.exists(), expected["root"]["tag"] != "Absent");
    let rollback_thread = if probe.triggered() {
        "FormerWaiter"
    } else {
        "BlockingWorker"
    };
    assert_eq!(rollback_thread, expected["rollbackThread"]["tag"]);
}

async fn assert_preparation_rolled_back(
    result: Result<Runner, SetupFailure>,
    expected_stop: (i32, &str),
    root: &camino::Utf8Path,
    beyond_grace: bool,
    holding_monitor: bool,
) {
    let failure = match result {
        Ok(mut runner) => {
            let _ = runner.finish_execution(None).await;
            let _ = runner.close().await;
            panic!("late preparation handed an owner to the runner");
        }
        Err(failure) => failure,
    };
    assert_eq!(
        (failure.stop.exit_code, failure.stop.reason.as_str()),
        expected_stop
    );
    if beyond_grace {
        assert!(matches!(failure.roots, SetupReportRoots::Unknown));
        tokio::time::timeout(Duration::from_secs(2), async {
            while !crate::workspace::cleanup_marker_authorized(root) {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        assert!(root.exists());
        assert_eq!(has_child_with_prefix(root, "worker-"), holding_monitor);
    } else {
        assert!(matches!(failure.roots, SetupReportRoots::Absent));
        assert!(!root.exists());
    }
}

#[tokio::test]
async fn disk_monitor_start_failure_releases_the_prepared_root() {
    let (_project, parent, input) = runner_input(vec!["unused-test-command".into()]).await;
    let artifacts = Artifacts::create(&input.output).unwrap();
    let start = Instant::now();
    let (entered, root) = tokio::sync::oneshot::channel();
    let result = Runner::new_for_test(
        &input,
        artifacts,
        start,
        start + Duration::from_secs(30),
        parent.path().to_path_buf(),
        crate::interrupt::InterruptMonitor::spawn(),
        Some(PreparationHook::BeforeMonitor(Box::new(move |root| {
            entered.send(root.path().to_owned()).unwrap();
            Err(std::io::Error::other("disk monitor failed to start"))
        }))),
    )
    .await;
    let failure = match result {
        Err(failure) => failure,
        Ok(mut runner) => {
            let _ = runner.finish_execution(None).await;
            let _ = runner.close().await;
            panic!("failed monitor start transferred a runner");
        }
    };
    assert!(matches!(failure.roots, SetupReportRoots::Absent));
    assert_eq!(failure.stop.reason, "disk monitor failed to start");
    assert!(!root.await.unwrap().exists());
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_trial_preparation_deadlineRetainedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_trial_preparation_interruptWithinGraceStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_trial_preparation_interruptRetainedStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_trial_stop_outlives_held_preparation(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let interrupted = expected["stop"]["tag"] == "Interrupted";
    let beyond_grace = expected["graceExpired"] == true;
    let (_project, _artifacts, mut runner) = runner_fixture().await;
    let root = runner.root.path().to_owned();
    let original = runner
        .workspace
        .worker(0)
        .unwrap()
        .read("subject.py")
        .unwrap();
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected second interrupt"));
    if !interrupted {
        runner.deadline = Instant::now() + Duration::from_secs(1);
    }
    let deadline = runner.deadline;
    let (started, entered) = tokio::sync::oneshot::channel();
    let (release, gate) = std::sync::mpsc::channel();
    arm_trial_fault(&mut runner, "worker.reserve.measure", move || {
        started.send(()).unwrap();
        gate.recv_timeout(Duration::from_secs(7)).unwrap();
        Ok(())
    });
    let (report, mut stopped) = tokio::sync::oneshot::channel();
    let mut execution = tokio::spawn(execute_and_finalize_held_trial(runner, report));
    tokio::time::timeout(Duration::from_secs(3), entered)
        .await
        .unwrap()
        .unwrap();
    let stopped_at = if interrupted {
        signals.send(Ok(())).unwrap();
        Instant::now()
    } else {
        deadline
    };
    let observation =
        tokio::time::timeout_at(stopped_at + Duration::from_millis(700), &mut stopped).await;
    let Ok(Ok(stop)) = observation else {
        release.send(()).unwrap();
        let _ = execution.await;
        panic!("the stopped trial did not return while preparation owned the worker");
    };
    let expected_stop = if interrupted {
        (130, "cancelled")
    } else {
        (4, "total_timeout")
    };
    assert_eq!((stop.exit_code, stop.reason.as_str()), expected_stop);
    assert!(!crate::workspace::cleanup_marker_authorized(&root));
    let mut finalization = if beyond_grace {
        Some(
            tokio::time::timeout_at(
                stopped_at + SHUTDOWN_GRACE + Duration::from_secs(1),
                &mut execution,
            )
            .await
            .unwrap()
            .unwrap(),
        )
    } else {
        None
    };
    assert!(root.exists());
    assert!(!crate::workspace::cleanup_marker_authorized(&root));
    if let Some((runner, _)) = &mut finalization {
        assert_trial_report_blocked(runner).await;
    }
    release.send(()).unwrap();
    let (mut runner, close) = match finalization {
        Some(settled) => settled,
        None => tokio::time::timeout(Duration::from_secs(3), execution)
            .await
            .unwrap()
            .unwrap(),
    };
    assert!(runner.observations.is_empty());
    assert_eq!(close.is_err(), beyond_grace);
    assert_eq!(root.exists(), beyond_grace);
    if beyond_grace {
        // Await the detached work only for fixture teardown.
        runner
            .join_trial_preparation(Instant::now() + Duration::from_secs(2))
            .await
            .unwrap();
        assert!(!crate::workspace::cleanup_marker_authorized(&root));
        assert_eq!(
            runner
                .workspace
                .worker(0)
                .unwrap()
                .read("subject.py")
                .unwrap(),
            original
        );
    }
}

async fn execute_and_finalize_held_trial(
    mut runner: Runner,
    report: tokio::sync::oneshot::Sender<Stop>,
) -> (Runner, Result<(), Stop>) {
    let files = Arc::new(vec![
        ("checks.py".into(), b"edited".to_vec()),
        (
            "subject.py".into(),
            b"should not write after the stop".to_vec(),
        ),
    ]);
    let stop = runner
        .execute(0, files, None, Duration::from_secs(1))
        .await
        .unwrap_err();
    report.send(stop.clone()).ok();
    let _ = runner.finish_execution(Some(&stop)).await;
    let close = runner.close().await;
    (runner, close)
}

#[tokio::test]
async fn quint_reduce_dropped_trial_preparation_stops_before_the_next_edit() {
    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_trial_preparation_droppedEditStep_0.itf.json"
    ));
    let expected = &history.last().unwrap()["s"];
    assert!(history.iter().any(|event| {
        event["s"]["worker"]["tag"] == "Editing" && event["s"]["stop"]["tag"] == "Abandoned"
    }));
    let (_project, _output, mut runner) = runner_fixture().await;
    let root = runner.root.path().to_owned();
    let worker = runner.workspace.worker(0).unwrap().root().to_owned();
    let subject = worker.join("subject.py");
    let original = std::fs::read(&subject).unwrap();
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, hold) = std::sync::mpsc::channel();
    arm_trial_fault(&mut runner, "worker.reserve.measure", move || {
        entered.send(()).unwrap();
        hold.recv_timeout(Duration::from_secs(5))
            .map_err(std::io::Error::other)
    });
    let files = Arc::new(vec![
        ("checks.py".into(), b"first edit".to_vec()),
        ("subject.py".into(), b"second edit".to_vec()),
    ]);
    let mut execution = Box::pin(runner.execute(0, files, None, Duration::from_secs(5)));
    tokio::select! {
        result = &mut execution => panic!("trial returned while its first edit was held: {result:?}"),
        entered = tokio::time::timeout(Duration::from_secs(3), started) => entered.unwrap().unwrap(),
    }
    drop(execution);
    assert!(runner.observations.is_empty());
    assert!(!crate::workspace::cleanup_marker_authorized(&root));
    assert_trial_report_blocked(&mut runner).await;
    release.send(()).unwrap();

    await_retained_trial_preparation(&runner).await;
    assert_eq!(crate::quint_itf::number(&expected["edits"]), 1);
    assert_eq!(
        std::fs::read(worker.join("checks.py")).unwrap(),
        b"first edit"
    );
    assert_eq!(
        std::fs::read(subject).unwrap(),
        original,
        "dropped trial preparation admitted a second edit"
    );
    assert!(!crate::workspace::cleanup_marker_authorized(&root));
    runner.finish_execution(None).await.unwrap();
    runner.close().await.unwrap();
    assert_eq!(!root.exists(), expected["marked"]);
}

#[test]
fn quint_reduce_dropped_queued_trial_preparation_admits_no_reset() {
    use std::future::Future;
    use std::task::{Context, Waker};

    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_trial_preparation_droppedQueuedStep_0.itf.json"
    ));
    let expected = &history.last().unwrap()["s"];
    assert!(
        !history
            .iter()
            .any(|event| event["s"]["worker"]["tag"] == "Resetting")
    );
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .max_blocking_threads(1)
        .build()
        .unwrap();
    runtime.block_on(async {
        let (_project, _output, mut runner) = runner_fixture().await;
        let root = runner.root.path().to_owned();
        let worker = runner.workspace.worker_mut(0).unwrap();
        worker.write("subject.py", b"previous trial").unwrap();
        let subject = worker.root().join("subject.py");
        let owned_bytes = runner.check_execution_disk().await.unwrap();
        let (entered, started) = tokio::sync::oneshot::channel();
        let (release, hold) = std::sync::mpsc::channel();
        let blocker = tokio::task::spawn_blocking(move || {
            entered.send(()).unwrap();
            hold.recv_timeout(Duration::from_secs(5)).unwrap();
        });
        tokio::time::timeout(Duration::from_secs(3), started)
            .await
            .unwrap()
            .unwrap();
        let files = Arc::new(vec![("subject.py".into(), b"new trial".to_vec())]);
        let mut preparation = Box::pin(runner.prepare_trial(owned_bytes, files, None));
        assert!(
            preparation
                .as_mut()
                .poll(&mut Context::from_waker(Waker::noop()))
                .is_pending()
        );
        drop(preparation);
        assert_trial_report_blocked(&mut runner).await;
        assert!(!crate::workspace::cleanup_marker_authorized(&root));
        release.send(()).unwrap();
        blocker.await.unwrap();

        await_retained_trial_preparation(&runner).await;
        assert_eq!(std::fs::read(subject).unwrap(), b"previous trial");
        assert_eq!(crate::quint_itf::number(&expected["edits"]), 0);
        runner.finish_execution(None).await.unwrap();
        runner.close().await.unwrap();
        assert_eq!(!root.exists(), expected["marked"]);
    });
}

#[rstest::rstest]
#[case::attached(include_str!("../../../../formal/quint/traces/reduce_trial_preparation_attachedPanicStep_0.itf.json"))]
#[case::abandoned(include_str!("../../../../formal/quint/traces/reduce_trial_preparation_abandonedPanicStep_0.itf.json"))]
#[tokio::test]
async fn quint_reduce_trial_preparation_panic_requires_join(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let panicked = history
        .iter()
        .map(|event| &event["s"])
        .find(|state| state["worker"]["tag"] == "Panicked")
        .unwrap();
    assert_eq!(panicked["published"], false);
    assert_eq!(panicked["marked"], false);
    let abandoned = expected["stop"]["tag"] == "Abandoned";
    let expected_code = if abandoned {
        0
    } else {
        assert_eq!(expected["stop"]["tag"], "PreparationFailed");
        3
    };
    let marker_parent = tempfile::tempdir().unwrap();
    let marker = marker_parent.path().join("child-ran");
    let python = std::env::var_os("PYTHON")
        .unwrap_or_else(|| if cfg!(windows) { "python" } else { "python3" }.into());
    let (_project, _output, mut runner) = runner_with_command(vec![
        python,
        "-c".into(),
        "from pathlib import Path; import sys; Path(sys.argv[1]).touch()".into(),
        marker.as_os_str().to_owned(),
    ])
    .await;
    let root = runner.root.path().to_owned();
    let worker = runner.workspace.worker(0).unwrap().root().to_owned();
    let subject = worker.join("subject.py");
    let original = std::fs::read(&subject).unwrap();
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, hold) = std::sync::mpsc::channel();
    arm_trial_fault(&mut runner, "worker.reserve.measure", move || {
        entered.send(()).unwrap();
        hold.recv_timeout(Duration::from_secs(5)).unwrap();
        panic!("trial preparation test panic");
    });
    let files = Arc::new(vec![
        ("checks.py".into(), b"partial edit".to_vec()),
        ("subject.py".into(), b"unadmitted edit".to_vec()),
    ]);
    let mut execution = Box::pin(runner.execute(0, files, None, Duration::from_secs(5)));
    tokio::select! {
        result = &mut execution => panic!("trial returned before its panic was released: {result:?}"),
        entered = tokio::time::timeout(Duration::from_secs(3), started) => entered.unwrap().unwrap(),
    }
    let stop = if abandoned {
        drop(execution);
        release.send(()).unwrap();
        await_retained_trial_preparation(&runner).await;
        assert_trial_report_blocked(&mut runner).await;
        None
    } else {
        release.send(()).unwrap();
        let stop = tokio::time::timeout(Duration::from_secs(3), execution)
            .await
            .unwrap()
            .unwrap_err();
        assert_eq!(stop.exit_code, expected_code);
        assert!(stop.reason.contains("trial preparation test panic"));
        Some(stop)
    };
    assert!(runner.observations.is_empty());
    assert_eq!(std::fs::read(worker.join("checks.py")).unwrap(), b"");
    assert_eq!(std::fs::read(&subject).unwrap(), original);
    assert!(!crate::workspace::cleanup_marker_authorized(&root));
    assert!(runner.workspace.worker(0).is_none());

    let stops = finish_runner(&mut runner, FinalizationStops::new(stop)).await;
    assert!(stops.secondary.is_empty());
    assert_eq!(marker.exists(), expected["launched"]);
    assert!(runner.trial_preparation.is_none());
    assert_eq!(!root.exists(), expected["marked"]);
    let exit = publish_final_artifacts(&mut runner, None, stops.primary, |context, check| {
        encode_report(&serde_json::json!({ "stop": context.stop }), check)
    })
    .await
    .unwrap();
    assert_eq!(exit, expected_code);
    assert_eq!(
        runner.output.join("report.json").exists(),
        expected["published"]
    );
}

async fn await_retained_trial_preparation(runner: &Runner) {
    // Joining also signals cancellation. Observe settlement before joining the receipt.
    let preparation = runner
        .trial_preparation
        .as_ref()
        .expect("retained trial receipt");
    tokio::time::timeout(Duration::from_secs(3), async {
        while !preparation.is_finished() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("trial preparation settled");
}

async fn assert_trial_report_blocked(runner: &mut Runner) {
    let failure = runner
        .publish("report.json", b"{}".to_vec())
        .await
        .unwrap_err();
    assert_eq!(
        failure.reason,
        "artifact admission requires joined trial preparation"
    );
    assert!(!runner.output.join("report.json").exists());
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_integrity_verifiedAfterStopStep_0.itf.json"), false)]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_integrity_changedAfterStopStep_0.itf.json"), false)]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_integrity_expiryStep_0.itf.json"), false)]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_integrity_interruptStep_0.itf.json"), true)]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_integrity_preservePriorStep_0.itf.json"), true)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_final_integrity_gates_the_diff(#[case] trace: &str, #[case] interrupt: bool) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let held = expected["integrity"]["tag"] == "Unconfirmed";
    let prior = (crate::quint_itf::number(&expected["prior"]) != 0).then(Stop::budget);
    let (project, _parent, input, mut runner) = final_integrity_fixture().await;
    let root = runner.root.path().to_owned();
    if expected["integrity"]["tag"] == "Changed" {
        std::fs::write(project.path().join("subject.py"), b"changed").unwrap();
    }
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected second interrupt"));
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, gate) = std::sync::mpsc::channel();
    if held {
        runner.integrity_pause = Some(Box::new(move || {
            entered.send(()).unwrap();
            gate.recv_timeout(Duration::from_secs(6)).unwrap();
        }));
    }
    let cutoff = (held && !interrupt).then(|| Instant::now() + Duration::from_millis(700));
    if let Some(cutoff) = cutoff {
        runner.shutdown_deadline = Some(cutoff);
    }
    let mut job = tokio::spawn(async move {
        let (stops, verified) = resolve_final_integrity(&mut runner, &input, prior).await;
        (runner, stops, verified)
    });
    if held {
        tokio::time::timeout(Duration::from_secs(2), started)
            .await
            .unwrap()
            .unwrap();
        if interrupt {
            signals.send(Ok(())).unwrap();
        }
    }
    let timeout = if held {
        Duration::from_millis(1250)
    } else {
        Duration::from_secs(2)
    };
    let Ok(result) = tokio::time::timeout(timeout, &mut job).await else {
        release.send(()).unwrap();
        let _ = job.await;
        panic!("integrity confirmation waited past the stop for the held reader");
    };
    let (mut runner, stops, verified) = result.unwrap();
    let expected_exit = i32::try_from(crate::quint_itf::number(&expected["stop"])).unwrap();
    assert_eq!(
        stops.primary.as_ref().map_or(0, |stop| stop.exit_code),
        expected_exit
    );
    assert_eq!(verified, expected["diff"] == true);
    if let Some(cutoff) = cutoff {
        assert_eq!(runner.shutdown_deadline, Some(cutoff));
    }
    let stops = finish_runner(&mut runner, stops).await;
    if held && interrupt {
        assert!(
            !root.exists(),
            "the held reader retained workspace ownership"
        );
    }
    if held {
        release.send(()).unwrap();
    }
    assert_final_integrity_artifacts(
        &mut runner,
        stops,
        verified,
        expected_exit,
        cutoff.is_some(),
    )
    .await;
}

async fn final_integrity_fixture() -> (tempfile::TempDir, tempfile::TempDir, Arc<Input>, Runner) {
    let (project, parent, input) = runner_input(vec!["unused-test-command".into()]).await;
    let artifacts = Artifacts::create(&input.output).unwrap();
    let start = Instant::now();
    let runner = Runner::new_for_test(
        &input,
        artifacts,
        start,
        start + Duration::from_secs(30),
        parent.path().to_owned(),
        crate::interrupt::InterruptMonitor::spawn(),
        None,
    )
    .await
    .unwrap();
    (project, parent, Arc::new(input), runner)
}

async fn assert_final_integrity_artifacts(
    runner: &mut Runner,
    stops: FinalizationStops,
    verified: bool,
    expected_exit: i32,
    expired: bool,
) {
    let outcome = publish_final_artifacts(
        runner,
        verified.then(|| fixed_diff(b"confirmed diff")),
        stops.primary,
        |report, check| {
            encode_report(
                &serde_json::json!({"diff": report.diff, "stop": report.stop}),
                check,
            )
        },
    )
    .await;
    if expired {
        let stop = outcome.unwrap_err();
        assert_eq!(stop.exit_code, expected_exit);
        assert!(stop.reason.contains("report.json unavailable"));
    } else {
        assert_eq!(outcome.unwrap(), expected_exit);
    }
    assert_eq!(runner.output.join("proposal.diff").is_file(), verified);
    assert_eq!(runner.output.join("report.json").is_file(), !expired);
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_output_copy_stop_deadlineRetainedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_output_copy_stop_interruptWithinGraceStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_output_copy_stop_interruptRetainedStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_output_copy_obeys_stop_while_held(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let interrupted = expected["stop"]["tag"] == "Interrupted";
    let beyond_grace = expected["graceExpired"] == true;
    let python = std::env::var_os("PYTHON")
        .unwrap_or_else(|| if cfg!(windows) { "python" } else { "python3" }.into());
    let (_project, _artifacts, mut runner) =
        runner_with_command(vec![python, "-c".into(), "print('captured')".into()]).await;
    let root = runner.root.path().to_owned();
    let spool = runner.spool.as_ref().unwrap().path().to_owned();
    let output = runner.output.clone();
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected second interrupt"));
    if !interrupted {
        runner.deadline = Instant::now() + Duration::from_secs(2);
    }
    let deadline = runner.deadline;
    let (entered, entered_copy) = tokio::sync::oneshot::channel();
    let (release, gate) = std::sync::mpsc::channel();
    runner.output_copy_fault = Some((
        "reduce.artifact.copy_started",
        Box::new(move || {
            entered.send(()).unwrap();
            gate.recv_timeout(Duration::from_secs(8)).unwrap();
            Ok(())
        }),
    ));
    let (report, stopped) = tokio::sync::oneshot::channel();
    let mut job = tokio::spawn(execute_held_output_copy(runner, report));
    tokio::time::timeout(Duration::from_secs(3), entered_copy)
        .await
        .unwrap()
        .unwrap();
    assert!(has_child_with_prefix(&output, ARTIFACT_STAGE_PREFIX));
    assert!(!output.join("execution-0.bin").exists());
    let stopped_at = if interrupted {
        signals.send(Ok(())).unwrap();
        Instant::now()
    } else {
        deadline
    };
    let observation =
        tokio::time::timeout_at(stopped_at + Duration::from_millis(700), stopped).await;
    let Ok(Ok(stop)) = observation else {
        release.send(()).unwrap();
        let _ = job.await;
        panic!("the output copy held up the stopped trial");
    };
    assert_eq!(stop.exit_code, if interrupted { 130 } else { 4 });
    let mut finalization = if beyond_grace {
        Some(
            tokio::time::timeout_at(
                stopped_at + SHUTDOWN_GRACE + Duration::from_secs(1),
                &mut job,
            )
            .await
            .unwrap()
            .unwrap(),
        )
    } else {
        None
    };
    assert!(spool.exists());
    assert!(!crate::workspace::cleanup_marker_authorized(&root));
    if let Some((runner, _)) = &mut finalization {
        assert_report_blocked_by_artifact_work(runner).await;
    }
    release.send(()).unwrap();
    let (mut runner, closed) = match finalization {
        Some(result) => result,
        None => tokio::time::timeout(Duration::from_secs(3), job)
            .await
            .unwrap()
            .unwrap(),
    };
    assert_eq!(closed, expected["cleanupReady"] == true);
    assert!(runner.observations.is_empty());
    assert!(!output.join("execution-0.bin").exists());
    assert_eq!(root.exists(), beyond_grace);
    if beyond_grace {
        runner
            .join_artifact_work(Instant::now() + Duration::from_secs(2))
            .await
            .unwrap();
        assert!(!crate::workspace::cleanup_marker_authorized(&root));
    } else {
        runner.publish("report.json", b"{}".to_vec()).await.unwrap();
    }
    assert_eq!(
        output.join("report.json").is_file(),
        expected["report"] == true
    );
    assert!(!has_child_with_prefix(&output, ARTIFACT_STAGE_PREFIX));
}

async fn assert_report_blocked_by_artifact_work(runner: &mut Runner) {
    let error = runner
        .publish("report.json", b"{}".to_vec())
        .await
        .unwrap_err();
    assert_eq!(
        error.reason,
        "artifact admission requires joined artifact work"
    );
    assert!(!runner.output.join("report.json").exists());
}

async fn execute_held_output_copy(
    mut runner: Runner,
    report: tokio::sync::oneshot::Sender<Stop>,
) -> (Runner, bool) {
    let stop = runner
        .execute(0, Arc::new(Vec::new()), None, Duration::from_secs(5))
        .await
        .unwrap_err();
    report.send(stop.clone()).ok();
    let _ = runner.finish_execution(Some(&stop)).await;
    let closed = runner.close().await.is_ok();
    (runner, closed)
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_output_publication_finishedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_output_publication_admissionDeniedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_output_publication_collisionStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_output_publication_postcheckFailedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_output_publication_spoolCleanupFailedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_output_publication_copyFailedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_output_publication_lateCollisionStep_0.itf.json"))]
#[tokio::test]
async fn quint_reduce_output_publication_tracks_only_verified_copies(#[case] trace: &str) {
    let states = crate::quint_itf::states(trace);
    let expected = &states.last().unwrap()["s"];
    let expected_phase = expected["phase"]["tag"].as_str().unwrap();
    let python = std::env::var_os("PYTHON")
        .unwrap_or_else(|| if cfg!(windows) { "python" } else { "python3" }.into());
    let (_project, _artifacts, mut runner) =
        runner_with_command(vec![python, "-c".into(), "print('captured')".into()]).await;
    let name = "execution-0.bin";
    let output = runner.output.join(name);
    let had_destination = states[1]["s"]["destination"]["tag"] == "Existing";
    if had_destination {
        runner.artifacts.write(name, b"pre-existing").unwrap();
    }
    if expected_phase == "SpoolCleanupFailed" {
        runner.spool_removal_fault = Some((
            "reduce.output.remove_spool",
            Box::new(|| Err(std::io::Error::other("injected spool unlink failure"))),
        ));
    }
    runner.output_copy_fault =
        trial_output_publication_fault(&runner, expected_phase, had_destination, &output);

    let result = runner
        .execute(0, Arc::new(Vec::new()), None, Duration::from_secs(5))
        .await;

    if expected_phase == "Finished" {
        assert_eq!(result.unwrap().output, name);
    } else {
        let error = result.unwrap_err();
        assert_eq!(error.exit_code, 3);
        if matches!(expected_phase, "AdmissionFailed" | "PostcheckFailed") {
            assert_eq!(error.reason, "injected capacity measurement failure");
        } else if expected_phase == "SpoolCleanupFailed" {
            assert_eq!(error.reason, "injected spool unlink failure");
        }
    }
    match expected["destination"]["tag"].as_str().unwrap() {
        "Existing" => assert_eq!(std::fs::read(output).unwrap(), b"pre-existing"),
        "Written" => assert_eq!(
            std::fs::read_to_string(output).unwrap().trim_end(),
            "captured"
        ),
        "Absent" => assert!(!output.exists()),
        outcome => panic!("unexpected output disposition {outcome}"),
    }
    let spool = runner.spool.as_ref().unwrap();
    if expected_phase == "CopyFailed" {
        let source = std::fs::read_dir(spool.path())
            .unwrap()
            .next()
            .unwrap()
            .unwrap();
        assert_eq!(source.metadata().unwrap().len(), 2);
    }
    let retained = std::fs::read_dir(spool.path())
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .any(|path| path.extension().is_some_and(|extension| extension == "bin"));
    assert_eq!(retained, expected["spool"].as_bool().unwrap());
    let actual_record = runner
        .observations
        .first()
        .map(|record| record.output.as_str());
    assert_eq!(
        actual_record,
        expected["recorded"].as_bool().unwrap().then_some(name)
    );
    assert!(!has_child_with_prefix(
        &runner.output,
        ARTIFACT_STAGE_PREFIX
    ));
    runner.finish_execution(None).await.unwrap();
    runner.close().await.unwrap();
}

fn trial_output_publication_fault(
    runner: &Runner,
    phase: &str,
    had_destination: bool,
    output: &camino::Utf8Path,
) -> Option<TrialIoFault> {
    match phase {
        "AdmissionFailed" | "PostcheckFailed" => {
            let point = if phase == "AdmissionFailed" {
                "reduce.trial_output.before_capacity"
            } else {
                "reduce.trial_output.after_capacity"
            };
            Some((
                point,
                Box::new(|| {
                    Err(std::io::Error::other(
                        "injected capacity measurement failure",
                    ))
                }),
            ))
        }
        "CopyFailed" => {
            let spool = runner.spool.as_ref().unwrap().path().to_owned();
            Some((
                "reduce.artifact.before_copy",
                Box::new(move || {
                    let source = std::fs::read_dir(spool)?.next().unwrap()?.path();
                    std::fs::OpenOptions::new()
                        .write(true)
                        .open(source)?
                        .set_len(2)
                }),
            ))
        }
        "Conflict" if !had_destination => {
            let output = output.to_owned();
            Some((
                "reduce.trial_output.after_capacity",
                Box::new(move || {
                    use std::io::Write;
                    std::fs::OpenOptions::new()
                        .write(true)
                        .create_new(true)
                        .open(output)?
                        .write_all(b"pre-existing")
                }),
            ))
        }
        _ => None,
    }
}

#[rstest::rstest]
#[case::deadline(include_str!("../../../../formal/quint/traces/reduce_trial_spool_removal_heldDeadlineStep_0.itf.json"))]
#[case::interrupt(include_str!("../../../../formal/quint/traces/reduce_trial_spool_removal_heldInterruptStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_stops_while_releasing_a_published_trial_spool(#[case] trace: &str) {
    let states = crate::quint_itf::states(trace);
    let stopped = &states[3]["s"];
    assert_eq!(stopped["worker"]["tag"], "Unlinking");
    let interrupted = stopped["outcome"]["tag"] == "Interrupted";
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    let python = std::env::var_os("PYTHON")
        .unwrap_or_else(|| if cfg!(windows) { "python" } else { "python3" }.into());
    let (_project, _artifacts, mut runner) =
        runner_with_command(vec![python, "-c".into(), "print('committed')".into()]).await;
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected repeated interrupt"));
    if !interrupted {
        runner.deadline = Instant::now() + Duration::from_secs(2);
    }
    let output = runner.output.join("execution-0.bin");
    let spool = runner.spool.as_ref().unwrap().path().to_owned();
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, hold) = std::sync::mpsc::channel();
    runner.spool_removal_fault = Some((
        "reduce.output.remove_spool",
        Box::new(move || {
            entered.send(()).unwrap();
            hold.recv_timeout(Duration::from_secs(8))
                .map_err(std::io::Error::other)
        }),
    ));
    let mut execution = tokio::spawn(async move {
        let result = runner
            .execute(0, Arc::new(Vec::new()), None, Duration::from_secs(5))
            .await;
        (runner, result)
    });
    tokio::time::timeout(Duration::from_secs(4), started)
        .await
        .expect("trial reached the spool unlink")
        .unwrap();
    if interrupted {
        signals.send(Ok(())).unwrap();
    }
    let Ok(result) = tokio::time::timeout(Duration::from_secs(3), &mut execution).await else {
        release.send(()).unwrap();
        let _ = execution.await;
        panic!("spool unlink held the session after a stop");
    };
    let (mut runner, result) = result.unwrap();
    let stop = result.unwrap_err();
    assert_eq!(
        (stop.exit_code, stop.reason.as_str()),
        if interrupted {
            (130, "cancelled")
        } else {
            (4, "total_timeout")
        }
    );
    assert_eq!(runner.observations.len() == 1, stopped["recorded"]);
    assert_eq!(runner.observations[0].output, "execution-0.bin");
    assert_eq!(
        std::fs::read_to_string(&output).unwrap().trim_end(),
        "committed"
    );
    assert_eq!(
        std::fs::read_dir(&spool).unwrap().next().is_some(),
        stopped["spool"]
    );
    let unjoined = runner
        .join_artifact_work(Instant::now() + Duration::from_millis(10))
        .await
        .unwrap_err();
    assert_eq!(unjoined.reason, "artifact work did not stop");
    assert_report_blocked_by_artifact_work(&mut runner).await;
    release.send(()).unwrap();

    runner.finish_execution(Some(&stop)).await.unwrap();
    runner.close().await.unwrap();
    assert_eq!(!spool.exists(), states.last().unwrap()["s"]["reclaimed"]);
    assert!(output.exists());
}

#[rstest::rstest]
#[case::queued(include_str!("../../../../formal/quint/traces/reduce_trial_spool_removal_droppedQueuedStep_0.itf.json"))]
#[case::unlinking(include_str!("../../../../formal/quint/traces/reduce_trial_spool_removal_droppedUnlinkingStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_dropped_spool_wait_closes_new_unlinks(#[case] trace: &str) {
    use super::output_copy::ArtifactWork;

    let states = crate::quint_itf::states(trace);
    let joined = states
        .iter()
        .find(|entry| entry["s"]["worker"]["tag"] == "Joined")
        .unwrap();
    let joined = &joined["s"];
    let after_admission = joined["outcome"]["tag"] == "AbandonedAfterUnlink";
    let python = std::env::var_os("PYTHON")
        .unwrap_or_else(|| if cfg!(windows) { "python" } else { "python3" }.into());
    let (_project, _artifacts, mut runner) =
        runner_with_command(vec![python, "-c".into(), "print('committed')".into()]).await;
    runner.deadline = Instant::now() + Duration::from_secs(15);
    let spool = runner.spool.as_ref().unwrap().path().to_owned();
    let published = runner.output.join("execution-0.bin");
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, hold) = std::sync::mpsc::channel();
    let fault = if after_admission {
        "reduce.output.remove_spool"
    } else {
        "reduce.output.before_remove_spool_admission"
    };
    runner.spool_removal_fault = Some((
        fault,
        Box::new(move || {
            entered.send(()).unwrap();
            hold.recv_timeout(Duration::from_secs(5))
                .map_err(std::io::Error::other)
        }),
    ));

    let mut execution =
        Box::pin(runner.execute(0, Arc::new(Vec::new()), None, Duration::from_secs(5)));
    tokio::select! {
        result = &mut execution => panic!("execution returned before the spool unlink was held: {result:?}"),
        reached = tokio::time::timeout(Duration::from_secs(4), started) => reached.unwrap().unwrap(),
    }
    drop(execution);
    assert_eq!(runner.observations.len() == 1, joined["recorded"]);
    assert!(published.exists());
    assert_report_blocked_by_artifact_work(&mut runner).await;
    release.send(()).unwrap();

    // Joining also cancels queued work. Observe native settlement before joining.
    let Some(ArtifactWork::RemovingSpool(work)) = &runner.artifact_work else {
        panic!("the runner must retain the spool removal receipt");
    };
    tokio::time::timeout(Duration::from_secs(2), async {
        while !work.is_finished() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(
        std::fs::read_dir(&spool).unwrap().next().is_some(),
        joined["spool"]
    );
    runner
        .join_artifact_work(Instant::now() + Duration::from_secs(2))
        .await
        .unwrap();
    runner.finish_execution(None).await.unwrap();
    runner.close().await.unwrap();
    assert_eq!(!spool.exists(), states.last().unwrap()["s"]["reclaimed"]);
    assert!(published.exists());
}

#[rstest::rstest]
#[case::deadline(include_str!("../../../../formal/quint/traces/reduce_trial_publication_heldDeadlineStep_0.itf.json"))]
#[case::interrupt(include_str!("../../../../formal/quint/traces/reduce_trial_publication_heldInterruptStep_0.itf.json"))]
#[case::collision(include_str!("../../../../formal/quint/traces/reduce_trial_publication_heldCollisionStep_0.itf.json"))]
#[case::preparing_deadline(include_str!("../../../../formal/quint/traces/reduce_trial_publication_preparingDeadlineStep_0.itf.json"))]
#[case::preparing_interrupt(include_str!("../../../../formal/quint/traces/reduce_trial_publication_preparingInterruptStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_joins_trial_publication_before_final_reporting(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let stopped = &history[3]["s"];
    let expected = &history.last().unwrap()["s"];
    let fault = match stopped["worker"]["tag"].as_str().unwrap() {
        "Preparing" => "reduce.trial_output.before_admission",
        "Publishing" => "reduce.trial_output.publish",
        other => panic!("unexpected publication phase {other}"),
    };
    let interrupted = stopped["outcome"]["tag"] == "Interrupted";
    let python = std::env::var_os("PYTHON")
        .unwrap_or_else(|| if cfg!(windows) { "python" } else { "python3" }.into());
    let (_project, _artifacts, mut runner) =
        runner_with_command(vec![python, "-c".into(), "print('published trial')".into()]).await;
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected second interrupt"));
    if !interrupted {
        runner.deadline = Instant::now() + Duration::from_secs(2);
    }
    let output = runner.output.join("execution-0.bin");
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, hold) = std::sync::mpsc::channel();
    runner.trial_publication_fault = Some((
        fault,
        Box::new(move || {
            entered.send(()).unwrap();
            hold.recv_timeout(Duration::from_secs(8))
                .map_err(std::io::Error::other)
        }),
    ));
    let mut execution = tokio::spawn(async move {
        let result = runner
            .execute(0, Arc::new(Vec::new()), None, Duration::from_secs(5))
            .await;
        (runner, result)
    });
    tokio::time::timeout(Duration::from_secs(4), started)
        .await
        .expect("trial reached final publication")
        .unwrap();
    if interrupted {
        signals.send(Ok(())).unwrap();
    }
    let Ok(result) = tokio::time::timeout(Duration::from_secs(3), &mut execution).await else {
        release.send(()).unwrap();
        let _ = execution.await;
        panic!("trial publication held the search after a stop");
    };
    let (mut runner, result) = result.unwrap();
    let stop = result.unwrap_err();
    assert_eq!(stop.exit_code, if interrupted { 130 } else { 4 });
    assert_eq!(!runner.observations.is_empty(), stopped["recorded"]);
    assert!(!output.exists());
    let pending = runner
        .join_artifact_work(Instant::now() + Duration::from_millis(10))
        .await
        .unwrap_err();
    assert_eq!(
        pending.reason,
        "publication of execution-0.bin did not settle by the shutdown deadline"
    );
    assert_report_blocked_by_artifact_work(&mut runner).await;
    let expected_bytes = match expected["destination"]["tag"].as_str().unwrap() {
        "Existing" => {
            std::fs::write(&output, b"other process").unwrap();
            Some("other process")
        }
        "Owned" => Some("published trial"),
        "Absent" => None,
        other => panic!("unexpected destination {other}"),
    };
    release.send(()).unwrap();
    runner.finish_execution(Some(&stop)).await.unwrap();
    runner.close().await.unwrap();
    assert_eq!(runner.observations.len() == 1, expected["recorded"]);
    assert!(!has_child_with_prefix(
        &runner.output,
        ARTIFACT_STAGE_PREFIX
    ));
    if let Some(bytes) = expected_bytes {
        assert_eq!(std::fs::read_to_string(output).unwrap().trim_end(), bytes);
    } else {
        assert!(!output.exists());
    }
    assert_eq!(
        runner.publish("report.json", b"{}".to_vec()).await.is_ok(),
        expected["report"]
    );
}

#[rstest::rstest]
#[case::preparing(include_str!("../../../../formal/quint/traces/reduce_trial_publication_droppedPreparingStep_0.itf.json"))]
#[case::publishing(include_str!("../../../../formal/quint/traces/reduce_trial_publication_droppedPublishingStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_trial_publication_drop_closes_new_admission(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let abandoned = &history[3]["s"];
    let expected = &history.last().unwrap()["s"];
    assert_eq!(abandoned["outcome"]["tag"], "Abandoned");
    let fault = match abandoned["worker"]["tag"].as_str().unwrap() {
        "Preparing" => "reduce.trial_output.before_admission",
        "Publishing" => "reduce.trial_output.publish",
        other => panic!("unexpected publication phase {other}"),
    };
    let python = std::env::var_os("PYTHON")
        .unwrap_or_else(|| if cfg!(windows) { "python" } else { "python3" }.into());
    let (_project, _artifacts, mut runner) =
        runner_with_command(vec![python, "-c".into(), "print('published trial')".into()]).await;
    runner.deadline = Instant::now() + Duration::from_secs(15);
    let output = runner.output.clone();
    let published = output.join("execution-0.bin");
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, hold) = std::sync::mpsc::channel();
    runner.trial_publication_fault = Some((
        fault,
        Box::new(move || {
            entered.send(()).unwrap();
            hold.recv_timeout(Duration::from_secs(5))
                .map_err(std::io::Error::other)
        }),
    ));

    let mut execution =
        Box::pin(runner.execute(0, Arc::new(Vec::new()), None, Duration::from_secs(5)));
    tokio::select! {
        result = &mut execution => panic!("execution returned before publication was held: {result:?}"),
        reached = tokio::time::timeout(Duration::from_secs(4), started) => reached.unwrap().unwrap(),
    }
    drop(execution);
    assert!(!published.exists());
    assert_report_blocked_by_artifact_work(&mut runner).await;
    release.send(()).unwrap();

    // Observe settlement before an explicit join can close admission itself.
    tokio::time::timeout(Duration::from_secs(2), async {
        while has_child_with_prefix(&output, ARTIFACT_STAGE_PREFIX) {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(
        published.exists(),
        expected["destination"]["tag"] == "Owned"
    );
    runner
        .join_artifact_work(Instant::now() + Duration::from_secs(2))
        .await
        .unwrap();
    assert_eq!(runner.observations.len() == 1, expected["recorded"]);
}

fn fixed_diff(bytes: &'static [u8]) -> DiffRenderer {
    Box::new(move |_| Ok(bytes.to_vec()))
}

#[rstest::rstest]
#[case::report_deadline(include_str!("../../../../formal/quint/traces/reduce_final_publication_heldReportStep_0.itf.json"))]
#[case::report_interrupt(include_str!("../../../../formal/quint/traces/reduce_final_publication_interruptReportStep_0.itf.json"))]
#[case::diff_deadline(include_str!("../../../../formal/quint/traces/reduce_final_publication_heldDiffStep_0.itf.json"))]
#[case::queued_report(include_str!("../../../../formal/quint/traces/reduce_final_publication_queuedReportStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_final_name_can_remain_unconfirmed_after_a_stop(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let signal_stop = expected["signal"] == true;
    let unconfirmed = expected["outcome"]["tag"] == "Unconfirmed";
    let name = if expected["kind"]["tag"] == "Report" {
        "report.json"
    } else {
        "proposal.diff"
    };
    let (_project, _temporary, mut runner) = runner_fixture().await;
    let output = runner.output.clone();
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected repeated interrupt"));
    runner.shutdown_deadline =
        Some(Instant::now() + Duration::from_secs(if signal_stop { 10 } else { 2 }));
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, hold) = std::sync::mpsc::channel();
    runner.final_publication_fault = Some((
        name,
        (
            if unconfirmed {
                "reduce.final_output.publish"
            } else {
                "reduce.final_output.before_admission"
            },
            Box::new(move || {
                entered.send(()).unwrap();
                hold.recv_timeout(Duration::from_secs(8))
                    .map_err(std::io::Error::other)
            }),
        ),
    ));
    let prior = (crate::quint_itf::number(&expected["prior"]) == 3)
        .then(|| Stop::infrastructure("original failure"));
    let mut publication = tokio::spawn(async move {
        publish_final_artifacts(
            &mut runner,
            Some(fixed_diff(b"paired diff")),
            prior,
            |context, check| encode_report(&serde_json::json!({"diff": context.diff}), check),
        )
        .await
    });
    tokio::time::timeout(Duration::from_secs(4), started)
        .await
        .unwrap()
        .unwrap();
    if signal_stop {
        signals.send(Ok(())).unwrap();
    }
    let Ok(result) = tokio::time::timeout(Duration::from_secs(3), &mut publication).await else {
        release.send(()).unwrap();
        let _ = publication.await;
        panic!("final name held the session after a stop");
    };
    let stop = result.unwrap().unwrap_err();
    assert_eq!(
        stop.exit_code,
        i32::try_from(crate::quint_itf::number(&expected["exit"])).unwrap()
    );
    assert_eq!(
        stop.reason
            .contains(&format!("{name} publication was not confirmed")),
        unconfirmed
    );
    assert!(!output.join(name).exists());
    assert_eq!(
        output.join("proposal.diff").exists(),
        name == "report.json" && unconfirmed
    );
    assert_eq!(
        stop.reason.contains("proposal.diff retained"),
        name == "report.json" && unconfirmed
    );
    release.send(()).unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        while has_child_with_prefix(&output, ARTIFACT_STAGE_PREFIX) {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    assert_final_publication_names(&output, expected);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_final_name_collision_allows_owned_diff_rollback() {
    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_final_publication_rejectedReportStep_0.itf.json"
    ));
    let expected = &history.last().unwrap()["s"];
    let (_project, _temporary, mut runner) = runner_fixture().await;
    let output = runner.output.clone();
    let competing_report = output.join("report.json");
    runner.shutdown_deadline = Some(Instant::now() + Duration::from_secs(5));
    runner.final_publication_fault = Some((
        "report.json",
        (
            "reduce.final_output.before_admission",
            Box::new(move || std::fs::write(competing_report, b"competing report")),
        ),
    ));
    let stop = publish_final_artifacts(
        &mut runner,
        Some(fixed_diff(b"paired diff")),
        Some(Stop::infrastructure("original failure")),
        |context, check| encode_report(&serde_json::json!({"diff": context.diff}), check),
    )
    .await
    .unwrap_err();
    assert_eq!(
        stop.exit_code,
        i32::try_from(crate::quint_itf::number(&expected["exit"])).unwrap()
    );
    assert!(stop.reason.contains("original failure"));
    assert!(stop.reason.contains("report.json unavailable"));
    assert!(!stop.reason.contains("publication was not confirmed"));
    assert_eq!(output.join("proposal.diff").exists(), expected["diff"]);
    assert_eq!(
        std::fs::read(output.join("report.json")).unwrap(),
        b"competing report"
    );
    assert!(!has_child_with_prefix(&output, ARTIFACT_STAGE_PREFIX));
}

#[rstest::rstest]
#[case::report(include_str!("../../../../formal/quint/traces/reduce_final_publication_reportAliasFailureStep_0.itf.json"))]
#[case::diff(include_str!("../../../../formal/quint/traces/reduce_final_publication_diffAliasFailureStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_final_alias_failure_retains_published_artifacts(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let report_failed = expected["kind"]["tag"] == "Report";
    let name = if report_failed {
        "report.json"
    } else {
        "proposal.diff"
    };
    let (_project, _temporary, mut runner) = runner_fixture().await;
    let output = runner.output.clone();
    runner.final_publication_fault = Some((
        name,
        (
            "reduce.final_output.cleanup",
            Box::new(|| Err(std::io::Error::other("staging alias failure"))),
        ),
    ));
    let result = publish_final_artifacts(
        &mut runner,
        Some(fixed_diff(b"paired diff")),
        None,
        |context, check| {
            encode_report(
                &serde_json::json!({"diff": context.diff, "diff_error": context.diff_error}),
                check,
            )
        },
    )
    .await;
    assert_eq!(output.join("proposal.diff").exists(), expected["diff"]);
    let report: serde_json::Value =
        serde_json::from_slice(&std::fs::read(output.join("report.json")).unwrap()).unwrap();
    assert_eq!(report["diff"], "proposal.diff");
    let expected_exit = i32::try_from(crate::quint_itf::number(&expected["exit"])).unwrap();
    if report_failed {
        let stop = result.expect_err("report cleanup failure needs a diagnostic");
        assert_eq!(stop.exit_code, expected_exit);
        assert!(
            stop.reason
                .contains("remove staging name after publishing report.json")
        );
    } else {
        assert_eq!(result.unwrap(), expected_exit);
        assert!(
            report["diff_error"]["reason"]
                .as_str()
                .unwrap()
                .contains("remove staging name after publishing proposal.diff")
        );
    }
}

fn assert_final_publication_names(output: &camino::Utf8Path, expected: &serde_json::Value) {
    assert_eq!(output.join("report.json").exists(), expected["report"]);
    assert_eq!(output.join("proposal.diff").exists(), expected["diff"]);
    if expected["diff"] == true {
        assert_eq!(
            std::fs::read(output.join("proposal.diff")).unwrap(),
            b"paired diff"
        );
    }
    if expected["report"] == true {
        let report: serde_json::Value =
            serde_json::from_slice(&std::fs::read(output.join("report.json")).unwrap()).unwrap();
        assert_eq!(report["diff"], "proposal.diff");
    }
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifact_render_diffDeadlineStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifact_render_diffInterruptedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifact_render_reportDeadlineStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifact_render_existingDiffStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_final_render_obeys_stop(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let code = |key: &str| i32::try_from(crate::quint_itf::number(&expected[key])).unwrap();
    let prior = (code("prior") != 0).then(|| Stop {
        exit_code: code("prior"),
        reason: "earlier stop".into(),
    });
    let (_project, _parent, mut runner) = runner_fixture().await;
    runner.finish_execution(prior.as_ref()).await.unwrap();
    runner.close().await.unwrap();
    let output = runner.output.clone();
    let existing = expected["existingDiff"] == true;
    if existing {
        runner
            .artifacts
            .write("proposal.diff", b"existing")
            .unwrap();
    }
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected second interrupt"));
    let deadline = code("interrupted") == 4;
    if deadline {
        runner.shutdown_deadline = Some(Instant::now() + Duration::from_millis(750));
    }
    let (entered, started) = tokio::sync::oneshot::channel();
    let (released, resumed) = tokio::sync::oneshot::channel();
    let (release, gate) = std::sync::mpsc::channel();
    let pause = move || {
        entered.send(()).unwrap();
        gate.recv_timeout(Duration::from_secs(5)).unwrap();
        released.send(()).unwrap();
    };
    let (diff, pause_report) = if code("diffError") != 0 {
        let diff: DiffRenderer = Box::new(move |_| {
            pause();
            Ok(b"late diff".to_vec())
        });
        (Some(diff), None)
    } else {
        ((!existing).then(|| fixed_diff(b"new diff")), Some(pause))
    };
    let mut task = tokio::spawn(async move {
        publish_final_artifacts(&mut runner, diff, prior, move |report, check| {
            if let Some(pause) = pause_report { pause(); }
            encode_report(&serde_json::json!({"diff": report.diff, "stop": report.stop, "diff_error": report.diff_error}), check)
        }).await
    });
    tokio::time::timeout(Duration::from_secs(2), started)
        .await
        .unwrap()
        .unwrap();
    if !deadline {
        signals.send(Ok(())).unwrap();
    }
    let outcome = tokio::time::timeout(Duration::from_millis(1500), &mut task).await;
    release.send(()).unwrap();
    tokio::time::timeout(Duration::from_secs(2), resumed)
        .await
        .unwrap()
        .unwrap();
    let Ok(outcome) = outcome else {
        let _ = task.await;
        panic!("reduce waited for the held artifact renderer after the stop");
    };
    let report_path = output.join("report.json");
    if expected["report"] == true {
        assert_eq!(outcome.unwrap().unwrap(), code("exit"));
        let report: serde_json::Value =
            serde_json::from_slice(&std::fs::read(report_path).unwrap()).unwrap();
        assert_eq!(report["diff_error"]["exit_code"], code("diffError"));
        assert_eq!(report["stop"]["exit_code"], code("exit"));
    } else {
        let error = outcome.unwrap().unwrap_err();
        assert_eq!(error.exit_code, code("exit"));
        assert_eq!(error.reason.starts_with("earlier stop"), code("prior") != 0);
        if expected["rollbackSkipped"] == true {
            assert!(
                error
                    .reason
                    .contains("shutdown deadline elapsed before rollback")
            );
        }
        assert!(!report_path.exists());
    }
    let diff = output.join("proposal.diff");
    if existing {
        assert_eq!(std::fs::read(diff).unwrap(), b"existing");
    } else {
        assert_eq!(diff.exists(), expected["sessionDiff"] == true);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_dropped_final_read_stops_at_the_next_checkpoint() {
    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_final_read_wait_heldStep_0.itf.json"
    ));
    let expected = &history.last().unwrap()["s"];
    assert_eq!(expected["waiter"]["tag"], "Dropped");
    let (_project, _parent, mut runner) = runner_fixture().await;
    runner.finish_execution(None).await.unwrap();
    runner.close().await.unwrap();
    runner.shutdown_deadline = Some(Instant::now() + Duration::from_secs(15));
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, gate) = std::sync::mpsc::channel();
    let (checked, checkpoint) = tokio::sync::oneshot::channel();
    let mut render = Box::pin(runner.render_final_artifact(move |check| {
        entered.send(()).unwrap();
        gate.recv_timeout(Duration::from_secs(5)).unwrap();
        let result = check();
        checked.send(result.is_ok()).unwrap();
        result.map_err(Stop::infrastructure)?;
        Ok(b"abandoned bytes".to_vec())
    }));
    tokio::select! {
        result = &mut render => panic!("render finished before it reached the held checkpoint: {result:?}"),
        reached = tokio::time::timeout(Duration::from_secs(2), started) => reached.unwrap().unwrap(),
    }
    drop(render);
    release.send(()).unwrap();
    let advanced = tokio::time::timeout(Duration::from_secs(2), checkpoint)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(advanced, expected["advancedAfterDrop"]);
    assert_eq!(!advanced, expected["worker"]["tag"] == "Stopped");
}

#[test]
fn quint_reduce_dropped_final_read_cancels_queued_work() {
    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_final_read_wait_queuedStep_0.itf.json"
    ));
    let expected = &history.last().unwrap()["s"];
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .max_blocking_threads(1)
        .build()
        .unwrap();
    runtime.block_on(async {
        let (_project, _parent, mut runner) = runner_fixture().await;
        runner.finish_execution(None).await.unwrap();
        runner.close().await.unwrap();
        let (entered, started) = tokio::sync::oneshot::channel();
        let (release, gate) = std::sync::mpsc::channel();
        let blocker = tokio::task::spawn_blocking(move || {
            entered.send(()).unwrap();
            gate.recv_timeout(Duration::from_secs(5)).unwrap();
        });
        started.await.unwrap();

        let (ran, result) = tokio::sync::oneshot::channel();
        let cutoff = Instant::now() + Duration::from_secs(15);
        let mut read = Box::pin(runner.await_final_read_only(cutoff, move |_| ran.send(())));
        std::future::poll_fn(|context| {
            assert!(std::future::Future::poll(read.as_mut(), context).is_pending());
            std::task::Poll::Ready(())
        })
        .await;
        drop(read);
        release.send(()).unwrap();
        blocker.await.unwrap();
        let ran = tokio::time::timeout(Duration::from_secs(2), result)
            .await
            .unwrap()
            .is_ok();
        assert_eq!(!ran, expected["worker"]["tag"] == "Stopped");
    });
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifact_staging_deadlineStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifact_staging_interruptStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifact_staging_keepsPriorStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifact_staging_completedStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_final_artifact_staging_obeys_stop(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let number = |key: &str| i32::try_from(crate::quint_itf::number(&expected[key])).unwrap();
    let observed = number("observedStop");
    let prior = (number("prior") != 0).then(|| Stop {
        reason: "earlier stop".into(),
        exit_code: number("prior"),
    });
    let (_project, _parent, mut runner) = runner_fixture().await;
    runner.finish_execution(prior.as_ref()).await.unwrap();
    runner.close().await.unwrap();
    let output = runner.output.clone();
    let (signal, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected second interrupt"));
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, gate) = std::sync::mpsc::channel();
    if observed != 0 {
        runner.final_artifact_fault = Some((
            "reduce.artifact.final_write_started",
            Box::new(move || {
                entered.send(()).unwrap();
                gate.recv_timeout(Duration::from_secs(5)).unwrap();
                Ok(())
            }),
        ));
    }
    if observed == 4 {
        runner.shutdown_deadline = Some(Instant::now() + Duration::from_millis(600));
    }
    let mut writing = tokio::spawn(async move {
        let result = publish_final_artifacts(&mut runner, None, prior, |report, check| {
            encode_report(&serde_json::json!({"stop": report.stop}), check)
        })
        .await;
        (runner, result)
    });
    if observed != 0 {
        tokio::time::timeout(Duration::from_secs(2), started)
            .await
            .unwrap()
            .unwrap();
        assert!(has_child_with_prefix(&output, ARTIFACT_STAGE_PREFIX));
        if observed == 130 {
            signal.send(Ok(())).unwrap();
        }
    }
    let Ok(done) = tokio::time::timeout(Duration::from_millis(1200), &mut writing).await else {
        release.send(()).unwrap();
        let _ = writing.await;
        panic!("the final report writer held up the stopped run");
    };
    let (mut runner, result) = done.unwrap();
    if observed != 0 {
        assert!(!output.join("report.json").exists());
        release.send(()).unwrap();
        runner
            .join_artifact_work(Instant::now() + Duration::from_secs(2))
            .await
            .unwrap();
    }
    let actual_exit = result
        .map_err(|stop| {
            if number("prior") != 0 {
                assert!(stop.reason.starts_with("earlier stop"));
            }
            stop.exit_code
        })
        .unwrap_or_else(std::convert::identity);
    assert_eq!(actual_exit, number("exit"));
    assert_eq!(
        output.join("report.json").is_file(),
        expected["published"] == true
    );
    assert!(!has_child_with_prefix(&output, ARTIFACT_STAGE_PREFIX));
    if observed == 4 {
        let error = runner
            .publish("proposal.diff", b"later".to_vec())
            .await
            .unwrap_err();
        assert_eq!(error.reason, "total_timeout");
        assert!(!output.join("proposal.diff").exists());
    }
}

#[rstest::rstest]
#[case::writing(include_str!("../../../../formal/quint/traces/reduce_final_artifact_staging_droppedWritingStep_0.itf.json"))]
#[case::measuring(include_str!("../../../../formal/quint/traces/reduce_final_artifact_staging_droppedMeasuringStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_final_artifact_staging_drop_retains_worker_receipt(#[case] trace: &str) {
    use super::output_copy::ArtifactWork;

    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let returned = history
        .iter()
        .find(|state| state["s"]["phase"]["tag"] == "Returned");
    let (_project, _parent, mut runner) = runner_fixture().await;
    runner.shutdown_deadline = Some(Instant::now() + Duration::from_secs(15));
    let output = runner.output.clone();
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, gate) = std::sync::mpsc::channel();
    let pause = if returned.is_some() {
        "reduce.output.before_final_capacity_measurement"
    } else {
        "reduce.artifact.final_write_started"
    };
    runner.final_artifact_fault = Some((
        pause,
        Box::new(move || {
            entered.send(()).unwrap();
            gate.recv_timeout(Duration::from_secs(5))
                .map_err(std::io::Error::other)
        }),
    ));

    let mut publication = Box::pin(publish_final_artifacts(&mut runner, None, None, |_, _| {
        Ok(b"{}".to_vec())
    }));
    tokio::select! {
        result = &mut publication => panic!("publication finished before the writer checkpoint: {result:?}"),
        reached = tokio::time::timeout(Duration::from_secs(2), started) => reached.unwrap().unwrap(),
    }
    assert!(has_child_with_prefix(&output, ARTIFACT_STAGE_PREFIX));
    drop(publication);
    release.send(()).unwrap();

    // Observe the worker settling before a later join can cancel it independently.
    let Some(ArtifactWork::Staging(work)) = &runner.artifact_work else {
        panic!("the runner must retain its staging receipt");
    };
    tokio::time::timeout(Duration::from_secs(2), async {
        while !work.is_finished() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    let settled = returned.map_or(expected, |state| &state["s"]);
    assert_eq!(
        has_child_with_prefix(&output, ARTIFACT_STAGE_PREFIX),
        settled["staged"]
    );
    assert_report_blocked_by_artifact_work(&mut runner).await;
    runner
        .join_artifact_work(Instant::now() + Duration::from_secs(2))
        .await
        .unwrap();
    assert_eq!(
        has_child_with_prefix(&output, ARTIFACT_STAGE_PREFIX),
        expected["staged"]
    );
    assert_eq!(output.join("report.json").exists(), expected["published"]);
}

#[rstest::rstest]
#[case::worker_panic(include_str!("../../../../formal/quint/traces/reduce_staging_confirmation_workerPanicStep_0.itf.json"))]
#[case::discard_error(include_str!("../../../../formal/quint/traces/reduce_staging_confirmation_discardFailedStep_0.itf.json"))]
#[tokio::test]
async fn quint_unconfirmed_staging_blocks_cleanup_and_reporting(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    assert_eq!(expected["work"]["tag"], "Unresolved");
    let worker_panics = expected["outcome"]["tag"] == "JoinFailed";
    let (_project, _parent, mut runner) = runner_fixture().await;
    let root = runner.root.path().to_owned();
    let source = runner.spool.as_ref().unwrap().path().join("staged-output");
    std::fs::write(&source, b"complete").unwrap();
    let name = "execution-0.bin";
    runner.output_copy_fault = Some((
        "reduce.trial_output.after_capacity",
        Box::new(move || {
            // The outer worker fault guard clears this slot at worker exit.
            std::mem::forget(crate::io_faults::arm("reduce.artifact.discard"));
            assert!(!worker_panics, "injected staging worker panic");
            Err(std::io::Error::other("injected post-copy capacity error"))
        }),
    ));

    let Err(failed) = runner
        .stage_trial_output(name, source.as_std_path(), 8)
        .await
    else {
        panic!("trial staging accepted an unconfirmed artifact");
    };
    if worker_panics {
        assert!(failed.reason.contains("injected staging worker panic"));
        assert!(has_child_with_prefix(&runner.output, ARTIFACT_STAGE_PREFIX));
    } else {
        assert!(failed.reason.contains("discard staged execution-0.bin"));
    }
    assert!(!runner.output.join(name).exists());
    runner.finish_execution(Some(&failed)).await.unwrap();
    let closed = runner.close().await;
    let report = runner.publish("report.json", b"{}".to_vec()).await;
    assert_eq!(closed.is_ok(), expected["reclaimed"], "{closed:?}");
    assert_eq!(report.is_ok(), expected["reported"], "{report:?}");
    assert_eq!(closed.unwrap_err().reason, failed.reason);
    assert_eq!(
        report.unwrap_err().reason,
        "artifact admission requires joined artifact work"
    );
    assert_eq!(!root.exists(), expected["reclaimed"]);
    assert!(source.exists());
    assert!(!crate::workspace::cleanup_marker_authorized(&root));
    assert!(!runner.output.join("report.json").exists());
}

#[tokio::test]
async fn quint_unconfirmed_staging_settlement_panic_is_sticky() {
    use super::output_copy::ArtifactWork;

    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_staging_confirmation_settlementPanicStep_0.itf.json"
    ));
    let expected = &history.last().unwrap()["s"];
    assert_eq!(expected["retriedFailure"], true);
    assert_eq!(expected["work"]["tag"], "Unresolved");
    let (_project, _parent, mut runner) = runner_fixture().await;
    runner.artifact_work = Some(ArtifactWork::Settling(tokio::spawn(async {
        panic!("injected staging settlement panic");
    })));
    let cutoff = Instant::now() + Duration::from_secs(2);
    let first = runner.join_artifact_work(cutoff).await.unwrap_err();
    assert!(first.reason.contains("injected staging settlement panic"));

    let second = tokio::spawn(async move { runner.join_artifact_work(cutoff).await })
        .await
        .expect("a subsequent join must not poll the consumed handle again")
        .unwrap_err();
    assert_eq!(
        (second.exit_code, second.reason),
        (first.exit_code, first.reason)
    );
}

#[tokio::test]
async fn quint_unconfirmed_staging_timeout_can_join_later() {
    use super::output_copy::ArtifactWork;

    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_staging_confirmation_timeoutThenJoinStep_0.itf.json"
    ));
    let expected = &history.last().unwrap()["s"];
    assert_eq!(expected["timedOut"], true);
    let (_project, _parent, mut runner) = runner_fixture().await;
    let (finish, release) = tokio::sync::oneshot::channel();
    runner.artifact_work = Some(ArtifactWork::Settling(tokio::spawn(async move {
        release.await.map_err(Stop::infrastructure)
    })));

    let timed_out = runner.join_artifact_work(Instant::now()).await.unwrap_err();
    assert_eq!(timed_out.reason, "artifact work did not stop");
    assert_report_blocked_by_artifact_work(&mut runner).await;
    finish.send(()).unwrap();
    runner
        .join_artifact_work(Instant::now() + Duration::from_secs(2))
        .await
        .unwrap();
    let root = runner.root.path().to_owned();
    runner.finish_execution(None).await.unwrap();
    runner.close().await.unwrap();
    assert_eq!(!root.exists(), expected["reclaimed"]);
    runner.publish("report.json", b"{}".to_vec()).await.unwrap();
    assert_eq!(
        runner.output.join("report.json").exists(),
        expected["reported"]
    );
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_diff_rollback_beforeInspectionStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_diff_rollback_afterInspectionStep_0.itf.json"))]
#[tokio::test]
async fn quint_diff_rollback_preserves_a_replacement(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let before_inspection = history
        .windows(2)
        .find(|pair| pair[0]["s"]["replaced"] == false && pair[1]["s"]["replaced"] == true)
        .expect("a replacement transition")[0]["s"]["phase"]["tag"]
        == "Published";
    let (_project, _parent, mut runner) = runner_fixture().await;
    let stop = Stop {
        reason: "earlier timeout".into(),
        exit_code: 4,
    };
    runner.finish_execution(Some(&stop)).await.unwrap();
    runner.close().await.unwrap();
    let output = runner.output.clone();
    let before_rollback = output.clone();
    let after_inspect = output.clone();
    if !before_inspection {
        runner.diff_rollback_fault = Some((
            "reduce.artifact.rollback.after_inspect",
            Box::new(move || replace_proposal(&after_inspect)),
        ));
    }

    let error = publish_final_artifacts(
        &mut runner,
        Some(fixed_diff(b"session diff")),
        Some(stop),
        move |_, _| {
            if before_inspection {
                replace_proposal(&before_rollback).map_err(Stop::infrastructure)?;
            }
            Err(Stop::infrastructure("injected report render failure"))
        },
    )
    .await
    .unwrap_err();

    let expected_exit = i32::try_from(crate::quint_itf::number(&expected["exit"])).unwrap();
    assert_eq!(error.exit_code, expected_exit);
    assert!(error.reason.starts_with("earlier timeout"));
    assert!(error.reason.contains("injected report render failure"));
    assert_eq!(expected["publicEntry"]["tag"], "Replacement");
    assert_eq!(
        std::fs::read(output.join("proposal.diff")).unwrap(),
        b"replacement"
    );
    assert_eq!(
        std::fs::read(output.join("moved.diff")).unwrap(),
        b"session diff"
    );
    assert!(!output.join("report.json").exists());
}

fn replace_proposal(output: &camino::Utf8Path) -> std::io::Result<()> {
    std::fs::rename(output.join("proposal.diff"), output.join("moved.diff"))?;
    std::fs::write(output.join("proposal.diff"), b"replacement")
}

#[cfg(unix)]
#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_diff_rollback_deadline_beforeClaimStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_diff_rollback_deadline_afterClaimStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_diff_rollback_deadline_interruptStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_diff_rollback_deadline_returns_while_io_is_held(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let interrupted = expected["interrupted"] == true;
    let isolated = expected["isolated"] == true;
    assert_eq!(
        expected["waiter"]["tag"],
        if isolated { "Unconfirmed" } else { "Skipped" }
    );
    let (_project, _parent, mut runner) = runner_fixture().await;
    let prior = Stop::infrastructure("earlier stop");
    runner.finish_execution(Some(&prior)).await.unwrap();
    runner.close().await.unwrap();
    let original_cutoff = Instant::now()
        + if interrupted {
            Duration::from_secs(15)
        } else {
            Duration::from_millis(900)
        };
    runner.shutdown_deadline = Some(original_cutoff);
    let output = runner.output.clone();
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected second interrupt"));
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, gate) = std::sync::mpsc::channel();
    let point = if isolated {
        "reduce.artifact.rollback.after_claim"
    } else {
        "reduce.artifact.rollback.after_inspect"
    };
    runner.diff_rollback_fault = Some((
        point,
        Box::new(move || {
            entered.send(()).unwrap();
            gate.recv_timeout(Duration::from_secs(7)).unwrap();
            Ok(())
        }),
    ));
    let mut session = tokio::spawn(async move {
        let outcome = publish_final_artifacts(
            &mut runner,
            Some(fixed_diff(b"session diff")),
            Some(prior),
            |_, _| Err(Stop::infrastructure("report failed")),
        )
        .await;
        (outcome, runner.shutdown_deadline)
    });
    tokio::time::timeout(Duration::from_secs(2), started)
        .await
        .unwrap()
        .unwrap();
    if interrupted {
        signals.send(Ok(())).unwrap();
    }
    let wait = if interrupted {
        Duration::from_millis(3400)
    } else {
        Duration::from_millis(1700)
    };
    let Ok(result) = tokio::time::timeout(wait, &mut session).await else {
        release.send(()).unwrap();
        let _ = session.await;
        panic!("reduce waited beyond the shutdown deadline for rollback I/O");
    };
    let (outcome, cutoff) = result.unwrap();
    let error = outcome.unwrap_err();
    let expected_exit = i32::try_from(crate::quint_itf::number(&expected["exit"])).unwrap();
    assert_eq!(error.exit_code, expected_exit);
    assert!(error.reason.starts_with("earlier stop"));
    assert!(error.reason.contains("report failed"));
    if interrupted {
        assert!(cutoff.unwrap() < original_cutoff);
    }
    let diff = output.join("proposal.diff");
    assert_eq!(diff.exists(), expected["publicDiff"] == true);
    assert!(!output.join("report.json").exists());
    let isolation = assert_rollback_isolation(&output, isolated, &error.reason);
    release.send(()).unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        while isolation.exists() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(diff.exists(), !isolated);
}

#[cfg(unix)]
#[rstest::rstest]
#[case::before_claim(include_str!("../../../../formal/quint/traces/reduce_diff_rollback_deadline_droppedBeforeClaimStep_0.itf.json"))]
#[case::after_claim(include_str!("../../../../formal/quint/traces/reduce_diff_rollback_deadline_droppedAfterClaimStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_diff_rollback_deadline_drop_closes_admission(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let after_claim = expected["waiter"]["tag"] == "DroppedAfterClaim";
    let (_project, _parent, mut runner) = runner_fixture().await;
    runner.shutdown_deadline = Some(Instant::now() + Duration::from_secs(10));
    let output = runner.output.clone();
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, gate) = std::sync::mpsc::channel();
    let point = if after_claim {
        "reduce.artifact.rollback.after_claim"
    } else {
        "reduce.artifact.rollback.after_inspect"
    };
    runner.diff_rollback_fault = Some((
        point,
        Box::new(move || {
            entered.send(()).unwrap();
            gate.recv_timeout(Duration::from_secs(5))
                .map_err(std::io::Error::other)
        }),
    ));

    let mut finalization = Box::pin(publish_final_artifacts(
        &mut runner,
        Some(fixed_diff(b"session diff")),
        None,
        |_, _| Err(Stop::infrastructure("report failed")),
    ));
    tokio::select! {
        result = &mut finalization => panic!("rollback finished before the held operation: {result:?}"),
        reached = tokio::time::timeout(Duration::from_secs(2), started) => reached.unwrap().unwrap(),
    }
    assert_eq!(output.join("proposal.diff").exists(), !after_claim);
    drop(finalization);
    release.send(()).unwrap();

    tokio::time::timeout(Duration::from_secs(2), async {
        while has_child_with_prefix(&output, ".hoimin-rollback-") {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("rollback worker removed the isolation directory");
    let diff = output.join("proposal.diff");
    assert_eq!(diff.exists(), expected["publicDiff"]);
    if expected["publicDiff"] == true {
        assert_eq!(std::fs::read(diff).unwrap(), b"session diff");
    }
}

#[cfg(unix)]
fn assert_rollback_isolation(
    output: &camino::Utf8Path,
    isolated: bool,
    reason: &str,
) -> std::path::PathBuf {
    let isolation = std::fs::read_dir(output)
        .unwrap()
        .map(|entry| entry.unwrap())
        .find(|entry| {
            entry
                .file_name()
                .to_string_lossy()
                .starts_with(".hoimin-rollback-")
        })
        .unwrap();
    if isolated {
        let recovery = format!("{}/proposal.diff", isolation.file_name().to_string_lossy());
        assert!(reason.contains(&recovery), "{reason}");
        assert_eq!(
            std::fs::read(isolation.path().join("proposal.diff")).unwrap(),
            b"session diff"
        );
    } else {
        assert!(
            reason.contains("shutdown deadline elapsed before rollback"),
            "{reason}"
        );
        assert!(!reason.contains(".hoimin-rollback-"));
    }
    isolation.path()
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifacts_completeStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifacts_baselineCollisionStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifacts_interruptedDiffCollisionStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifacts_bothCollideStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifacts_timedOutRollbackStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifacts_failedRollbackStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_final_artifacts_reportErrorStep_0.itf.json"))]
#[tokio::test]
async fn quint_reduce_final_artifacts_preserve_the_stop(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let code = |key: &str| i32::try_from(crate::quint_itf::number(&expected[key])).unwrap();
    let (_project, _output, mut runner) = runner_fixture().await;
    runner.finish_execution(None).await.unwrap();
    runner.close().await.unwrap();
    let had_report = expected["hadReport"].as_bool().unwrap();
    if had_report {
        runner
            .artifacts
            .write("report.json", b"existing report")
            .unwrap();
    }
    if expected["hadDiff"] == true {
        runner
            .artifacts
            .write("proposal.diff", b"existing diff")
            .unwrap();
    }
    let rollback_failed = expected["rollbackFailed"].as_bool().unwrap();
    if rollback_failed {
        runner.diff_rollback_fault = Some((
            "reduce.report.rollback_diff",
            Box::new(|| Err(std::io::Error::other("injected rollback failure"))),
        ));
    } else if code("reportError") != 0 && !had_report {
        runner.final_artifact_fault = Some((
            "reduce.output.measure",
            Box::new(|| Err(std::io::Error::other("injected report measurement failure"))),
        ));
    }
    let stop = (code("stop") != 0).then(|| Stop {
        reason: "original stop".into(),
        exit_code: code("stop"),
    });
    let diff = (expected["certified"] == true).then(|| fixed_diff(b"new diff"));

    let outcome = publish_final_artifacts(&mut runner, diff, stop, |report, check| {
        encode_report(&serde_json::json!({"diff": report.diff, "stop": report.stop, "diff_error": report.diff_error}), check)
    }).await;

    if code("reportError") == 0 {
        assert_eq!(outcome.unwrap(), code("exit"));
    } else {
        let stop = outcome.unwrap_err();
        assert_eq!(stop.exit_code, code("exit"));
        assert!(stop.reason.contains("report.json unavailable"));
        assert_eq!(stop.reason.contains("rollback failed"), rollback_failed);
        assert_eq!(stop.reason.starts_with("original stop"), code("stop") != 0);
    }
    let diff = runner.output.join("proposal.diff");
    match expected["diff"]["tag"].as_str().unwrap() {
        "Existing" => assert_eq!(std::fs::read(diff).unwrap(), b"existing diff"),
        "Published" => assert_eq!(std::fs::read(diff).unwrap(), b"new diff"),
        "Absent" => assert!(!diff.exists()),
        tag => panic!("unexpected diff state {tag}"),
    }
    let report = runner.output.join("report.json");
    match expected["report"]["tag"].as_str().unwrap() {
        "Existing" => assert_eq!(std::fs::read(report).unwrap(), b"existing report"),
        "Published" => {
            let body: serde_json::Value =
                serde_json::from_slice(&std::fs::read(report).unwrap()).unwrap();
            assert_eq!(
                body["diff"].as_str(),
                (expected["diff"]["tag"] == "Published").then_some("proposal.diff")
            );
            assert_eq!(
                body["stop"]["exit_code"].as_i64().unwrap_or(0),
                i64::from(code("exit"))
            );
            assert_eq!(
                body["diff_error"]["exit_code"].as_i64().unwrap_or(0),
                i64::from(code("diffError"))
            );
        }
        "Absent" => assert!(!report.exists()),
        tag => panic!("unexpected report state {tag}"),
    }
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_dispatch_disk_unchangedStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_dispatch_disk_growthStep_0.itf.json"))]
#[tokio::test]
async fn quint_reduce_dispatch_requires_fresh_disk_sample(#[case] trace: &str) {
    use crate::quint_itf::number;
    use std::num::NonZeroU64;

    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let expected_launch = expected["phase"]["tag"] == "Launched";
    let marker_parent = tempfile::tempdir().unwrap();
    let marker = marker_parent.path().join("child-ran");
    let python = std::env::var_os("PYTHON")
        .unwrap_or_else(|| if cfg!(windows) { "python" } else { "python3" }.into());
    let (_project, _artifacts, mut runner) = runner_with_command(vec![
        python,
        "-c".into(),
        "from pathlib import Path; import sys; Path(sys.argv[1]).touch()".into(),
        marker.as_os_str().to_owned(),
    ])
    .await;
    let baseline = runner.measure().unwrap().owned_bytes;
    let policy = DiskPolicy {
        max_owned_bytes: NonZeroU64::new(baseline + number(&expected["limit"])).unwrap(),
        min_free_bytes: NonZeroU64::new(number(&expected["reserve"])).unwrap(),
    };
    assert!(runner.monitor.stop_and_join(Duration::from_secs(2)).await);
    let meter = DiskMeter::new(
        vec![
            runner.root.disk_capability().unwrap(),
            runner.artifacts.capability(runner.output.clone()).unwrap(),
        ],
        SystemAvailableSpace,
    );
    runner.monitor = DiskMonitor::start_unmeasured_with_meter(
        meter,
        policy,
        vec![Arc::clone(&runner.root)],
        Duration::from_secs(120),
    )
    .unwrap();
    let growth = usize::try_from(number(&expected["afterPreparation"]["owned"])).unwrap();
    let files = if growth == 0 {
        Vec::new()
    } else {
        let original = runner
            .workspace
            .worker(0)
            .unwrap()
            .read("checks.py")
            .unwrap();
        vec![("checks.py".into(), vec![b'#'; original.len() + growth])]
    };

    let result = runner
        .execute(0, Arc::new(files), None, Duration::from_secs(5))
        .await;
    let launched = marker.exists();
    runner.finish_execution(None).await.unwrap();
    runner.close().await.unwrap();

    assert_eq!(launched, expected_launch, "process launch: {result:?}");
    if expected_launch {
        assert!(result.is_ok(), "{result:?}");
    } else {
        let stop = result.unwrap_err();
        assert_eq!(stop.exit_code, 4);
        assert!(stop.reason.contains("WorkspaceSizeExceeded"), "{stop:?}");
    }
}

struct HeldDispatchSample {
    entered: Arc<tokio::sync::Notify>,
    release: std::sync::mpsc::Receiver<()>,
    samples_before_hold: std::sync::atomic::AtomicUsize,
    available_bytes: u64,
}

impl crate::workspace::DiskMeasurement for HeldDispatchSample {
    fn measure(&self) -> std::io::Result<crate::workspace::MeterReading> {
        use std::sync::atomic::Ordering;
        if self
            .samples_before_hold
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |left| {
                left.checked_sub(1)
            })
            .is_err()
        {
            self.entered.notify_one();
            self.release
                .recv_timeout(Duration::from_secs(10))
                .map_err(std::io::Error::other)?;
        }
        Ok(crate::workspace::MeterReading {
            owned_bytes: 1,
            available_by_filesystem: BTreeMap::from([(
                crate::workspace::FilesystemKey(7),
                self.available_bytes,
            )]),
            conservative_entries: false,
            elapsed: Duration::ZERO,
        })
    }
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_disk_sample_deadline_heldStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_disk_sample_deadline_interruptHeldStep_0.itf.json"))]
#[tokio::test]
async fn quint_reduce_held_initial_sample_stops_without_reply(#[case] trace: &str) {
    let states = crate::quint_itf::states(trace);
    let expected = &states.last().unwrap()["s"];
    let (exit, reason) = match expected["outcome"]["tag"].as_str().unwrap() {
        "Expired" => (4, "total_timeout"),
        "Cancelled" => (130, "cancelled"),
        outcome => panic!("unsupported waiting outcome {outcome}"),
    };
    let (_project, _output, mut runner) = runner_fixture().await;
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected repeated interrupt"));
    let interrupted = expected["interrupted"].as_bool().unwrap();
    assert!(runner.monitor.stop_and_join(Duration::from_secs(2)).await);
    let entered = Arc::new(tokio::sync::Notify::new());
    let (release, hold) = std::sync::mpsc::channel();
    runner.monitor = DiskMonitor::start_unmeasured_with_meter(
        HeldDispatchSample {
            entered: Arc::clone(&entered),
            release: hold,
            samples_before_hold: 0.into(),
            available_bytes: u64::MAX,
        },
        DiskPolicy {
            max_owned_bytes: runner.config.limits.max_workspace_size,
            min_free_bytes: runner.config.limits.min_free_space,
        },
        vec![Arc::clone(&runner.root)],
        Duration::from_secs(120),
    )
    .unwrap();
    let deadline =
        Instant::now() + Duration::from_secs(crate::quint_itf::number(&expected["deadline"]));
    runner.deadline = deadline;

    let mut execution =
        Box::pin(runner.execute(0, Arc::new(Vec::new()), None, Duration::from_secs(1)));
    tokio::select! {
        result = &mut execution => panic!("execution finished before the sample: {result:?}"),
        () = entered.notified() => {},
        () = tokio::time::sleep(Duration::from_secs(2)) => panic!("monitor did not begin the sample"),
    }
    tokio::time::pause();
    let bound = if interrupted {
        signals.send(Ok(())).unwrap();
        tokio::task::yield_now().await;
        Instant::now() + Duration::from_millis(10)
    } else {
        deadline + Duration::from_millis(1)
    };
    let stopped_while_held = tokio::time::timeout_at(bound, &mut execution).await;
    release.send(()).unwrap();
    drop(execution);
    tokio::time::resume();

    let stop = stopped_while_held
        .expect("the sample must not delay the requested stop")
        .unwrap_err();
    assert_eq!((stop.exit_code, stop.reason.as_str()), (exit, reason));
    let original_cutoff = runner.shutdown_deadline;
    if interrupted {
        assert!(original_cutoff.is_some_and(|cutoff| cutoff < deadline));
    }
    runner.finish_execution(Some(&stop)).await.unwrap();
    if interrupted {
        assert_eq!(runner.shutdown_deadline, original_cutoff);
    }
    runner.close().await.unwrap();
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_variant_preparation_heldRenderingStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_variant_preparation_heldHashingStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_variant_preparation_heldDiskStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_variant_preparation_observes_stop_while_work_is_held(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let decision = expected["decision"]["tag"].as_str().unwrap();
    let (code, reason) = match decision {
        "Deadline" => (4, "total_timeout"),
        "Interrupted" => (130, "cancelled"),
        "DiskStopped" => (4, "FilesystemReserveReached"),
        other => panic!("unexpected decision {other}"),
    };
    assert_eq!(expected["submitted"], false);

    let (_project, _artifacts, mut runner) = runner_fixture().await;
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected repeated interrupt"));
    let release_disk = if decision == "DiskStopped" {
        assert!(runner.monitor.stop_and_join(Duration::from_secs(2)).await);
        let entered = Arc::new(tokio::sync::Notify::new());
        let (release, hold) = std::sync::mpsc::channel();
        runner.monitor = DiskMonitor::start_unmeasured_with_meter(
            HeldDispatchSample {
                entered: Arc::clone(&entered),
                release: hold,
                samples_before_hold: 0.into(),
                available_bytes: 0,
            },
            disk_policy(&runner.config.limits),
            vec![Arc::clone(&runner.root)],
            Duration::from_secs(120),
        )
        .unwrap();
        let mut sample = Box::pin(runner.monitor.sample_now());
        tokio::select! {
            () = entered.notified() => {},
            result = &mut sample => panic!("disk sample finished before the hold: {result:?}"),
            () = tokio::time::sleep(Duration::from_secs(2)) => panic!("disk sample did not start"),
        }
        Some(release)
    } else {
        None
    };

    let (entered, started) = tokio::sync::oneshot::channel();
    let (released, finished) = tokio::sync::oneshot::channel();
    let (release, hold) = std::sync::mpsc::channel();
    if decision == "Deadline" {
        runner.deadline = Instant::now() + Duration::from_millis(400);
    }
    let mut task = tokio::spawn(async move {
        let result = runner
            .prepare_variant(move |check| {
                entered.send(()).unwrap();
                hold.recv_timeout(Duration::from_secs(5)).unwrap();
                released.send(check().is_err()).unwrap();
            })
            .await;
        (runner, result)
    });
    tokio::time::timeout(Duration::from_secs(2), started)
        .await
        .unwrap()
        .unwrap();
    if decision == "Interrupted" {
        signals.send(Ok(())).unwrap();
    }
    if let Some(release_disk) = &release_disk {
        release_disk.send(()).unwrap();
    }
    let timely = tokio::time::timeout(Duration::from_secs(2), &mut task).await;
    release.send(()).unwrap();
    let worker_cancelled = tokio::time::timeout(Duration::from_secs(2), finished)
        .await
        .unwrap()
        .unwrap();
    drop(release_disk);

    let (mut runner, result) = timely
        .expect("candidate preparation held the session after a stop")
        .unwrap();
    assert!(worker_cancelled);
    let stop = result.unwrap_err();
    assert_eq!(stop.exit_code, code);
    assert!(stop.reason.contains(reason), "{stop:?}");
    assert!(runner.observations.is_empty());
    runner.finish_execution(Some(&stop)).await.unwrap();
    runner.close().await.unwrap();
}

#[test]
fn quint_variant_preparation_drops_queued_work_before_admission() {
    use std::{
        future::Future,
        task::{Context, Waker},
    };

    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_variant_preparation_droppedQueuedStep_0.itf.json"
    ));
    let admitted = history
        .iter()
        .any(|row| row["s"]["worker"]["tag"] == "Rendering");
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .max_blocking_threads(1)
        .build()
        .unwrap();
    runtime.block_on(async {
        let (_project, _output, mut runner) = runner_fixture().await;
        let (entered, started) = tokio::sync::oneshot::channel();
        let (release, hold) = std::sync::mpsc::channel();
        let blocker = tokio::task::spawn_blocking(move || {
            entered.send(()).unwrap();
            hold.recv_timeout(Duration::from_secs(5)).unwrap();
        });
        tokio::time::timeout(Duration::from_secs(2), started)
            .await
            .unwrap()
            .unwrap();
        let (invoked, invocation) = tokio::sync::oneshot::channel();
        let mut preparation = Box::pin(runner.prepare_variant(move |_| invoked.send(()).unwrap()));
        assert!(
            preparation
                .as_mut()
                .poll(&mut Context::from_waker(Waker::noop()))
                .is_pending()
        );
        drop(preparation);
        release.send(()).unwrap();
        blocker.await.unwrap();
        let invocation = tokio::time::timeout(Duration::from_secs(2), invocation)
            .await
            .expect("the queued preparation released its callback");
        assert_eq!(invocation.is_ok(), admitted);
    });
}

#[rstest::rstest]
#[case::abandoned(false, include_str!("../../../../formal/quint/traces/reduce_variant_preparation_droppedRenderingStep_0.itf.json"))]
#[case::parked_deadline(true, include_str!("../../../../formal/quint/traces/reduce_variant_preparation_parkedDeadlineStep_0.itf.json"))]
#[tokio::test]
async fn quint_variant_preparation_closes_the_next_checkpoint(
    #[case] parked_until_deadline: bool,
    #[case] trace: &str,
) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let allowed = history
        .iter()
        .any(|row| row["s"]["worker"]["tag"] == "Hashing");
    if parked_until_deadline {
        assert!(history.iter().any(|row| {
            row["s"]["worker"]["tag"] == "Stopped" && row["s"]["decision"]["tag"] == "Waiting"
        }));
    }

    let (_project, _output, mut runner) = runner_fixture().await;
    if parked_until_deadline {
        runner.deadline = Instant::now() + Duration::from_secs(3);
    }
    let deadline = runner.deadline;
    let (entered, started) = tokio::sync::oneshot::channel();
    let (checked, observed) = tokio::sync::oneshot::channel();
    let (release, hold) = std::sync::mpsc::channel();
    let mut preparation = Box::pin(runner.prepare_variant(move |check| {
        entered.send(()).unwrap();
        hold.recv_timeout(Duration::from_secs(5)).unwrap();
        checked.send(check().is_ok()).unwrap();
    }));
    tokio::select! {
        result = &mut preparation => panic!("preparation returned before its checkpoint: {result:?}"),
        started = tokio::time::timeout(Duration::from_secs(2), started) => started.unwrap().unwrap(),
    }
    let parked = if parked_until_deadline {
        tokio::time::sleep_until(deadline).await;
        Some(preparation)
    } else {
        drop(preparation);
        None
    };
    release.send(()).unwrap();
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(2), observed)
            .await
            .unwrap()
            .unwrap(),
        allowed
    );
    if let Some(parked) = parked {
        // Observe the stop only after the callback has checked the cutoff on its own.
        let stop = parked.await.unwrap_err();
        assert_eq!(expected["decision"]["tag"], "Deadline");
        assert_eq!((stop.exit_code, stop.reason.as_str()), (4, "total_timeout"));
    } else {
        assert_eq!(expected["decision"]["tag"], "Abandoned");
    }
}

struct DiscardedVariant(Option<tokio::sync::oneshot::Sender<()>>);

impl Drop for DiscardedVariant {
    fn drop(&mut self) {
        if let Some(discarded) = self.0.take() {
            let _ = discarded.send(());
        }
    }
}

#[test]
fn quint_variant_preparation_disposes_an_unread_result() {
    use std::{
        future::Future,
        task::{Context, Waker},
    };

    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_variant_preparation_droppedReadyStep_0.itf.json"
    ));
    let expected = &history.last().unwrap()["s"];
    assert_eq!(expected["worker"]["tag"], "Ready");
    assert_eq!(expected["decision"]["tag"], "Abandoned");
    assert_eq!(expected["submitted"], false);
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .max_blocking_threads(1)
        .build()
        .unwrap();
    runtime.block_on(async {
        let (_project, _output, mut runner) = runner_fixture().await;
        let (entered, started) = tokio::sync::oneshot::channel();
        let (release, hold) = std::sync::mpsc::channel();
        let (discarded, mut disposal) = tokio::sync::oneshot::channel();
        let mut preparation = Box::pin(runner.prepare_variant(move |_| {
            entered.send(()).unwrap();
            hold.recv_timeout(Duration::from_secs(5)).unwrap();
            DiscardedVariant(Some(discarded))
        }));
        assert!(
            preparation
                .as_mut()
                .poll(&mut Context::from_waker(Waker::noop()))
                .is_pending()
        );
        tokio::time::timeout(Duration::from_secs(2), started)
            .await
            .unwrap()
            .unwrap();
        // The sole blocking worker sends the result before it can run this task.
        let after_preparation = tokio::task::spawn_blocking(|| ());
        release.send(()).unwrap();
        tokio::time::timeout(Duration::from_secs(2), after_preparation)
            .await
            .unwrap()
            .unwrap();
        assert!(matches!(
            disposal.try_recv(),
            Err(tokio::sync::oneshot::error::TryRecvError::Empty)
        ));
        drop(preparation);
        tokio::time::timeout(Duration::from_secs(2), disposal)
            .await
            .unwrap()
            .unwrap();
    });
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_disk_sample_deadline_publishedStopStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_disk_sample_deadline_publishedInterruptStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_disk_sample_deadline_publishedDeadlineStep_0.itf.json"))]
#[tokio::test]
async fn reduce_observes_a_published_disk_stop_without_waiting_for_another_reading(
    #[case] trace: &str,
) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let (code, reason) = match expected["outcome"]["tag"].as_str().unwrap() {
        "DiskStopped" => (4, "FilesystemReserveReached"),
        "Cancelled" => (130, "cancelled"),
        "Expired" => (4, "total_timeout"),
        other => panic!("unexpected outcome {other}"),
    };
    let (_project, _artifacts, mut runner) = runner_fixture().await;
    assert!(runner.monitor.stop_and_join(Duration::from_secs(2)).await);
    let entered = Arc::new(tokio::sync::Notify::new());
    let (release, hold) = std::sync::mpsc::channel();
    runner.monitor = DiskMonitor::start_unmeasured_with_meter(
        HeldDispatchSample {
            entered: Arc::clone(&entered),
            release: hold,
            samples_before_hold: 1.into(),
            available_bytes: 0,
        },
        disk_policy(&runner.config.limits),
        vec![Arc::clone(&runner.root)],
        Duration::from_secs(120),
    )
    .unwrap();
    let published = runner.monitor.sample_now().await.unwrap();
    assert_eq!(
        published.reason.kind(),
        hoimin_core::DiskStopReason::FilesystemReserveReached
    );
    if expected["outcome"]["tag"] == "Expired" {
        runner.deadline = Instant::now();
    } else if expected["interrupted"] == true {
        runner.interrupts = crate::interrupt::monitor_with_ready_signal(Ok(()));
    }

    let observed = tokio::select! {
        result = runner.check_execution_disk() => Some(result),
        () = entered.notified() => None,
        () = tokio::time::sleep(Duration::from_secs(2)) => panic!("pending disk stop was not observed"),
    };
    drop(release);
    runner
        .finish_execution(Some(&Stop::budget()))
        .await
        .unwrap();
    runner.close().await.unwrap();

    let error = observed
        .expect("requested another scan after the disk stop was published")
        .unwrap_err();
    assert_eq!(error.exit_code, code);
    assert!(error.reason.contains(reason), "{error:?}");
}

#[rstest::rstest]
#[case::admission_deadline(include_str!("../../../../formal/quint/traces/reduce_output_publication_admissionDeadlineStep_0.itf.json"))]
#[case::postcopy_deadline(include_str!("../../../../formal/quint/traces/reduce_output_publication_postcopyDeadlineStep_0.itf.json"))]
#[case::admission_interrupt(include_str!("../../../../formal/quint/traces/reduce_output_publication_admissionInterruptStep_0.itf.json"))]
#[case::postcopy_interrupt(include_str!("../../../../formal/quint/traces/reduce_output_publication_postcopyInterruptStep_0.itf.json"))]
#[tokio::test]
async fn reduce_trial_output_samples_obey_run_stop(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let copied = history.iter().any(|state| state["s"]["staged"] == true);
    let interrupted = expected["stop"]["tag"] == "Interrupted";
    let python = std::env::var_os("PYTHON")
        .unwrap_or_else(|| if cfg!(windows) { "python" } else { "python3" }.into());
    let (_project, _artifacts, mut runner) =
        runner_with_command(vec![python, "-c".into(), "print('captured')".into()]).await;
    assert!(runner.monitor.stop_and_join(Duration::from_secs(2)).await);
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected repeated interrupt"));
    let entered = Arc::new(tokio::sync::Notify::new());
    let (release, hold) = std::sync::mpsc::channel();
    runner.monitor = DiskMonitor::start_unmeasured_with_meter(
        HeldDispatchSample {
            entered: Arc::clone(&entered),
            release: hold,
            samples_before_hold: (2 + usize::from(copied)).into(),
            available_bytes: u64::MAX,
        },
        disk_policy(&runner.config.limits),
        vec![Arc::clone(&runner.root)],
        Duration::from_secs(120),
    )
    .unwrap();
    let deadline = runner.deadline;
    let destination = runner.output.join("execution-0.bin");
    let spool = runner.spool.as_ref().unwrap().path().to_owned();
    let mut execution =
        Box::pin(runner.execute(0, Arc::new(Vec::new()), None, Duration::from_secs(5)));
    tokio::select! {
        result = &mut execution => panic!("trial finished before its held output sample: {result:?}"),
        () = entered.notified() => {},
        () = tokio::time::sleep(Duration::from_secs(5)) => panic!("trial did not reach its output sample"),
    }
    let file_before_stop = destination.exists();
    let staged_before_stop =
        has_child_with_prefix(destination.parent().unwrap(), ARTIFACT_STAGE_PREFIX);
    tokio::time::pause();
    let bound = if interrupted {
        signals.send(Ok(())).unwrap();
        tokio::task::yield_now().await;
        Instant::now() + Duration::from_millis(10)
    } else {
        // The staging worker can wait for the monitor on a blocking thread.
        // Advance the paused clock explicitly while both workers are held.
        tokio::time::advance(deadline.saturating_duration_since(Instant::now())).await;
        deadline + Duration::from_millis(1)
    };
    let stopped_while_held = tokio::time::timeout_at(bound, &mut execution).await;
    release.send(()).unwrap();
    drop(execution);
    tokio::time::resume();
    let file_after_stop = destination.exists();
    let recorded = !runner.observations.is_empty();
    let spool_retained = std::fs::read_dir(spool).unwrap().next().is_some();
    let _ = runner.finish_execution(Some(&Stop::budget())).await;
    runner.close().await.unwrap();

    let stop = stopped_while_held
        .expect("outstanding output sample ignored the stop")
        .unwrap_err();
    let expected_stop = if interrupted {
        (130, "cancelled")
    } else {
        (4, "total_timeout")
    };
    assert_eq!((stop.exit_code, stop.reason.as_str()), expected_stop);
    assert!(!file_before_stop);
    assert_eq!(staged_before_stop, copied);
    assert_eq!(file_after_stop, expected["destination"]["tag"] == "Written");
    assert!(!has_child_with_prefix(
        &runner.output,
        ARTIFACT_STAGE_PREFIX
    ));
    assert_eq!(recorded, expected["recorded"].as_bool().unwrap());
    assert_eq!(spool_retained, expected["spool"].as_bool().unwrap());
}

#[rstest::rstest]
#[case::admission_deadline(include_str!("../../../../formal/quint/traces/reduce_output_capacity_scan_admissionDeadlineStep_0.itf.json"))]
#[case::admission_interrupt(include_str!("../../../../formal/quint/traces/reduce_output_capacity_scan_admissionInterruptStep_0.itf.json"))]
#[case::postcopy_deadline(include_str!("../../../../formal/quint/traces/reduce_output_capacity_scan_postCopyDeadlineStep_0.itf.json"))]
#[case::postcopy_interrupt(include_str!("../../../../formal/quint/traces/reduce_output_capacity_scan_postCopyInterruptStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_reduce_trial_output_stops_while_capacity_scan_is_held(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let stopped = &history[2]["s"];
    let after_copy = stopped["phase"]["tag"] == "PostCopy";
    let interrupted = stopped["decision"]["tag"] == "Interrupted";
    assert_eq!(stopped["worker"]["tag"], "Reading");
    assert_eq!(history.last().unwrap()["s"]["reclaimed"], true);

    let (_project, _artifacts, mut runner) = runner_fixture().await;
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected repeated interrupt"));
    let source = runner.spool.as_ref().unwrap().path().join("held-output");
    std::fs::write(&source, b"captured").unwrap();
    let retained = source.clone();
    let output = runner.output.clone();
    let name = "execution-0.bin";
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, hold) = std::sync::mpsc::channel();
    let point = if after_copy {
        "reduce.trial_output.after_capacity"
    } else {
        "reduce.trial_output.before_capacity"
    };
    runner.output_copy_fault = Some((
        point,
        Box::new(move || {
            entered.send(()).unwrap();
            hold.recv_timeout(Duration::from_secs(6))
                .map_err(std::io::Error::other)
        }),
    ));
    if !interrupted {
        runner.deadline = Instant::now() + Duration::from_millis(500);
    }
    let mut task = tokio::spawn(async move {
        let result = runner
            .stage_trial_output(name, source.as_std_path(), 8)
            .await
            .map(drop);
        (runner, result)
    });
    tokio::time::timeout(Duration::from_secs(3), started)
        .await
        .expect("capacity scan must start")
        .unwrap();
    let staged_during_scan = has_child_with_prefix(&output, ARTIFACT_STAGE_PREFIX);
    if interrupted {
        signals.send(Ok(())).unwrap();
    }
    let Ok(result) = tokio::time::timeout(Duration::from_secs(2), &mut task).await else {
        release.send(()).unwrap();
        let _ = task.await;
        panic!("synchronous capacity scan held the trial after a stop");
    };
    let (mut runner, result) = result.unwrap();
    let pending = runner.artifact_work.is_some();
    let published_during_scan = output.join(name).exists();
    let spool_retained = retained.exists();
    assert_report_blocked_by_artifact_work(&mut runner).await;
    release.send(()).unwrap();
    let stop = result.unwrap_err();
    assert_eq!(
        (stop.exit_code, stop.reason.as_str()),
        if interrupted {
            (130, "cancelled")
        } else {
            (4, "total_timeout")
        }
    );
    assert!(pending);
    assert_eq!(staged_during_scan, stopped["staged"].as_bool().unwrap());
    assert!(!published_during_scan);
    assert!(spool_retained);
    runner.finish_execution(Some(&stop)).await.unwrap();
    runner.close().await.unwrap();
    assert!(runner.observations.is_empty());
    assert!(!output.join(name).exists());
    assert!(!has_child_with_prefix(&output, ARTIFACT_STAGE_PREFIX));
    assert!(!retained.exists());
}

#[tokio::test]
async fn quint_trial_output_dropped_sample_releases_the_staged_copy() {
    use super::output_copy::ArtifactWork;

    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_trial_output_permits_droppedDuringSampleStep_0.itf.json"
    ));
    let during_sample = &history
        .iter()
        .find(|row| row["s"]["sample"]["tag"] == "Sampling")
        .unwrap()["s"];
    let settled = &history
        .iter()
        .find(|row| {
            row["s"]["sample"]["tag"] == "Sampling" && row["s"]["worker"]["tag"] == "Settled"
        })
        .unwrap()["s"];
    let expected = &history.last().unwrap()["s"];
    let (_project, _artifacts, mut runner) = runner_fixture().await;
    let root = runner.root.path().to_owned();
    let output = runner.output.clone();
    let source = runner.spool.as_ref().unwrap().path().join("pending-output");
    std::fs::write(&source, b"captured").unwrap();
    let name = "execution-0.bin";
    assert!(runner.monitor.stop_and_join(Duration::from_secs(2)).await);
    let entered = Arc::new(tokio::sync::Notify::new());
    let (release, hold) = std::sync::mpsc::channel();
    runner.monitor = DiskMonitor::start_unmeasured_with_meter(
        HeldDispatchSample {
            entered: Arc::clone(&entered),
            release: hold,
            samples_before_hold: 1.into(),
            available_bytes: u64::MAX,
        },
        disk_policy(&runner.config.limits),
        vec![Arc::clone(&runner.root)],
        Duration::from_secs(120),
    )
    .unwrap();
    let mut stage = Box::pin(runner.stage_trial_output(name, source.as_std_path(), 8));
    tokio::select! {
        _ = &mut stage => panic!("staging returned while the post-copy sample was held"),
        () = entered.notified() => {},
        () = tokio::time::sleep(Duration::from_secs(3)) => panic!("the post-copy sample never started"),
    }
    let staged = std::fs::read_dir(&output)
        .unwrap()
        .map(Result::unwrap)
        .find(|entry| {
            entry
                .file_name()
                .to_string_lossy()
                .starts_with(ARTIFACT_STAGE_PREFIX)
        });
    assert_eq!(staged.is_some(), during_sample["staged"]);
    assert_eq!(during_sample["copyComplete"], true);
    assert_eq!(std::fs::read(staged.unwrap().path()).unwrap(), b"captured");
    drop(stage);
    let Some(ArtifactWork::Staging(task)) = &runner.artifact_work else {
        panic!("the runner must retain the staging task");
    };
    tokio::time::timeout(Duration::from_secs(2), async {
        while !task.is_finished() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("the worker must settle while the monitor still holds the sample");
    assert_eq!(
        has_child_with_prefix(&runner.output, ARTIFACT_STAGE_PREFIX),
        settled["staged"]
    );
    assert!(source.exists());
    assert!(!crate::workspace::cleanup_marker_authorized(&root));
    assert_report_blocked_by_artifact_work(&mut runner).await;
    release.send(()).unwrap();
    runner.finish_execution(None).await.unwrap();
    runner.close().await.unwrap();
    assert_eq!(!root.exists(), expected["reclaimed"]);
    assert_eq!(expected["handedOff"], false);
    assert!(!runner.output.join(name).exists());
    assert!(!source.exists());
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_shutdown_cleanup_quiescentStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_shutdown_cleanup_reapUnprovenStep_0.itf.json"))]
#[tokio::test]
async fn quint_reduce_shutdown_requires_quiescence_before_cleanup(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let quiescent = match history[1]["s"]["drain"]["tag"].as_str().unwrap() {
        "Quiescent" => true,
        "ReapUnproven" => false,
        drain => panic!("unsupported drain outcome {drain}"),
    };
    let (_project, _artifacts, mut runner) = runner_fixture().await;
    let root = Arc::clone(&runner.root);
    let worker = runner.workspace.worker(0).unwrap().root().to_owned();
    let spool = runner.spool.as_ref().unwrap().path().to_owned();
    if !quiescent {
        runner.process.inject_process_reap_failure();
    }

    let drained = runner.finish_execution(None).await;
    let after_drain = (worker.exists(), spool.exists());
    let closed = runner.close().await;
    let after_close = (worker.exists(), spool.exists());
    let root_exists = root.path().exists();
    let marker_authorized = crate::workspace::cleanup_marker_authorized(root.path());
    let monitor_joined =
        runner.monitor_stopped && runner.monitor.stop_and_join(Duration::ZERO).await;
    drop(runner);
    if root_exists {
        let cleanup = root.cleanup(Duration::from_secs(2));
        assert_eq!(
            cleanup.disposition,
            crate::workspace::CleanupDisposition::Clean
        );
    }

    assert_eq!(drained.is_ok(), quiescent, "{drained:?}");
    let expected_drain = history[1]["s"]["childrenPresent"].as_bool().unwrap();
    let expected_close = expected["childrenPresent"].as_bool().unwrap();
    assert_eq!(after_drain, (expected_drain, expected_drain));
    assert_eq!(after_close, (expected_close, expected_close));
    assert_eq!(monitor_joined, expected["monitorJoined"].as_bool().unwrap());
    assert_eq!(root_exists, expected["cleanup"]["tag"] == "Retained");
    if root_exists {
        assert_eq!(
            marker_authorized,
            expected["readyMarker"].as_bool().unwrap()
        );
    }
    assert!(closed.is_ok(), "{closed:?}");
}

#[tokio::test]
async fn reduce_keeps_children_while_the_disk_monitor_is_scanning() {
    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_shutdown_cleanup_heldMonitorStep_0.itf.json"
    ));
    let expected = &history.last().unwrap()["s"];
    let (_project, _artifacts, mut runner) = runner_fixture().await;
    let root = Arc::clone(&runner.root);
    let worker = runner.workspace.worker(0).unwrap().root().to_owned();
    let spool = runner.spool.as_ref().unwrap().path().to_owned();
    assert!(runner.monitor.stop_and_join(Duration::from_secs(2)).await);
    let entered = Arc::new(tokio::sync::Notify::new());
    let (release, hold) = std::sync::mpsc::channel();
    runner.monitor = DiskMonitor::start_unmeasured_with_meter(
        HeldDispatchSample {
            entered: Arc::clone(&entered),
            release: hold,
            samples_before_hold: 0.into(),
            available_bytes: u64::MAX,
        },
        disk_policy(&runner.config.limits),
        vec![Arc::clone(&root)],
        Duration::from_secs(120),
    )
    .unwrap();
    {
        let sample = runner.monitor.sample_now();
        tokio::pin!(sample);
        tokio::select! {
            () = entered.notified() => {},
            failure = &mut sample => panic!("scan returned before being released: {failure:?}"),
            () = tokio::time::sleep(Duration::from_secs(2)) => panic!("scan did not start"),
        }
    }

    runner.finish_execution(None).await.unwrap();
    let after_drain = (worker.exists(), spool.exists());
    runner.shutdown_deadline = Some(Instant::now());
    let closed = runner.close().await;
    let after_close = (worker.exists(), spool.exists());
    let marker_authorized = crate::workspace::cleanup_marker_authorized(root.path());
    release.send(()).unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        while !runner.monitor.stop_and_join(Duration::ZERO).await {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    drop(runner);
    let after_drop = (worker.exists(), spool.exists());
    root.cleanup(Duration::from_secs(2));

    let expected_drain = history[1]["s"]["childrenPresent"].as_bool().unwrap();
    let expected_close = expected["childrenPresent"].as_bool().unwrap();
    assert_eq!(after_drain, (expected_drain, expected_drain));
    assert_eq!(after_close, (expected_close, expected_close));
    assert_eq!(after_drop, after_close);
    assert_eq!(
        marker_authorized,
        expected["readyMarker"].as_bool().unwrap()
    );
    assert_eq!(closed.unwrap_err().reason, "disk monitor did not stop");
}

#[rstest::rstest]
#[case(3)]
#[case(5)]
#[tokio::test]
async fn successful_search_keeps_remaining_budget_for_cleanup(#[case] elapsed: u64) {
    // Arrange: prepare real workspace capabilities without launching a test process.
    let (_project, _output, mut runner) = runner_fixture().await;
    runner.finish_execution(None).await.unwrap();
    tokio::time::pause();
    tokio::time::advance(Duration::from_secs(elapsed)).await;

    // Act: cleanup starts after the failure grace, within the search's total budget.
    let result = runner.close().await;
    tokio::time::resume();

    // Assert: successful work must not fail merely because two seconds have elapsed.
    assert!(result.is_ok(), "{result:?}");
    assert!(!runner.root.path().exists());
}

#[tokio::test]
async fn reduce_shutdown_retains_the_stop_when_process_reaping_is_unproven() {
    let (_project, _output, mut runner) = runner_fixture().await;
    runner.process.inject_process_reap_failure();
    let stop = Stop {
        reason: hoimin_core::WORKSPACE_SIZE_EXCEEDED.to_owned(),
        exit_code: 4,
    };

    let stops = finish_runner(&mut runner, FinalizationStops::new(Some(stop.clone()))).await;
    assert!(runner.root.path().exists());
    runner.root.cleanup(Duration::from_secs(2));

    let result = stops.primary.unwrap();
    assert_eq!(result.exit_code, stop.exit_code);
    assert_eq!(result.reason, stop.reason);
    assert_eq!(stops.secondary.len(), 1);
    assert_eq!(stops.secondary[0].exit_code, 3);
    assert!(stops.secondary[0].reason.contains("all_reaped: false"));
}

#[tokio::test]
async fn reduce_shutdown_retains_cancelled_status_when_cleanup_marker_fails() {
    let (_project, _output, mut runner) = runner_fixture().await;
    runner.root_cleanup_fault = Some((
        "ready.reserved.activate",
        Box::new(|| Err(std::io::Error::other("injected cleanup marker failure"))),
    ));

    let stops = finish_runner(
        &mut runner,
        FinalizationStops::new(Some(Stop::interrupt(Ok(())))),
    )
    .await;

    assert!(runner.root.path().exists());
    runner.root.cleanup(Duration::from_secs(2));
    let primary = stops.primary.unwrap();
    assert_eq!(primary.exit_code, 130);
    assert_eq!(primary.reason, "cancelled");
    assert_eq!(stops.secondary.len(), 1);
    assert!(
        stops.secondary[0]
            .reason
            .contains("activate reserved cleanup marker")
    );
}

#[rstest::rstest]
#[case(include_str!("../../../../formal/quint/traces/reduce_root_cleanup_io_heldMarkerStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_root_cleanup_io_heldRemovalStep_0.itf.json"))]
#[case(include_str!("../../../../formal/quint/traces/reduce_root_cleanup_io_interruptedRemovalStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_root_cleanup_io_returns_without_certifying_held_cleanup(#[case] trace: &str) {
    let history = crate::quint_itf::states(trace);
    let expected = &history.last().unwrap()["s"];
    let interrupted = expected["interrupted"] == true;
    let marking = expected["work"]["tag"] == "Marking";
    let (_project, _parent, mut runner) = runner_fixture().await;
    let original_cutoff = Instant::now()
        + if interrupted {
            Duration::from_secs(15)
        } else {
            Duration::from_millis(900)
        };
    runner.shutdown_deadline = Some(original_cutoff);
    let root = Arc::clone(&runner.root);
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected second interrupt"));
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, gate) = std::sync::mpsc::channel();
    let point = if marking {
        "ready.reserved.activate"
    } else {
        "owner.root_identity"
    };
    runner.root_cleanup_fault = Some((
        point,
        Box::new(move || {
            entered.send(()).unwrap();
            gate.recv_timeout(Duration::from_secs(7)).unwrap();
            Ok(())
        }),
    ));
    let mut session = tokio::spawn(async move {
        let stops = finish_runner(&mut runner, FinalizationStops::new(Some(Stop::budget()))).await;
        (runner, stops)
    });
    tokio::time::timeout(Duration::from_secs(2), started)
        .await
        .unwrap()
        .unwrap();
    if interrupted {
        signals.send(Ok(())).unwrap();
    }
    let wait = if interrupted {
        Duration::from_millis(3400)
    } else {
        Duration::from_millis(1750)
    };
    let Ok(result) = tokio::time::timeout(wait, &mut session).await else {
        release.send(()).unwrap();
        let _ = session.await;
        panic!("reduce waited past the deadline for held workspace cleanup I/O");
    };
    let (mut runner, stops) = result.unwrap();
    let expected_exit = i32::try_from(crate::quint_itf::number(&expected["exit"])).unwrap();
    assert_eq!(stops.primary.unwrap().exit_code, expected_exit);
    assert!(
        stops
            .secondary
            .iter()
            .any(|error| error.reason.contains("workspace cleanup did not settle"))
    );
    if interrupted {
        assert!(runner.shutdown_deadline.unwrap() < original_cutoff);
    }
    assert_eq!(expected["reading"]["tag"], "Refused");
    assert!(
        runner
            .disk_meter()
            .err()
            .unwrap()
            .reason
            .contains("workspace cleanup is unconfirmed")
    );
    assert!(
        runner
            .close()
            .await
            .unwrap_err()
            .reason
            .contains("workspace cleanup is unconfirmed")
    );
    assert!(root.path().exists());
    assert_eq!(
        crate::workspace::cleanup_marker_authorized(root.path()),
        expected["marker"] == true
    );
    release.send(()).unwrap();
    assert_late_workspace_marker(&root).await;
    root.cleanup(Duration::from_secs(2));
}

#[rstest::rstest]
#[case::marker(false, include_str!("../../../../formal/quint/traces/reduce_root_cleanup_io_droppedMarkerStep_0.itf.json"))]
#[case::claimed(true, include_str!("../../../../formal/quint/traces/reduce_root_cleanup_io_droppedClaimedStep_0.itf.json"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quint_root_cleanup_io_dropped_wait_preserves_recovery(
    #[case] claimed: bool,
    #[case] trace: &str,
) {
    let states = crate::quint_itf::states(trace);
    let expected = &states.last().unwrap()["s"];
    assert_eq!(
        expected["work"]["tag"],
        if claimed { "Claimed" } else { "Ready" }
    );
    assert_eq!(
        expected["waiter"]["tag"],
        if claimed {
            "DroppedAfterClaim"
        } else {
            "DroppedBeforeClaim"
        }
    );
    let (_project, parent, mut runner) = runner_fixture().await;
    runner.shutdown_deadline = Some(Instant::now() + Duration::from_secs(15));
    runner
        .finish_execution(Some(&Stop::budget()))
        .await
        .unwrap();
    let active = runner.root.path().to_owned();
    let run_id = active.file_name().unwrap().strip_prefix("run-").unwrap();
    let deleting = active.with_file_name(format!(".deleting-{run_id}"));
    let remaining = if claimed { &deleting } else { &active };
    let payload = "cleanup-waiter-payload";
    std::fs::write(active.join(payload), b"preserved").unwrap();
    let root_owner = Arc::clone(&runner.root);
    let (entered, started) = tokio::sync::oneshot::channel();
    let (release, gate) = std::sync::mpsc::channel();
    let fault = if claimed {
        "coordinator.unlock"
    } else {
        "ready.reserved.activate"
    };
    runner.root_cleanup_fault = Some((
        fault,
        Box::new(move || {
            entered.send(()).unwrap();
            gate.recv_timeout(Duration::from_secs(5))
                .map_err(std::io::Error::other)
        }),
    ));

    let mut cleanup = Box::pin(runner.close());
    tokio::select! {
        result = &mut cleanup => panic!("root cleanup finished before the held operation: {result:?}"),
        reached = tokio::time::timeout(Duration::from_secs(2), started) => reached.unwrap().unwrap(),
    }
    drop(cleanup);
    assert_eq!(active.exists(), !claimed);
    assert_eq!(deleting.exists(), claimed);
    assert_eq!(
        crate::workspace::cleanup_marker_authorized(remaining),
        claimed
    );
    assert_eq!(expected["reading"]["tag"], "Refused");
    assert_eq!(
        runner.disk_meter().err().unwrap().reason,
        "workspace cleanup is unconfirmed"
    );
    assert_eq!(
        runner.close().await.unwrap_err().reason,
        "workspace cleanup is unconfirmed"
    );
    drop(runner);
    release.send(()).unwrap();

    // Keep the lease until the detached worker has finished with the root.
    tokio::time::timeout(Duration::from_secs(2), async {
        while Arc::strong_count(&root_owner) != 1 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(active.exists(), !claimed);
    assert_eq!(deleting.exists(), claimed);
    assert_eq!(
        std::fs::read(remaining.join(payload)).unwrap(),
        b"preserved"
    );
    assert_eq!(
        crate::workspace::cleanup_marker_authorized(remaining),
        expected["marker"]
    );
    // Parallel Unix tests can fork while the runner owns its lease.
    #[cfg(unix)]
    root_owner.unlock_fixture_lease();
    drop(root_owner);
    let coordinator = crate::workspace::ManagedRootCoordinator::open(
        camino::Utf8Path::from_path(parent.path()).unwrap(),
    )
    .unwrap();
    let recovered = ManagedRunRoot::reclaim_abandoned(&coordinator, std::time::SystemTime::now());
    assert_eq!(recovered.reclaimed_roots, 1, "{recovered:?}");
    assert!(!remaining.exists());
}

async fn assert_late_workspace_marker(root: &ManagedRunRoot) {
    tokio::time::timeout(Duration::from_secs(2), async {
        while !crate::workspace::cleanup_marker_authorized(root.path()) {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert!(root.path().exists());
}

#[rstest::rstest]
#[case::normal_completion(60, false, 62)]
#[case::failure_before_deadline(60, true, 2)]
#[case::at_deadline(0, true, 2)]
#[case::late_timeout(-1, true, 1)]
#[case::expired_grace(-3, true, 0)]
fn finalization_respects_the_original_absolute_deadline(
    #[case] remaining: i64,
    #[case] stopped: bool,
    #[case] expected: u64,
) {
    // Arrange
    let now = Instant::now();
    let duration = Duration::from_secs(remaining.unsigned_abs());
    let run_deadline = if remaining < 0 {
        now - duration
    } else {
        now + duration
    };
    // Act
    let deadline = finalization_deadline(run_deadline, stopped, now);
    // Assert
    assert_eq!(
        deadline.saturating_duration_since(now),
        Duration::from_secs(expected)
    );
}

proptest::proptest! {
    #[test]
    fn finalization_never_renews_expired_or_stopped_budgets(remaining in -10000i64..10000, stopped in proptest::bool::ANY) {
        // Arrange
        let now = Instant::now();
        let duration = Duration::from_millis(remaining.unsigned_abs());
        let run_deadline = if remaining < 0 { now - duration } else { now + duration };
        // Act
        let deadline = finalization_deadline(run_deadline, stopped, now);
        // Assert
        proptest::prop_assert!(deadline <= run_deadline + SHUTDOWN_GRACE);
        if stopped {
            proptest::prop_assert!(deadline <= now + SHUTDOWN_GRACE);
        } else {
            proptest::prop_assert!(deadline >= run_deadline);
        }
    }
}

#[tokio::test]
async fn stopped_search_keeps_only_its_shutdown_grace() {
    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_shutdown_cleanup_expiredStep_0.itf.json"
    ));
    let expected = &history.last().unwrap()["s"];
    // Arrange
    let (_project, _output, mut runner) = runner_fixture().await;
    let worker = runner.workspace.worker(0).unwrap().root().to_owned();
    let spool = runner.spool.as_ref().unwrap().path().to_owned();
    runner
        .finish_execution(Some(&Stop::budget()))
        .await
        .unwrap();
    assert!(runner.monitor.stop_and_join(Duration::from_secs(2)).await);
    tokio::time::pause();
    tokio::time::advance(Duration::from_secs(3)).await;

    // Act
    let result = runner.close().await;
    tokio::time::resume();

    // Assert: exhausted cleanup is reported, with its owned root retained.
    assert!(result.is_err());
    assert!(runner.root.path().exists());
    let expected_present = expected["childrenPresent"].as_bool().unwrap();
    assert_eq!(
        (worker.exists(), spool.exists()),
        (expected_present, expected_present)
    );
    assert_late_workspace_marker(&runner.root).await;
    assert_eq!(
        crate::workspace::cleanup_marker_authorized(runner.root.path()),
        expected["readyMarker"].as_bool().unwrap()
    );
    // Release the synthetic retained root after checking the failed lifecycle.
    runner.root.cleanup(Duration::from_secs(2));
}

#[tokio::test]
async fn first_interrupt_during_cleanup_is_reported_within_the_grace() {
    // Arrange: hold the real coordinator lock so close must wait and retry.
    let (_project, _output, mut runner) = runner_fixture().await;
    runner.finish_execution(None).await.unwrap();
    let lock = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(
            runner
                .root
                .path()
                .parent()
                .unwrap()
                .join(".hoimin-coordinator"),
        )
        .unwrap();
    lock.lock().unwrap();
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected second interrupt"));
    tokio::time::pause();

    // Act: send the first signal while cleanup is already retrying contention.
    let (result, ()) = tokio::join!(
        tokio::time::timeout(Duration::from_secs(3), runner.close()),
        async {
            tokio::time::sleep(Duration::from_millis(20)).await;
            signals.send(Ok(())).unwrap();
        }
    );
    tokio::time::resume();
    drop(lock);
    runner.root.cleanup(Duration::from_secs(2));

    // Assert
    assert!(
        matches!(result, Ok(Err(Stop { exit_code: 130, .. }))),
        "{result:?}"
    );
}

#[tokio::test]
async fn interrupt_observed_during_drain_is_not_consumed_twice() {
    // Arrange
    let (_project, _output, mut runner) = runner_fixture().await;
    let (signals, received) = tokio::sync::mpsc::unbounded_channel();
    runner.interrupts =
        crate::interrupt::spawn_test_monitor(received, |_| panic!("unexpected second interrupt"));
    signals.send(Ok(())).unwrap();
    tokio::task::yield_now().await;

    // Act
    let stopped = runner.finish_execution(None).await;
    let cleanup = runner.close().await;

    // Assert: the first phase reports cancellation; cleanup remains safe to call.
    assert!(
        matches!(stopped, Err(Stop { exit_code: 130, .. })),
        "{stopped:?}"
    );
    assert!(cleanup.is_ok(), "{cleanup:?}");
    assert!(!runner.root.path().exists());
}
