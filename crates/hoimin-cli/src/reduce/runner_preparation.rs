//! Blocking preparation retains its managed root until the runner accepts it.
use super::super::artifacts::Artifacts;
#[cfg(test)]
use super::PreparationHook;
use super::{SHUTDOWN_GRACE, Stop, disk_policy, finalization_deadline};
use crate::interrupt::InterruptMonitor;
use crate::process::ProcessHandler;
use crate::workspace::{
    CleanupDisposition, CopyOptions, DiskMeter, DiskMonitor, DiskWriteBudget, ManagedChild,
    ManagedRootCoordinator, ManagedRunRoot, OwnerKind, RunRootMarkerBudget, SystemAvailableSpace,
    WorkspaceError, WorkspaceHandler, WorkspaceManifest,
};
use camino::{Utf8Path, Utf8PathBuf};
use hoimin_core::{
    BudgetLedger, EffectId, Preflight, RunBudgets, RunConfig, reserve_workspace_copy,
};
use std::{
    path::PathBuf,
    sync::{Arc, Mutex, OnceLock, mpsc},
};
use tokio::{
    runtime::Handle,
    sync::oneshot,
    task::{JoinError, JoinHandle},
    time::Instant,
};

pub(super) struct Prepared {
    pub(super) workspace: WorkspaceHandler,
    pub(super) process: ProcessHandler,
    pub(super) spool: ManagedChild,
    pub(super) snapshot_hash: String,
    // The monitor stays idle until the runner requests a sample.
    pub(super) monitor: DiskMonitor,
    // Release the workspace, spool and idle monitor before authorizing janitor cleanup.
    pub(super) rollback: SetupRollback,
}

#[derive(Clone, Debug)]
pub(in crate::reduce) enum SetupReportRoots {
    Absent,
    Retained(Arc<ManagedRunRoot>),
    Unknown,
}

#[derive(Debug)]
pub(in crate::reduce) struct SetupFailure {
    pub(in crate::reduce) stop: Stop,
    pub(in crate::reduce) roots: SetupReportRoots,
    pub(in crate::reduce) cutoff: Instant,
    pub(in crate::reduce) interrupt_seen: bool,
}

impl SetupFailure {
    pub(super) fn without_root(stop: Stop, deadline: Instant) -> Self {
        Self {
            stop,
            roots: SetupReportRoots::Absent,
            cutoff: finalization_deadline(deadline, true, Instant::now()),
            interrupt_seen: false,
        }
    }
}

enum PreparingRoot {
    Absent,
    Creating,
    Published(Arc<ManagedRunRoot>),
    Transferred,
}

pub(super) struct SetupRollback {
    root: PreparingRoot,
    timing: Arc<PreparationTiming>,
}

impl SetupRollback {
    fn publish_root(
        &mut self,
        coordinator: &ManagedRootCoordinator,
        marker_budget: RunRootMarkerBudget,
    ) -> Result<(), Stop> {
        self.timing.check()?;
        self.root = PreparingRoot::Creating;
        let root = match ManagedRunRoot::create_with_marker_budget(
            coordinator,
            OwnerKind::PublicExecution,
            Some(marker_budget),
        ) {
            Ok(root) => root,
            Err(
                error @ (WorkspaceError::OwnedWorkspaceLimit { .. }
                | WorkspaceError::CopyFilesystemReserve { .. }),
            ) => {
                // Construction returns the capacity error unchanged only after rollback succeeds.
                self.root = PreparingRoot::Absent;
                return Err(Stop::workspace_write(error));
            }
            Err(error) => return Err(Stop::infrastructure(error)),
        };
        self.root = PreparingRoot::Published(Arc::new(root));
        Ok(())
    }

    fn root(&self) -> &Arc<ManagedRunRoot> {
        let PreparingRoot::Published(root) = &self.root else {
            unreachable!("preparation owns the root")
        };
        root
    }

    pub(super) fn transfer(mut self) -> Arc<ManagedRunRoot> {
        let PreparingRoot::Published(root) =
            std::mem::replace(&mut self.root, PreparingRoot::Transferred)
        else {
            unreachable!("preparation owns the root")
        };
        root
    }
}

