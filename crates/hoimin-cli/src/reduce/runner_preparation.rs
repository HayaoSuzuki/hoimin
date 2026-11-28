//! Blocking preparation retains its managed root until the runner accepts it.
#[cfg(test)]
use super::AfterPreflight;
use super::{SHUTDOWN_GRACE, Stop, finalization_deadline};
use crate::process::ProcessHandler;
use crate::workspace::{
    CopyOptions, ManagedChild, ManagedRootCoordinator, ManagedRunRoot, OwnerKind, WorkspaceHandler,
};
use camino::Utf8PathBuf;
use hoimin_core::{
    BudgetLedger, EffectId, Preflight, RunBudgets, RunConfig, reserve_workspace_copy,
};
use std::{path::PathBuf, sync::Arc};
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
    deadline: Instant,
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
            let cutoff = finalization_deadline(self.deadline, true, Instant::now());
            let _ = root.mark_cleanup_ready();
            let remaining = cutoff.saturating_duration_since(Instant::now());
            if !remaining.is_zero() {
                root.cleanup(remaining);
            }
        }
    }
}

fn check(deadline: Instant) -> Result<(), Stop> {
    if Instant::now() >= deadline {
        Err(Stop::budget())
    } else {
        Ok(())
    }
}

pub(super) async fn prepare(
    config: RunConfig,
    temporary_parent: PathBuf,
    deadline: Instant,
    #[cfg(test)] after_preflight: Option<AfterPreflight>,
) -> Result<Prepared, Stop> {
    check(deadline)?;
    let mut task = tokio::task::spawn_blocking(move || {
        prepare_blocking(
            &config,
            temporary_parent,
            deadline,
            #[cfg(test)]
            after_preflight,
        )
    });
    let ready = tokio::select! {
        biased;
        () = tokio::time::sleep_until(deadline) => None,
        result = &mut task => Some(result),
    };
    let cutoff = deadline.checked_add(SHUTDOWN_GRACE).unwrap_or(deadline);
    let late = match ready {
        Some(result) if check(deadline).is_ok() => return result.map_err(Stop::infrastructure)?,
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
    Err(Stop::budget())
}

fn prepare_blocking(
    config: &RunConfig,
    temporary_parent: PathBuf,
    deadline: Instant,
    #[cfg(test)] after_preflight: Option<AfterPreflight>,
) -> Result<Prepared, Stop> {
    check(deadline)?;
    let parent = Utf8PathBuf::from_path_buf(temporary_parent)
        .map_err(|_| Stop::infrastructure("temporary path is not UTF-8"))?;
    let coordinator = ManagedRootCoordinator::open(&parent).map_err(Stop::infrastructure)?;
    check(deadline)?;
    let rollback = SetupRollback {
        root: Some(Arc::new(
            ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution)
                .map_err(Stop::infrastructure)?,
        )),
        deadline,
    };
    let root = rollback.root();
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
    check(deadline)?;
    let completed = workspace
        .handle_preflight(Preflight { id: EffectId(1) })
        .map_err(|e| Stop::infrastructure(format!("{e:?}")))?;
    #[cfg(test)]
    if let Some(after_preflight) = after_preflight {
        after_preflight(root);
    }
    check(deadline)?;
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
    check(deadline)?;
    let backend = crate::shell::resource_backend(config).map_err(Stop::infrastructure)?;
    check(deadline)?;
    let spool = root
        .create_child("reduce-output-")
        .map_err(Stop::infrastructure)?;
    let process = ProcessHandler::new(backend, spool.path().to_owned());
    let manifest = workspace.worker(0).expect("created worker").manifest();
    let mut snapshot = blake3::Hasher::new();
    for entry in manifest.entries() {
        check(deadline)?;
        let name = entry.path.as_str().as_bytes();
        snapshot.update(&(name.len() as u64).to_le_bytes());
        snapshot.update(name);
        snapshot.update(&entry.size.to_le_bytes());
        snapshot.update(entry.blake3.as_bytes());
    }
    for directory in manifest.directories() {
        check(deadline)?;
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
