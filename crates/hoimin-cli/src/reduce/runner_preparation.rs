//! Blocking preparation retains its managed root until the runner accepts it.
#[cfg(test)]
use super::AfterPreflight;
use super::{SHUTDOWN_GRACE, Stop, disk_policy, finalization_deadline};
use crate::interrupt::InterruptMonitor;
use crate::process::ProcessHandler;
use crate::workspace::{
    CleanupDisposition, CopyOptions, DiskMeter, ManagedChild, ManagedRootCoordinator,
    ManagedRunRoot, OwnedCopySpace, OwnerKind, PreflightStorage, RootCapability,
    RunRootMarkerBudget, SystemAvailableSpace, WorkspaceError, WorkspaceHandler,
};
use camino::Utf8PathBuf;
use hoimin_core::{
    BudgetLedger, EffectId, Preflight, RunBudgets, RunConfig, reserve_workspace_copy,
};
use std::{
    path::PathBuf,
    sync::{Arc, OnceLock},
};
use tokio::time::Instant;

pub(super) struct Prepared {
    pub(super) workspace: WorkspaceHandler,
    pub(super) process: ProcessHandler,
    pub(super) spool: ManagedChild,
    pub(super) snapshot_hash: String,
    // Drop the workspace and spool capabilities before authorizing janitor cleanup.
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
}

impl SetupFailure {
    pub(super) fn without_root(stop: Stop) -> Self {
        Self {
            stop,
            roots: SetupReportRoots::Absent,
        }
    }
}

impl Prepared {
    pub(super) fn fail(self, stop: Stop) -> SetupFailure {
        let timing = Arc::clone(&self.rollback.timing);
        let _ = self.process.close();
        drop(self);
        timing.failure(stop)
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

    pub(super) fn root(&self) -> &Arc<ManagedRunRoot> {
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
        let cutoff = finalization_deadline(self.deadline, true, Instant::now());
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
        SetupFailure { stop, roots }
    }
}

pub(super) async fn prepare(
    config: RunConfig,
    temporary_parent: PathBuf,
    output: RootCapability,
    deadline: Instant,
    interrupts: &mut InterruptMonitor,
    #[cfg(test)] after_preflight: Option<AfterPreflight>,
) -> Result<Prepared, SetupFailure> {
    let timing = Arc::new(PreparationTiming {
        deadline,
        stopped: OnceLock::new(),
        report_roots: OnceLock::new(),
    });
    timing.check().map_err(SetupFailure::without_root)?;
    let worker_timing = Arc::clone(&timing);
    let mut task = tokio::task::spawn_blocking(move || {
        prepare_blocking(
            &config,
            temporary_parent,
            output,
            worker_timing,
            #[cfg(test)]
            after_preflight,
        )
    });
    let ready = tokio::select! {
        biased;
        () = tokio::time::sleep_until(deadline) => None,
        signal = interrupts.first() => {
            timing.stop_at(Instant::now(), Stop::interrupt(signal));
            None
        }
        result = &mut task => Some(result),
    };
    let ready = match ready {
        Some(result) if timing.check().is_ok() => {
            return result
                .map_err(Stop::infrastructure)
                .and_then(std::convert::identity)
                .map_err(|stop| timing.failure(stop));
        }
        late => late,
    };
    let stopped = timing.stop_at(deadline, Stop::budget());
    let cutoff = stopped.cutoff;
    let late = match ready {
        Some(result) => Some(result),
        None => tokio::time::timeout_at(cutoff, &mut task).await.ok(),
    };
    match late {
        Some(Ok(Ok(owner))) => {
            let disposal = tokio::task::spawn_blocking(move || drop(owner));
            let _ = tokio::time::timeout_at(cutoff, disposal).await;
        }
        // Aborting prevents queued work from starting. A running owner keeps its guard.
        None => task.abort(),
        _ => {}
    }
    Err(timing.failure(stopped.stop.clone()))
}

fn prepare_blocking(
    config: &RunConfig,
    temporary_parent: PathBuf,
    output: RootCapability,
    timing: Arc<PreparationTiming>,
    #[cfg(test)] after_preflight: Option<AfterPreflight>,
) -> Result<Prepared, Stop> {
    let mut rollback = SetupRollback {
        root: PreparingRoot::Absent,
        timing,
    };
    let timing = &rollback.timing;
    timing.check()?;
    let parent = Utf8PathBuf::from_path_buf(temporary_parent)
        .map_err(|_| Stop::infrastructure("temporary path is not UTF-8"))?;
    let coordinator = ManagedRootCoordinator::open(&parent).map_err(Stop::infrastructure)?;
    timing.check()?;
    let marker_budget = RunRootMarkerBudget::measure(&output, disk_policy(&config.limits))
        .map_err(Stop::infrastructure)?;
    rollback.publish_root(&coordinator, marker_budget)?;
    let root = rollback.root();
    let timing = &rollback.timing;
    let meter = DiskMeter::new(
        vec![
            root.disk_capability().map_err(Stop::infrastructure)?,
            output,
        ],
        SystemAvailableSpace,
    );
    let owned_limit = config.limits.max_workspace_size.get();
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
    .with_max_owned_bytes(owned_limit);
    timing.check()?;
    let completed = workspace
        .handle_preflight_with_storage(
            Preflight { id: EffectId(1) },
            PreflightStorage {
                reserve: Some(config.limits.min_free_space),
                owned_meter: Some(&meter),
            },
        )
        .map_err(|error| Stop::workspace_effect(&error))?;
    #[cfg(test)]
    if let Some(after_preflight) = after_preflight {
        after_preflight(root);
    }
    timing.check()?;
    OwnedCopySpace::measure(&meter, owned_limit, root.path())
        .and_then(|space| space.check(completed.per_worker_logical_bytes))
        .map_err(Stop::workspace_write)?;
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
    timing.check()?;
    let backend = crate::shell::resource_backend(config).map_err(Stop::infrastructure)?;
    timing.check()?;
    let spool = root
        .create_child("reduce-output-")
        .map_err(Stop::infrastructure)?;
    let process = ProcessHandler::new(backend, spool.path().to_owned());
    let manifest = workspace.worker(0).expect("created worker").manifest();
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
    Ok(Prepared {
        workspace,
        process,
        spool,
        snapshot_hash: snapshot.finalize().to_hex().to_string(),
        rollback,
    })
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
    use super::{Artifacts, tests::runner_input_with_disk_limits};

    let (_project, parent, input) =
        runner_input_with_disk_limits(vec!["unused-test-command".into()], reserve, limit).await;
    let output = Artifacts::create(&input.output)
        .unwrap()
        .capability(Utf8PathBuf::from_path_buf(input.output).unwrap())
        .unwrap();
    let timing = Arc::new(PreparationTiming {
        deadline: Instant::now() + std::time::Duration::from_secs(30),
        stopped: OnceLock::new(),
        report_roots: OnceLock::new(),
    });
    let fault = crate::io_faults::arm("lease.create");

    let error = prepare_blocking(
        &input.config,
        parent.path().to_owned(),
        output,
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