impl Drop for SetupRollback {
    fn drop(&mut self) {
        let roots = match &self.root {
            PreparingRoot::Absent => SetupReportRoots::Absent,
            PreparingRoot::Creating | PreparingRoot::Transferred => return,
            PreparingRoot::Published(root) => {
                let cutoff = self.timing.rollback_cutoff();
                let _ = root.mark_cleanup_ready();
                let remaining = cutoff.saturating_duration_since(Instant::now());
                if !remaining.is_zero()
                    && root.cleanup(remaining).disposition == CleanupDisposition::Clean
                {
                    SetupReportRoots::Absent
                } else {
                    SetupReportRoots::Retained(Arc::clone(root))
                }
            }
        };
        // The workspace and spool owners have already been dropped. This is the
        // first point where a failure reporter can account for the whole setup.
        let _ = self.timing.report_roots.set(roots);
    }
}

struct ObservedStop {
    stop: Stop,
    cutoff: Instant,
}

struct PreparationTiming {
    deadline: Instant,
    stopped: OnceLock<ObservedStop>,
    report_roots: OnceLock<SetupReportRoots>,
    cleanup_cutoff: OnceLock<Instant>,
}

struct PreparationReceipt {
    owner: Arc<Mutex<Option<Prepared>>>,
    release: mpsc::Sender<()>,
    settled: oneshot::Receiver<()>,
}

impl PreparationReceipt {
    fn new(owner: Prepared) -> Result<Self, Stop> {
        let deadline = owner.rollback.timing.deadline;
        let owner = Arc::new(Mutex::new(Some(owner)));
        let worker_owner = Arc::clone(&owner);
        let (release, released) = mpsc::channel();
        let (finished, settled) = oneshot::channel();
        let runtime = Handle::current();
        // This worker keeps the owner through receipt abandonment and runtime shutdown.
        // Start it on the blocking preparation thread, where a spawn failure can roll back.
        std::thread::Builder::new()
            .name("hoimin-reduce-setup-rollback".to_owned())
            .spawn(move || {
                let _entered = runtime.enter();
                while let Err(mpsc::RecvTimeoutError::Timeout) =
                    released.recv_timeout(deadline.saturating_duration_since(Instant::now()))
                {
                    if Instant::now() >= deadline {
                        break;
                    }
                }
                let owner = worker_owner
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take();
                drop(owner);
                let _ = finished.send(());
            })
            .map_err(Stop::infrastructure)?;
        Ok(Self {
            owner,
            release,
            settled,
        })
    }

    fn claim(&self) -> Option<Prepared> {
        let mut owner = self
            .owner
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        owner.as_ref()?.rollback.timing.check().ok()?;
        owner.take()
    }

    fn discard(self) -> oneshot::Receiver<()> {
        drop(self.release);
        self.settled
    }
}

struct PreparationWait<'a> {
    completion: Option<JoinHandle<Result<PreparationReceipt, Stop>>>,
    timing: &'a PreparationTiming,
}

impl PreparationWait<'_> {
    async fn receive(&mut self) -> Result<Result<PreparationReceipt, Stop>, JoinError> {
        let result = self
            .completion
            .as_mut()
            .expect("preparation result already received")
            .await;
        self.completion = None;
        result
    }
}

impl Drop for PreparationWait<'_> {
    fn drop(&mut self) {
        let Some(completion) = self.completion.take() else {
            return;
        };
        self.timing.stop_at(Instant::now(), Stop::interrupt(Ok(())));
        completion.abort();
        // A completed receipt releases its blocking rollback worker when dropped.
        drop(completion);
    }
}

impl PreparationTiming {
    fn check(&self) -> Result<(), Stop> {
        if let Some(stopped) = self.stopped.get() {
            Err(stopped.stop.clone())
        } else if Instant::now() >= self.deadline {
            Err(Stop::budget())
        } else {
            Ok(())
        }
    }

    fn stop_at(&self, observed: Instant, signal: Stop) -> &ObservedStop {
        self.stopped.get_or_init(|| {
            let (at, stop) = if observed < self.deadline {
                (observed, signal)
            } else {
                (self.deadline, Stop::budget())
            };
            ObservedStop {
                stop,
                cutoff: at.checked_add(SHUTDOWN_GRACE).unwrap_or(at),
            }
        })
    }

    fn rollback_cutoff(&self) -> Instant {
        let cutoff = *self
            .cleanup_cutoff
            .get_or_init(|| finalization_deadline(self.deadline, true, Instant::now()));
        self.stopped
            .get()
            .map_or(cutoff, |stopped| cutoff.min(stopped.cutoff))
    }

