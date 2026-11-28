//! Blocking preparation retains its managed root until the runner accepts it.
#[cfg(test)]
use super::AfterPreflight;
use super::{SHUTDOWN_GRACE, Stop, finalization_deadline};
use crate::interrupt::InterruptMonitor;
use crate::process::ProcessHandler;
use crate::workspace::{
    CopyOptions, ManagedChild, ManagedRootCoordinator, ManagedRunRoot, OwnerKind, WorkspaceHandler,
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

pub(super) struct SetupRollback {
    root: Option<Arc<ManagedRunRoot>>,
    timing: Arc<PreparationTiming>,
}

impl SetupRollback {
    pub(super) fn root(&self) -> &Arc<ManagedRunRoot> {
        self.root.as_ref().expect("preparation owns the root")
    }

    pub(super) fn transfer(mut self) -> Arc<ManagedRunRoot> {
        self.root.take().expect("preparation owns the root")
    }
}

impl Drop for SetupRollback {
    fn drop(&mut self) {
        if let Some(root) = &self.root {
            let cutoff = self.timing.rollback_cutoff();
            let _ = root.mark_cleanup_ready();
            let remaining = cutoff.saturating_duration_since(Instant::now());
            if !remaining.is_zero() {
                root.cleanup(remaining);
            }
        }
    }
}

struct ObservedStop {
    stop: Stop,
    cutoff: Instant,
}

struct PreparationTiming {
    deadline: Instant,
    stopped: OnceLock<ObservedStop>,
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
}

pub(super) async fn prepare(
    config: RunConfig,
    temporary_parent: PathBuf,
    deadline: Instant,
    interrupts: &mut InterruptMonitor,
    #[cfg(test)] after_preflight: Option<AfterPreflight>,
) -> Result<Prepared, Stop> {
    let timing = Arc::new(PreparationTiming {
        deadline,
        stopped: OnceLock::new(),
    });
    timing.check()?;
    let worker_timing = Arc::clone(&timing);
    let mut task = tokio::task::spawn_blocking(move || {
        prepare_blocking(
            &config,
            temporary_parent,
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
        Some(result) if timing.check().is_ok() => return result.map_err(Stop::infrastructure)?,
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
    Err(stopped.stop.clone())
}

fn prepare_blocking(
    config: &RunConfig,
    temporary_parent: PathBuf,
    timing: Arc<PreparationTiming>,
    #[cfg(test)] after_preflight: Option<AfterPreflight>,
) -> Result<Prepared, Stop> {
    timing.check()?;
    let parent = Utf8PathBuf::from_path_buf(temporary_parent)
        .map_err(|_| Stop::infrastructure("temporary path is not UTF-8"))?;
    let coordinator = ManagedRootCoordinator::open(&parent).map_err(Stop::infrastructure)?;
    timing.check()?;
    let rollback = SetupRollback {
        root: Some(Arc::new(
            ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution)
                .map_err(Stop::infrastructure)?,
        )),
        timing,
    };
    let root = rollback.root();
    let timing = &rollback.timing;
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
    .with_max_owned_bytes(config.limits.max_workspace_size.get());
    timing.check()?;
    let completed = workspace
        .handle_preflight(Preflight { id: EffectId(1) })
        .map_err(|e| Stop::infrastructure(format!("{e:?}")))?;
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
        .map_err(|e| Stop::infrastructure(format!("{e:?}")))?;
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