    fn failure(&self, stop: Stop) -> SetupFailure {
        let roots = self
            .report_roots
            .get()
            .cloned()
            .unwrap_or(SetupReportRoots::Unknown);
        SetupFailure {
            stop,
            roots,
            cutoff: self.rollback_cutoff(),
            interrupt_seen: false,
        }
    }
}

#[cfg(test)]
#[tokio::test(start_paused = true)]
async fn setup_report_reuses_the_preparation_rollback_cutoff() {
    let start = Instant::now();
    let timing = PreparationTiming {
        deadline: start + 2 * SHUTDOWN_GRACE,
        stopped: OnceLock::new(),
        report_roots: OnceLock::new(),
        cleanup_cutoff: OnceLock::new(),
    };
    let cutoff = timing.rollback_cutoff();
    tokio::time::advance(SHUTDOWN_GRACE / 2).await;
    assert_eq!(
        timing.failure(Stop::infrastructure("rollback")).cutoff,
        cutoff
    );
    let stopped = timing.stop_at(Instant::now(), Stop::interrupt(Ok(())));
    assert!(stopped.cutoff > cutoff);
    assert_eq!(timing.failure(stopped.stop.clone()).cutoff, cutoff);
}

pub(super) async fn prepare(
    config: RunConfig,
    temporary_parent: PathBuf,
    artifacts: Artifacts,
    output: Utf8PathBuf,
    deadline: Instant,
    interrupts: &mut InterruptMonitor,
    #[cfg(test)] hook: Option<PreparationHook>,
) -> Result<Prepared, SetupFailure> {
    let timing = Arc::new(PreparationTiming {
        deadline,
        stopped: OnceLock::new(),
        report_roots: OnceLock::new(),
        cleanup_cutoff: OnceLock::new(),
    });
    timing
        .check()
        .map_err(|stop| SetupFailure::without_root(stop, deadline))?;
    let worker_timing = Arc::clone(&timing);
    let completion = tokio::task::spawn_blocking(move || {
        prepare_blocking(
            &config,
            temporary_parent,
            &artifacts,
            &output,
            worker_timing,
            #[cfg(test)]
            hook,
        )
        .and_then(PreparationReceipt::new)
    });
    let mut task = PreparationWait {
        completion: Some(completion),
        timing: &timing,
    };
    let mut interrupt_seen = false;
    let ready = tokio::select! {
        biased;
        () = tokio::time::sleep_until(deadline) => None,
        signal = interrupts.first() => {
            interrupt_seen = true;
            timing.stop_at(Instant::now(), Stop::interrupt(signal));
            None
        }
        result = task.receive() => Some(result),
    };
    let ready = match ready {
        Some(Ok(Ok(receipt))) => {
            if let Some(owner) = receipt.claim() {
                return Ok(owner);
            }
            Some(Ok(Ok(receipt)))
        }
        Some(Ok(Err(stop))) if timing.check().is_ok() => return Err(timing.failure(stop)),
        Some(Err(error)) if timing.check().is_ok() => {
            return Err(timing.failure(Stop::infrastructure(error)));
        }
        late => late,
    };
    let stopped = timing.stop_at(deadline, Stop::budget());
    let cutoff = timing.rollback_cutoff();
    let late = match ready {
        Some(result) => Some(result),
        None => tokio::time::timeout_at(cutoff, task.receive()).await.ok(),
    };
    drop(task);
    if let Some(Ok(Ok(receipt))) = late {
        let _ = tokio::time::timeout_at(cutoff, receipt.discard()).await;
    }
    Err(SetupFailure {
        interrupt_seen,
        ..timing.failure(stopped.stop.clone())
    })
}

fn prepare_blocking(
    config: &RunConfig,
    temporary_parent: PathBuf,
    artifacts: &Artifacts,
    output: &Utf8Path,
    timing: Arc<PreparationTiming>,
    #[cfg(test)] hook: Option<PreparationHook>,
) -> Result<Prepared, Stop> {
    let mut rollback = SetupRollback {
        root: PreparingRoot::Absent,
        timing,
    };
    let timing = &rollback.timing;
    timing.check()?;
    let parent = Utf8PathBuf::from_path_buf(temporary_parent)
        .map_err(|_| Stop::infrastructure("temporary path is not UTF-8"))?;
    let preparation_output = artifacts
        .capability(output.to_owned())
        .map_err(Stop::infrastructure)?;
    let coordinator = ManagedRootCoordinator::open(&parent).map_err(Stop::infrastructure)?;
    timing.check()?;
    let marker_budget =
        RunRootMarkerBudget::measure(&preparation_output, disk_policy(&config.limits))
            .map_err(Stop::infrastructure)?;
    rollback.publish_root(&coordinator, marker_budget)?;
    let root = rollback.root();
    let timing = &rollback.timing;
    let meter = DiskMeter::new(
        vec![
            root.disk_capability().map_err(Stop::infrastructure)?,
            preparation_output,
        ],
        SystemAvailableSpace,
    );
    let disk_budget = Arc::new(DiskWriteBudget::new(
        disk_policy(&config.limits),
        None,
        meter,
    ));
    #[cfg(test)]
    let (after_preflight, before_monitor) = match hook {
        Some(PreparationHook::AfterPreflight(hook)) => (Some(hook), None),
        Some(PreparationHook::BeforeMonitor(hook)) => (None, Some(hook)),
        None => (None, None),
    };
    let workspace = prepare_workspace(
        config,
        root,
        timing,
        disk_budget,
        #[cfg(test)]
        after_preflight,
    )?;
    timing.check()?;
    let backend = crate::shell::resource_backend(config).map_err(Stop::infrastructure)?;
    timing.check()?;
    let spool = root
        .create_child("reduce-output-")
        .map_err(Stop::infrastructure)?;
    let process = ProcessHandler::new(backend, spool.path().to_owned());
    let snapshot_hash = snapshot_hash(
        workspace.worker(0).expect("created worker").manifest(),
        timing,
    )?;
    let monitor = match timing.check().and_then(|()| {
        start_monitor(
            config,
            artifacts,
            output,
            root,
            timing,
            #[cfg(test)]
            before_monitor,
        )
    }) {
        Ok(monitor) => monitor,
        Err(error) => {
            // Backend close and rollback can both block. They stay with the preparation owner.
            let _ = process.close();
            return Err(error);
        }
    };
    Ok(Prepared {
        workspace,
        process,
        spool,
        snapshot_hash,
        monitor,
        rollback,
    })
}

fn prepare_workspace(
    config: &RunConfig,
    root: &Arc<ManagedRunRoot>,
    timing: &PreparationTiming,
    disk_budget: Arc<DiskWriteBudget>,
    #[cfg(test)] after_preflight: Option<super::AfterPreflight>,
) -> Result<WorkspaceHandler, Stop> {
    let mut workspace = WorkspaceHandler::new(
        config.selection.root.clone(),
        config.selection.sources.clone(),
        1,
        CopyOptions {
            includes: config.selection.includes.clone(),
            excludes: config.selection.excludes.clone(),
            literal_exclusions: Vec::new(),
        },
    )
    .with_import_roots(config.import_roots.clone())
    .with_managed_root(Arc::clone(root))
    .with_max_copy_bytes(config.limits.max_copy_size.get())
    .with_copy_disk_budget(disk_budget);
    timing.check()?;
    let completed = workspace
        .handle_preflight(Preflight { id: EffectId(1) })
        .map_err(|error| Stop::workspace_effect(&error))?;
    #[cfg(test)]
    if let Some(after_preflight) = after_preflight {
        after_preflight(root);
    }
    timing.check()?;
    let mut ledger = BudgetLedger::new(RunBudgets {
        memory: config.limits.max_memory.get(),
        copy: config.limits.max_copy_size.get(),
        processes: config.limits.max_processes.get() as u64,
    });
    let grant = reserve_workspace_copy(&mut ledger, &completed).map_err(Stop::infrastructure)?;
    workspace
        .handle_create_worker(
            grant
                .create_worker(EffectId(2), 0)
                .map_err(Stop::infrastructure)?,
        )
        .map_err(|error| Stop::workspace_effect(&error))?;
    Ok(workspace)
}

fn snapshot_hash(manifest: &WorkspaceManifest, timing: &PreparationTiming) -> Result<String, Stop> {
    let mut snapshot = blake3::Hasher::new();
    for entry in manifest.entries() {
        timing.check()?;
        let name = entry.path.as_str().as_bytes();
        snapshot.update(&(name.len() as u64).to_le_bytes());
        snapshot.update(name);
        snapshot.update(&entry.size.to_le_bytes());
        snapshot.update(entry.blake3.as_bytes());
    }
    for directory in manifest.directories() {
        timing.check()?;
        let name = directory.as_str().as_bytes();
        snapshot.update(&(name.len() as u64).to_le_bytes());
        snapshot.update(name);
    }
    Ok(snapshot.finalize().to_hex().to_string())
}

fn start_monitor(
    config: &RunConfig,
    artifacts: &Artifacts,
    output: &Utf8Path,
    root: &Arc<ManagedRunRoot>,
    timing: &PreparationTiming,
    #[cfg(test)] before_monitor: Option<super::BeforeMonitor>,
) -> Result<DiskMonitor, Stop> {
    let meter = DiskMeter::new(
        vec![
            root.disk_capability().map_err(Stop::infrastructure)?,
            artifacts
                .capability(output.to_owned())
                .map_err(Stop::infrastructure)?,
        ],
        SystemAvailableSpace,
    );
    timing.check()?;
    #[cfg(test)]
    if let Some(hook) = before_monitor {
        hook(root).map_err(Stop::infrastructure)?;
    }
    DiskMonitor::start_unmeasured_with_meter(
        meter,
        disk_policy(&config.limits),
        vec![Arc::clone(root)],
        hoimin_core::DISK_SAMPLE_INTERVAL,
    )
    .map_err(Stop::infrastructure)
}

#[cfg(test)]
#[test]
fn quint_reduce_preflight_io_remains_an_infrastructure_failure() {
    let history = crate::quint_itf::states(include_str!(
        "../../../../formal/quint/traces/reduce_preflight_failure_ioStep_0.itf.json"
    ));
    let expected = &history.last().unwrap()["s"];
    let error = hoimin_core::EffectFailed {
        id: EffectId(1),
        failure: hoimin_core::EffectFailure::Io {
            code: "workspace.io".into(),
            operation: "read workspace".into(),
            path: None,
            message: "injected I/O error".into(),
        },
    };

    let stop = Stop::workspace_effect(&error);

    assert_eq!(expected["failure"]["tag"], "WorkspaceIo");
    assert_eq!(
        stop.exit_code,
        i32::try_from(crate::quint_itf::number(&expected["exit"])).unwrap()
    );
    assert!(stop.reason.contains("injected I/O error"));
}

#[cfg(test)]
#[rstest::rstest]
#[case::owned(1, Some(65), hoimin_core::WORKSPACE_SIZE_EXCEEDED)]
#[case::reserve(u64::MAX, None, hoimin_core::FILESYSTEM_RESERVE_REACHED)]
#[tokio::test]
async fn insufficient_root_marker_capacity_stops_before_creating_the_lease(
    #[case] reserve: u64,
    #[case] limit: Option<u64>,
    #[case] reason: &str,
) {
    use super::tests::runner_input_with_disk_limits;

    let (_project, parent, input) =
        runner_input_with_disk_limits(vec!["unused-test-command".into()], reserve, limit).await;
    let artifacts = Artifacts::create(&input.output).unwrap();
    let output = Utf8PathBuf::from_path_buf(input.output).unwrap();
    let timing = Arc::new(PreparationTiming {
        deadline: Instant::now() + std::time::Duration::from_secs(30),
        stopped: OnceLock::new(),
        report_roots: OnceLock::new(),
        cleanup_cutoff: OnceLock::new(),
    });
    let fault = crate::io_faults::arm("lease.create");

    let error = prepare_blocking(
        &input.config,
        parent.path().to_owned(),
        &artifacts,
        &output,
        Arc::clone(&timing),
        None,
    )
    .err()
    .unwrap();

    assert!(
        !fault.triggered(),
        "created lease before checking disk capacity"
    );
    assert_eq!(error.exit_code, 4);
    assert!(error.reason.contains(reason), "{}", error.reason);
    assert!(matches!(
        timing.failure(error).roots,
        SetupReportRoots::Absent
    ));
    let namespace = parent.path().join("hoimin-workspaces-v2");
    assert!(
        std::fs::read_dir(namespace)
            .unwrap()
            .all(|entry| { entry.unwrap().file_type().unwrap().is_file() })
    );
}
