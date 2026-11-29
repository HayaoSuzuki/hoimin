#[cfg(test)]
use std::cell::Cell;
use std::collections::{BTreeMap, BTreeSet};
use std::convert::Infallible;
use std::fs;
use std::io::Write;
use std::num::NonZeroU64;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

#[cfg(test)]
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, SyncSender, channel};
#[cfg(test)]
use std::time::Duration;

use crate::io_faults::checked_io;
use camino::{Utf8Path, Utf8PathBuf};
use hoimin_core::{CreateWorker, EffectId, PreflightCompleted, ReservationId};

use super::disk::{
    AvailableSpace, CopySpace, DiskWriteBudget, DiskWriteReservation, OwnedCopySpace,
    SystemAvailableSpace,
};
use super::manifest::{
    build_manifest, build_manifest_checked, build_manifest_with_contents, inventory_logical_bytes,
};
use super::{
    CopyOptions, DiskSnapshot, ManagedRunRoot, OwnedWorkspaceDirectory, SnapshotFile, WorkerRoot,
    WorkerWorkspace, WorkspaceDiagnostic, WorkspaceError, WorkspaceManifest,
};

#[cfg(test)]
thread_local! {
    static SNAPSHOT_WRITE_METRICS: Cell<(u64, u64)> = const { Cell::new((0, 0)) };
}

#[cfg(test)]
fn reset_snapshot_write_metrics() {
    SNAPSHOT_WRITE_METRICS.set((0, 0));
}

#[cfg(test)]
fn snapshot_write_metrics() -> (u64, u64) {
    SNAPSHOT_WRITE_METRICS.with(Cell::get)
}

#[derive(Debug)]
struct PendingOwnedWorkspace(Option<OwnedWorkspaceDirectory>);

impl PendingOwnedWorkspace {
    fn new(owner: OwnedWorkspaceDirectory) -> Self {
        Self(Some(owner))
    }

    fn path(&self) -> &std::path::Path {
        self.0.as_ref().expect("pending owner is present").path()
    }

    fn open_cleanup_handle(&self) -> Result<Option<fs::File>, WorkspaceError> {
        self.0
            .as_ref()
            .expect("pending owner is present")
            .open_cleanup_handle()
    }

    fn finish(mut self) -> OwnedWorkspaceDirectory {
        self.0.take().expect("pending owner is present")
    }
}

impl Drop for PendingOwnedWorkspace {
    fn drop(&mut self) {
        if let Some(owner) = self.0.as_ref() {
            let _ = owner.try_cleanup();
        }
    }
}

#[derive(Debug)]
struct PendingDiskSnapshot {
    reader: WorkerRoot,
    owner: PendingOwnedWorkspace,
    #[cfg(test)]
    root: Utf8PathBuf,
    files: BTreeMap<Utf8PathBuf, SnapshotFile>,
}

impl PendingDiskSnapshot {
    fn finish(self) -> DiskSnapshot {
        DiskSnapshot {
            reader: self.reader,
            _owner: self.owner.finish(),
            #[cfg(test)]
            root: self.root,
            files: self.files,
        }
    }
}

#[derive(Clone, Debug)]
pub struct WorkspacePlan {
    preflight_id: EffectId,
    original_root: Utf8PathBuf,
    options: CopyOptions,
    requested_workers: u32,
    aggregate_bytes: u64,
    manifest: WorkspaceManifest,
    snapshot: Arc<DiskSnapshot>,
    diagnostics: Vec<WorkspaceDiagnostic>,
    allowance: Arc<CopyAllowance>,
    state: Arc<Mutex<PlanState>>,
    managed_root: Option<Arc<ManagedRunRoot>>,
    copy_reserve: Option<NonZeroU64>,
    disk_budget: Option<Arc<DiskWriteBudget>>,
    #[cfg(test)]
    materialization_metrics: Arc<MaterializationIoMetrics>,
    #[cfg(test)]
    initial_grant_hook: Option<Arc<InitialGrantHook>>,
    #[cfg(test)]
    materialization_pause: Option<MaterializationPause>,
}

/// An owned check of original files. Its manifest shares only immutable metadata.
pub(crate) struct OriginalsCheck {
    original_root: Utf8PathBuf,
    options: CopyOptions,
    manifest: WorkspaceManifest,
    #[cfg(test)]
    metrics: Arc<MaterializationIoMetrics>,
}

impl OriginalsCheck {
    pub(crate) fn verify(
        &self,
        check: impl Fn() -> Result<(), WorkspaceError>,
    ) -> Result<(), WorkspaceError> {
        let (current, _) = build_manifest_checked(&self.original_root, &self.options, check)?;
        #[cfg(test)]
        self.metrics
            .record_original_manifest(current.logical_bytes());
        if self.manifest.content_matches(&current) {
            Ok(())
        } else {
            Err(WorkspaceError::OriginalChanged {
                path: self
                    .manifest
                    .first_content_difference(&current)
                    .unwrap_or_default(),
            })
        }
    }
}

#[cfg(test)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
struct MaterializationIoSnapshot {
    original_manifest_builds: u64,
    original_bytes: u64,
    original_hash_bytes: u64,
    snapshot_bytes: u64,
    snapshot_hash_bytes: u64,
}

#[cfg(test)]
#[derive(Debug, Default)]
struct MaterializationIoMetrics {
    original_manifest_builds: AtomicU64,
    original_bytes: AtomicU64,
    original_hash_bytes: AtomicU64,
    snapshot_bytes: AtomicU64,
    snapshot_hash_bytes: AtomicU64,
}

#[cfg(test)]
impl MaterializationIoMetrics {
    fn record_original_manifest(&self, bytes: u64) {
        self.original_manifest_builds
            .fetch_add(1, Ordering::Relaxed);
        self.original_bytes.fetch_add(bytes, Ordering::Relaxed);
        self.original_hash_bytes.fetch_add(bytes, Ordering::Relaxed);
    }

    fn record_snapshot_read(&self, bytes: usize) {
        self.snapshot_bytes
            .fetch_add(u64::try_from(bytes).unwrap(), Ordering::Relaxed);
    }

    #[cfg(feature = "contracts")]
    fn record_snapshot_hash(&self, bytes: usize) {
        self.snapshot_hash_bytes
            .fetch_add(u64::try_from(bytes).unwrap(), Ordering::Relaxed);
    }

    fn snapshot(&self) -> MaterializationIoSnapshot {
        MaterializationIoSnapshot {
            original_manifest_builds: self.original_manifest_builds.load(Ordering::Relaxed),
            original_bytes: self.original_bytes.load(Ordering::Relaxed),
            original_hash_bytes: self.original_hash_bytes.load(Ordering::Relaxed),
            snapshot_bytes: self.snapshot_bytes.load(Ordering::Relaxed),
            snapshot_hash_bytes: self.snapshot_hash_bytes.load(Ordering::Relaxed),
        }
    }
}

#[cfg(test)]
#[derive(Debug)]
struct InitialGrantHook {
    entered: SyncSender<()>,
    release: Mutex<Receiver<()>>,
}

#[cfg(test)]
#[derive(Clone)]
pub(crate) struct MaterializationPause {
    worker: u32,
    entered: Sender<()>,
    release: Arc<Mutex<Receiver<()>>>,
}

#[cfg(test)]
pub(crate) struct MaterializationPauseController {
    entered: Receiver<()>,
    release: Option<Sender<()>>,
}

#[cfg(test)]
pub(crate) struct MaterializationRelease {
    release: Option<Sender<()>>,
}

#[cfg(test)]
impl std::fmt::Debug for MaterializationPause {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("MaterializationPause")
            .field("worker", &self.worker)
            .finish_non_exhaustive()
    }
}

#[cfg(test)]
impl MaterializationPause {
    pub(crate) fn new(worker: u32) -> (Self, MaterializationPauseController) {
        let (entered, entered_receiver) = channel();
        let (release, release_receiver) = channel();
        (
            Self {
                worker,
                entered,
                release: Arc::new(Mutex::new(release_receiver)),
            },
            MaterializationPauseController {
                entered: entered_receiver,
                release: Some(release),
            },
        )
    }

    fn pause(&self, worker: u32) {
        if self.worker != worker || self.entered.send(()).is_err() {
            return;
        }
        let release = self
            .release
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let _ = release.recv();
    }
}

#[cfg(test)]
impl MaterializationPauseController {
    pub(crate) fn wait_until_entered(&self, timeout: Duration) -> Result<(), RecvTimeoutError> {
        self.entered.recv_timeout(timeout)
    }

    pub(crate) fn release_guard(&mut self) -> MaterializationRelease {
        MaterializationRelease {
            release: Some(
                self.release
                    .take()
                    .expect("materialization release guard already created"),
            ),
        }
    }
}

#[cfg(test)]
impl Drop for MaterializationRelease {
    fn drop(&mut self) {
        if let Some(release) = self.release.take() {
            let _ = release.send(());
        }
    }
}

#[derive(Debug)]
pub(crate) enum ValidatedPreflightError<E> {
    Workspace(WorkspaceError),
    Validation(E),
}

impl<E> From<WorkspaceError> for ValidatedPreflightError<E> {
    fn from(error: WorkspaceError) -> Self {
        Self::Workspace(error)
    }
}

#[derive(Debug, Default)]
pub struct PlanState {
    // The plan owns the immutable allowance; binding survives failed materialization.
    pub(crate) reservation: Option<ReservationId>,
    pub(crate) workers: BTreeSet<u32>,
}

impl PlanState {
    fn validate_grant(
        &self,
        request: &CreateWorker,
        preflight_id: EffectId,
        requested_workers: u32,
        aggregate_bytes: u64,
    ) -> Result<(), WorkspaceError> {
        if request.preflight_id() != preflight_id {
            return Err(WorkspaceError::PreflightMismatch {
                expected: preflight_id,
                received: request.preflight_id(),
            });
        }
        if request.worker() >= requested_workers {
            return Err(WorkspaceError::WorkerOutOfRange {
                worker: request.worker(),
                requested_workers,
            });
        }
        if request.granted_allowance() != aggregate_bytes {
            return Err(WorkspaceError::AllowanceMismatch {
                expected: aggregate_bytes,
                received: request.granted_allowance(),
            });
        }
        match self.reservation {
            Some(reservation) if reservation != request.reservation_id() => {
                Err(WorkspaceError::ReservationMismatch {
                    expected: reservation,
                    received: request.reservation_id(),
                })
            }
            _ => Ok(()),
        }
    }

    fn accept_grant(
        &mut self,
        request: &CreateWorker,
        preflight_id: EffectId,
        requested_workers: u32,
        aggregate_bytes: u64,
    ) -> Result<bool, WorkspaceError> {
        self.validate_grant(request, preflight_id, requested_workers, aggregate_bytes)?;
        let newly_bound = self.reservation.is_none();
        if newly_bound {
            self.reservation = Some(request.reservation_id());
        }
        if !self.workers.insert(request.worker()) {
            return Err(WorkspaceError::WorkerAlreadyExists {
                worker: request.worker(),
            });
        }
        Ok(newly_bound)
    }
}

#[derive(Debug)]
pub struct CopyAllowance {
    granted: AtomicU64,
    charged: AtomicU64,
}

impl CopyAllowance {
    fn set_grant(&self, granted: u64) {
        self.granted.store(granted, Ordering::Release);
    }

    fn charge(&self, amount: u64) -> Result<(), WorkspaceError> {
        let granted = self.granted.load(Ordering::Acquire);
        self.charged
            .try_update(Ordering::AcqRel, Ordering::Acquire, |current| {
                current.checked_add(amount).filter(|next| *next <= granted)
            })
            .map(|_| ())
            .map_err(|observed| WorkspaceError::CopyAllowanceExceeded {
                observed: observed.saturating_add(amount),
                allowance: granted,
            })
    }

    pub fn release(&self, amount: u64) {
        let previous = self.charged.fetch_sub(amount, Ordering::AcqRel);
        debug_assert!(previous >= amount);
    }

    fn charged(&self) -> u64 {
        self.charged.load(Ordering::Acquire)
    }
}

/// Immutable admission limits; reservations remain owned by the core ledger.
#[derive(Clone, Copy, Debug, Default)]
pub(super) struct PreflightLimits {
    pub(super) copy: Option<u64>,
    pub(super) owned: Option<u64>,
}

impl PreflightLimits {
    fn check(self, logical_bytes: u64, workers: u32) -> Result<u64, WorkspaceError> {
        let aggregate = hoimin_core::check_workspace_copy(
            logical_bytes,
            workers,
            self.copy.unwrap_or(u64::MAX),
        )
        .map_err(|error| match error {
            hoimin_core::WorkspaceBudgetError::Reserve(
                hoimin_core::ReserveError::LimitReached(limit),
            ) => WorkspaceError::CopyAllowanceExceeded {
                observed: limit.requested,
                allowance: limit.available,
            },
            _ => WorkspaceError::CopySizeOverflow,
        })?;
        enforce_owned_limit(logical_bytes, u64::from(workers) + 1, self.owned)?;
        Ok(aggregate)
    }
}

fn measure_copy_space(
    reserve: NonZeroU64,
    managed_root: Option<&Arc<ManagedRunRoot>>,
    original: &Utf8Path,
) -> Result<CopySpace, WorkspaceError> {
    let root = managed_root.ok_or_else(|| {
        WorkspaceError::io(
            "measure copy capacity",
            original,
            "managed workspace required",
        )
    })?;
    let available = root
        .disk_capability()
        .and_then(|capability| SystemAvailableSpace.available(&capability))
        .map_err(|error| WorkspaceError::io("measure copy capacity", root.path(), error))?;
    Ok(CopySpace { available, reserve })
}

#[derive(Default)]
pub(super) struct PreflightStorage {
    pub(super) reserve: Option<NonZeroU64>,
    pub(super) budget: Option<Arc<DiskWriteBudget>>,
}

#[derive(Clone, Copy, Default)]
struct SnapshotSpace {
    owned: Option<OwnedCopySpace>,
    free: Option<CopySpace>,
}

impl SnapshotSpace {
    fn check(self, snapshot: u64, workers: u64) -> Result<(), WorkspaceError> {
        if let Some(owned) = self.owned {
            owned.check(snapshot.saturating_add(workers))?;
        }
        if let Some(free) = self.free {
            free.check(snapshot)?;
        }
        Ok(())
    }
}

impl WorkspacePlan {
    /// Builds a copy plan after validating the source workspace and requested capacity.
    ///
    /// # Errors
    ///
    /// Returns an error when the root cannot be materialized, the manifest cannot be built,
    /// the worker count is zero, or the aggregate copy allowance overflows.
    pub fn preflight(
        root: &Utf8Path,
        preflight_id: EffectId,
        requested_workers: u32,
        options: CopyOptions,
    ) -> Result<Self, WorkspaceError> {
        match Self::preflight_validated(root, preflight_id, requested_workers, options, |_, _| {
            Ok::<_, Infallible>(())
        }) {
            Ok(plan) => Ok(plan),
            Err(ValidatedPreflightError::Workspace(error)) => Err(error),
            Err(ValidatedPreflightError::Validation(never)) => match never {},
        }
    }

    pub(crate) fn preflight_validated<E>(
        root: &Utf8Path,
        preflight_id: EffectId,
        requested_workers: u32,
        options: CopyOptions,
        validate: impl FnOnce(&Utf8Path, &WorkspaceManifest) -> Result<(), E>,
    ) -> Result<Self, ValidatedPreflightError<E>> {
        Self::preflight_validated_in(
            root,
            preflight_id,
            requested_workers,
            options,
            None,
            PreflightLimits::default(),
            validate,
        )
    }

    pub(super) fn preflight_validated_in<E>(
        root: &Utf8Path,
        preflight_id: EffectId,
        requested_workers: u32,
        options: CopyOptions,
        managed_root: Option<Arc<ManagedRunRoot>>,
        limits: PreflightLimits,
        validate: impl FnOnce(&Utf8Path, &WorkspaceManifest) -> Result<(), E>,
    ) -> Result<Self, ValidatedPreflightError<E>> {
        Self::preflight_with_storage(
            root,
            preflight_id,
            requested_workers,
            options,
            managed_root,
            (limits, PreflightStorage::default()),
            validate,
        )
    }

    pub(super) fn preflight_with_storage<E>(
        root: &Utf8Path,
        preflight_id: EffectId,
        requested_workers: u32,
        options: CopyOptions,
        managed_root: Option<Arc<ManagedRunRoot>>,
        (limits, storage): (PreflightLimits, PreflightStorage),
        validate: impl FnOnce(&Utf8Path, &WorkspaceManifest) -> Result<(), E>,
    ) -> Result<Self, ValidatedPreflightError<E>> {
        if requested_workers == 0 {
            return Err(WorkspaceError::ZeroWorkers.into());
        }
        let canonical = fs::canonicalize(root)
            .map_err(|error| WorkspaceError::io("canonicalize root", root, error))?;
        let original_root =
            Utf8PathBuf::from_path_buf(canonical).map_err(|_| WorkspaceError::NonUtf8Path)?;
        let copy_reserve = storage
            .budget
            .as_ref()
            .map(|budget| budget.policy().min_free_bytes)
            .or(storage.reserve);
        let mut space = SnapshotSpace::default();
        if limits.copy.is_some() || limits.owned.is_some() || copy_reserve.is_some() {
            let inventory_bytes = inventory_logical_bytes(&original_root, &options)?;
            let worker_bytes = limits.check(inventory_bytes, requested_workers)?;
            if let Some(budget) = &storage.budget {
                space.owned = Some(budget.measure_owned_copy_space(&original_root)?);
            }
            if let Some(reserve) = copy_reserve {
                space.free = Some(measure_copy_space(
                    reserve,
                    managed_root.as_ref(),
                    &original_root,
                )?);
            }
            space.check(inventory_bytes, worker_bytes)?;
        }
        let (manifest, diagnostics, snapshot) = create_pending_disk_snapshot(
            &original_root,
            &options,
            requested_workers,
            limits,
            managed_root.as_ref(),
            space,
        )?;
        validate(&original_root, &manifest).map_err(ValidatedPreflightError::Validation)?;
        let (current, _) = build_manifest(&original_root, &options)?;
        if !manifest.content_matches(&current) {
            return Err(WorkspaceError::OriginalChanged {
                path: manifest
                    .first_content_difference(&current)
                    .unwrap_or_default(),
            }
            .into());
        }
        let aggregate_bytes = limits.check(manifest.logical_bytes(), requested_workers)?;
        let snapshot = Arc::new(snapshot.finish());
        Ok(Self {
            preflight_id,
            original_root,
            options,
            requested_workers,
            aggregate_bytes,
            manifest,
            snapshot,
            diagnostics,
            allowance: Arc::new(CopyAllowance {
                granted: AtomicU64::new(0),
                charged: AtomicU64::new(0),
            }),
            state: Arc::new(Mutex::new(PlanState::default())),
            managed_root,
            copy_reserve,
            disk_budget: storage.budget,
            #[cfg(test)]
            materialization_metrics: Arc::new(MaterializationIoMetrics::default()),
            #[cfg(test)]
            initial_grant_hook: None,
            #[cfg(test)]
            materialization_pause: None,
        })
    }

    #[cfg(test)]
    pub(crate) fn with_materialization_pause(
        mut self,
        pause: Option<MaterializationPause>,
    ) -> Self {
        self.materialization_pause = pause;
        self
    }

    #[must_use]
    pub fn completed(&self) -> PreflightCompleted {
        PreflightCompleted {
            id: self.preflight_id,
            per_worker_logical_bytes: self.manifest.logical_bytes(),
            requested_workers: self.requested_workers,
            aggregate_logical_bytes: self.aggregate_bytes,
            fingerprint: None,
        }
    }

    #[must_use]
    pub const fn manifest(&self) -> &WorkspaceManifest {
        &self.manifest
    }

    #[must_use]
    pub fn diagnostics(&self) -> &[WorkspaceDiagnostic] {
        &self.diagnostics
    }

    #[must_use]
    pub const fn aggregate_bytes(&self) -> u64 {
        self.aggregate_bytes
    }

    #[must_use]
    pub fn observed_copy_bytes(&self) -> u64 {
        self.allowance.charged()
    }

    #[must_use]
    pub fn materialized_workers(&self) -> usize {
        self.state
            .lock()
            .map_or_default(|state| state.workers.len())
    }

    #[cfg(test)]
    fn materialization_io_snapshot(&self) -> MaterializationIoSnapshot {
        self.materialization_metrics.snapshot()
    }

    #[must_use]
    pub fn reservation_id(&self) -> Option<ReservationId> {
        self.state.lock().ok().and_then(|state| state.reservation)
    }

    /// Confirms that the source workspace still matches this plan's manifest.
    ///
    /// # Errors
    ///
    /// Returns an error if the source cannot be scanned or its contents changed.
    pub fn verify_originals(&self) -> Result<(), WorkspaceError> {
        self.originals_check().verify(|| Ok(()))
    }

    pub(super) fn originals_check(&self) -> OriginalsCheck {
        OriginalsCheck {
            original_root: self.original_root.clone(),
            options: self.options.clone(),
            manifest: self.manifest.clone(),
            #[cfg(test)]
            metrics: Arc::clone(&self.materialization_metrics),
        }
    }

    /// Materializes a worker after validating and recording its granted copy allowance.
    ///
    /// # Errors
    ///
    /// Returns an error for an invalid grant or if worker materialization fails.
    pub fn create_worker(&self, request: &CreateWorker) -> Result<WorkerWorkspace, WorkspaceError> {
        self.accept_grant(request)?;
        match self.materialize_worker(request.worker()) {
            Ok(worker) => Ok(worker),
            Err(error) => {
                if let Ok(mut state) = self.state.lock() {
                    state.workers.remove(&request.worker());
                }
                Err(error)
            }
        }
    }

    pub(crate) fn validate_grant(&self, request: &CreateWorker) -> Result<(), WorkspaceError> {
        let state = self
            .state
            .lock()
            .map_err(|_| WorkspaceError::StatePoisoned)?;
        state.validate_grant(
            request,
            self.preflight_id,
            self.requested_workers,
            self.aggregate_bytes,
        )
    }

    fn accept_grant(&self, request: &CreateWorker) -> Result<(), WorkspaceError> {
        let mut state = self
            .state
            .lock()
            .map_err(|_| WorkspaceError::StatePoisoned)?;
        let newly_bound = state.accept_grant(
            request,
            self.preflight_id,
            self.requested_workers,
            self.aggregate_bytes,
        )?;
        #[cfg(test)]
        if newly_bound && let Some(hook) = &self.initial_grant_hook {
            hook.entered.send(()).expect("grant hook receiver");
            hook.release
                .lock()
                .expect("grant hook lock")
                .recv()
                .expect("grant hook release");
        }
        if newly_bound {
            self.allowance.set_grant(request.granted_allowance());
        }
        drop(state);
        Ok(())
    }

    fn materialize_worker(&self, worker: u32) -> Result<WorkerWorkspace, WorkspaceError> {
        let claim = self
            .disk_budget
            .as_ref()
            .zip(self.managed_root.as_ref())
            .map(|(budget, root)| budget.reserve_copy(root, self.manifest.logical_bytes()))
            .transpose()?
            .map(DiskWriteReservation::begin_write);
        let result = self.materialize_worker_with_root_opener(worker, WorkerRoot::open);
        if let Some(claim) = claim {
            // Materialization writes synchronously. A fresh scan can now see any retained bytes.
            let settled = claim.complete();
            if result.is_ok() {
                settled?;
            }
        }
        result
    }

    fn create_worker_owner(&self) -> Result<PendingOwnedWorkspace, WorkspaceError> {
        if self.disk_budget.is_none()
            && let Some(reserve) = self.copy_reserve
        {
            measure_copy_space(reserve, self.managed_root.as_ref(), &self.original_root)?
                .check(self.manifest.logical_bytes())?;
        }
        let temp = if let Some(managed) = &self.managed_root {
            OwnedWorkspaceDirectory::Managed(managed.create_child("worker-")?)
        } else {
            OwnedWorkspaceDirectory::Temporary(
                checked_io!(
                    "copy.worker.temp",
                    tempfile::Builder::new().prefix("hoimin-worker-").tempdir()
                )
                .map_err(|error| WorkspaceError::io("create worker", &self.original_root, error))?,
            )
        };
        Ok(PendingOwnedWorkspace::new(temp))
    }

    fn materialize_worker_with_root_opener(
        &self,
        worker: u32,
        open_root: impl FnOnce(Utf8PathBuf) -> Result<WorkerRoot, WorkspaceError>,
    ) -> Result<WorkerWorkspace, WorkspaceError> {
        let temp = self.create_worker_owner()?;
        // Declare the retained wrapper after its pending owner so reverse local-drop order closes
        // this handle before TempDir attempts cleanup on every materialization failure path.
        let cleanup_wrapper = temp.open_cleanup_handle()?;
        let root_path = temp.path().join("workspace");
        checked_io!("copy.worker.root", fs::create_dir(&root_path)).map_err(|error| {
            WorkspaceError::io("create worker root", &self.original_root, error)
        })?;
        let root_path =
            Utf8PathBuf::from_path_buf(root_path).map_err(|_| WorkspaceError::NonUtf8Path)?;
        let mut root = open_root(root_path.clone())?;
        #[cfg(test)]
        if let Some(pause) = &self.materialization_pause {
            pause.pause(worker);
        }
        let mut charged = 0_u64;

        let result = (|| {
            for directory in self.manifest.directories() {
                root.ensure_directory(directory)?;
            }
            for entry in self.manifest.entries() {
                let snapshot = self.snapshot.files.get(&entry.path).ok_or_else(|| {
                    WorkspaceError::WorkspaceRestore {
                        path: entry.path.clone(),
                        message: "shared snapshot is missing a manifest entry".to_owned(),
                    }
                })?;
                self.snapshot.with_file(&entry.path, entry.size, |reader| {
                    root.with_write_file(&entry.path, |output| {
                        #[cfg(feature = "contracts")]
                        let mut hasher = blake3::Hasher::new();
                        let amount = super::stream::chunks(
                            reader,
                            &entry.path,
                            "read shared snapshot",
                            |bytes| {
                                #[cfg(test)]
                                self.materialization_metrics
                                    .record_snapshot_read(bytes.len());
                                let amount = bytes.len() as u64;
                                self.allowance.charge(amount)?;
                                charged = charged
                                    .checked_add(amount)
                                    .ok_or(WorkspaceError::CopySizeOverflow)?;
                                #[cfg(feature = "contracts")]
                                {
                                    hasher.update(bytes);
                                    #[cfg(test)]
                                    self.materialization_metrics
                                        .record_snapshot_hash(bytes.len());
                                }
                                checked_io!("copy.worker.write", output.write_all(bytes)).map_err(
                                    |error| {
                                        WorkspaceError::io("copy worker file", &entry.path, error)
                                    },
                                )
                            },
                        )?;
                        #[cfg(feature = "contracts")]
                        if amount != entry.size || hasher.finalize() != entry.blake3 {
                            return Err(WorkspaceError::WorkspaceRestore {
                                path: entry.path.clone(),
                                message: "shared snapshot does not match its manifest".to_owned(),
                            });
                        }
                        #[cfg(not(feature = "contracts"))]
                        let _ = amount;
                        checked_io!(
                            "copy.worker.permissions",
                            output.set_permissions(snapshot.permissions.clone())
                        )
                        .map_err(|error| {
                            WorkspaceError::io("copy worker permissions", &entry.path, error)
                        })
                    })
                })?;
            }
            Ok(())
        })();

        if let Err(error) = result {
            self.allowance.release(charged);
            return Err(error);
        }

        root.set_write_reserve(self.copy_reserve);
        root.set_shared_write_budget(self.disk_budget.clone());
        Ok(WorkerWorkspace::from_materialized(
            temp.finish(),
            cleanup_wrapper,
            root,
            self.manifest.clone(),
            Arc::clone(&self.snapshot),
            Arc::clone(&self.allowance),
            Arc::clone(&self.state),
            worker,
            charged,
        ))
    }
}

fn enforce_owned_limit(
    logical_bytes: u64,
    owned_copies: u64,
    limit: Option<u64>,
) -> Result<(), WorkspaceError> {
    let planned = logical_bytes
        .checked_mul(owned_copies)
        .ok_or(WorkspaceError::CopySizeOverflow)?;
    if let Some(limit) = limit
        && planned >= limit
    {
        Err(WorkspaceError::OwnedWorkspaceLimit { planned, limit })
    } else {
        Ok(())
    }
}

struct SnapshotWriter<'a> {
    #[cfg(test)]
    original_root: &'a Utf8Path,
    snapshot_root: &'a Utf8Path,
    requested_workers: u32,
    limits: PreflightLimits,
    space: SnapshotSpace,
    logical_bytes: u64,
    first_entries: BTreeMap<Utf8PathBuf, super::ManifestEntry>,
    files: BTreeMap<Utf8PathBuf, SnapshotFile>,
}

impl<'a> SnapshotWriter<'a> {
    fn new(
        original_root: &'a Utf8Path,
        snapshot_root: &'a Utf8Path,
        requested_workers: u32,
        limits: PreflightLimits,
    ) -> Self {
        #[cfg(not(test))]
        let _ = original_root;
        Self {
            #[cfg(test)]
            original_root,
            snapshot_root,
            requested_workers,
            limits,
            space: SnapshotSpace::default(),
            logical_bytes: 0,
            first_entries: BTreeMap::new(),
            files: BTreeMap::new(),
        }
    }

    fn write_stream(
        &mut self,
        path: &Utf8Path,
        source: fs::File,
    ) -> Result<super::ManifestEntry, WorkspaceError> {
        let metadata = checked_io!("copy.original.metadata", source.metadata())
            .map_err(|error| WorkspaceError::io("read original metadata", path, error))?;
        let mut source = crate::finite_file::SnapshotReader::new(source)
            .map_err(|error| WorkspaceError::io("read original metadata", path, error))?;
        #[cfg(test)]
        crate::source_file::parent_opened("snapshot-budget", path);
        self.write_reader(path, &mut source, metadata.len(), metadata.permissions())
    }

    fn write_reader(
        &mut self,
        path: &Utf8Path,
        reader: &mut impl std::io::Read,
        initial_size: u64,
        permissions: fs::Permissions,
    ) -> Result<super::ManifestEntry, WorkspaceError> {
        if let Some(first) = self.first_entries.get(path) {
            let entry = super::manifest::hash_contents(path, reader, |_| Ok(()))?;
            if first != &entry {
                return Err(WorkspaceError::OriginalChanged {
                    path: path.to_owned(),
                });
            }
            self.files
                .insert(path.to_owned(), SnapshotFile::new(permissions));
            return Ok(entry);
        }
        let planned = self
            .logical_bytes
            .checked_add(initial_size)
            .ok_or(WorkspaceError::CopySizeOverflow)?;
        let worker_bytes = self.limits.check(planned, self.requested_workers)?;
        self.space.check(planned, worker_bytes)?;
        let destination = self.snapshot_root.join(path);
        if let Some(parent) = destination.parent() {
            checked_io!("copy.snapshot.parent", fs::create_dir_all(parent)).map_err(|error| {
                WorkspaceError::io("create shared snapshot directory", parent, error)
            })?;
        }
        let mut output = checked_io!(
            "copy.snapshot.open",
            fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&destination)
        )
        .map_err(|error| {
            if error.kind() == std::io::ErrorKind::AlreadyExists {
                WorkspaceError::SnapshotPathCollision {
                    path: path.to_owned(),
                }
            } else {
                WorkspaceError::io("write shared snapshot", path, error)
            }
        })?;
        let mut next_bytes = self.logical_bytes;
        let entry = super::manifest::hash_contents(path, reader, |bytes| {
            next_bytes = next_bytes
                .checked_add(bytes.len() as u64)
                .ok_or(WorkspaceError::CopySizeOverflow)?;
            let worker_bytes = self.limits.check(next_bytes, self.requested_workers)?;
            self.space.check(next_bytes, worker_bytes)?;
            checked_io!("copy.snapshot.write", output.write_all(bytes))
                .map_err(|error| WorkspaceError::io("write shared snapshot", path, error))?;
            #[cfg(test)]
            SNAPSHOT_WRITE_METRICS.with(|metrics| {
                let (writes, written_bytes) = metrics.get();
                metrics.set((writes + 1, written_bytes + bytes.len() as u64));
            });
            Ok(())
        })?;
        self.logical_bytes = next_bytes;
        self.first_entries.insert(path.to_owned(), entry.clone());
        self.files
            .insert(path.to_owned(), SnapshotFile::new(permissions));
        Ok(entry)
    }

    #[cfg(test)]
    fn write(&mut self, entry: &super::ManifestEntry, bytes: &[u8]) -> Result<(), WorkspaceError> {
        let permissions = fs::metadata(self.original_root.join(&entry.path))
            .unwrap()
            .permissions();
        self.write_reader(
            &entry.path,
            &mut std::io::Cursor::new(bytes),
            bytes.len() as u64,
            permissions,
        )
        .map(|_| ())
    }

    fn finish(self) -> (u64, BTreeMap<Utf8PathBuf, SnapshotFile>) {
        (self.logical_bytes, self.files)
    }
}

fn create_pending_disk_snapshot(
    original_root: &Utf8Path,
    options: &CopyOptions,
    requested_workers: u32,
    limits: PreflightLimits,
    managed_root: Option<&Arc<ManagedRunRoot>>,
    space: SnapshotSpace,
) -> Result<
    (
        WorkspaceManifest,
        Vec<WorkspaceDiagnostic>,
        PendingDiskSnapshot,
    ),
    WorkspaceError,
> {
    let temp = if let Some(managed) = managed_root {
        OwnedWorkspaceDirectory::Managed(managed.create_child("snapshot-")?)
    } else {
        OwnedWorkspaceDirectory::Temporary(
            checked_io!(
                "copy.snapshot.temp",
                tempfile::Builder::new()
                    .prefix("hoimin-snapshot-")
                    .tempdir()
            )
            .map_err(|error| WorkspaceError::io("create shared snapshot", original_root, error))?,
        )
    };
    let temp = PendingOwnedWorkspace::new(temp);
    let root_path = temp.path().join("workspace");
    checked_io!("copy.snapshot.root", fs::create_dir(&root_path))
        .map_err(|error| WorkspaceError::io("create shared snapshot root", original_root, error))?;
    let canonical_original = checked_io!(
        "copy.snapshot.canonical_source",
        fs::canonicalize(original_root)
    )
    .map_err(|error| WorkspaceError::io("canonicalize root", original_root, error))?;
    let canonical_root = checked_io!("copy.snapshot.canonical_root", fs::canonicalize(&root_path))
        .map_err(|error| {
            WorkspaceError::io("canonicalize shared snapshot", original_root, error)
        })?;
    if super::relative_inside(&canonical_root, &canonical_original).is_some() {
        return Err(WorkspaceError::io(
            "create shared snapshot",
            Utf8PathBuf::from_path_buf(canonical_root).map_err(|_| WorkspaceError::NonUtf8Path)?,
            "snapshot directory resolves inside original workspace",
        ));
    }
    let root =
        Utf8PathBuf::from_path_buf(canonical_root).map_err(|_| WorkspaceError::NonUtf8Path)?;
    let mut writer = SnapshotWriter::new(original_root, &root, requested_workers, limits);
    writer.space = space;

    let (manifest, diagnostics) =
        build_manifest_with_contents(original_root, options, |path, file| {
            writer.write_stream(path, file)
        })?;
    let (logical_bytes, files) = writer.finish();
    for directory in manifest.directories() {
        checked_io!(
            "copy.snapshot.directory",
            fs::create_dir_all(root.join(directory))
        )
        .map_err(|error| {
            WorkspaceError::io("create shared snapshot directory", directory, error)
        })?;
    }

    if logical_bytes != manifest.logical_bytes() {
        return Err(WorkspaceError::CopySizeOverflow);
    }

    Ok((
        manifest,
        diagnostics,
        PendingDiskSnapshot {
            reader: WorkerRoot::open(root.clone())?,
            owner: temp,
            #[cfg(test)]
            root,
            files,
        },
    ))
}

#[cfg(test)]
mod admission_tests;
#[cfg(test)]
mod capacity_oracle_tests;
#[cfg(test)]
mod finite_read_tests;
#[cfg(test)]
mod grant_publication_oracle_tests;
#[cfg(test)]
mod grant_tests;

#[cfg(test)]
mod tests {
    use std::sync::Barrier;
    use std::sync::mpsc;
    use std::thread;
    use std::time::{Duration, Instant};

    use hoimin_core::{BudgetLedger, RunBudgets, reserve_workspace_copy};

    use crate::workspace::ManifestEntry;

    use super::*;
    use crate::workspace::{ManagedRootCoordinator, OwnerKind};

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_preparation_capacity_fitsStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_preparation_capacity_growsStep_0.itf.json"))]
    fn quint_reduce_snapshot_growth_rechecks_the_owned_projection(#[case] trace: &str) {
        use crate::quint_itf::{number, states};
        use crate::workspace::{DiskMeter, RootCapability};

        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let count = |key: &str| number(&expected[key]);
        let metadata = tempfile::tempdir().unwrap();
        let artifacts = tempfile::tempdir().unwrap();
        let metadata = Utf8Path::from_path(metadata.path()).unwrap();
        let artifacts = Utf8Path::from_path(artifacts.path()).unwrap();
        fs::write(
            metadata.join("manifest"),
            vec![b'x'; usize::try_from(count("metadata")).unwrap()],
        )
        .unwrap();
        fs::write(
            artifacts.join("output"),
            vec![b'x'; usize::try_from(count("output")).unwrap()],
        )
        .unwrap();
        let budget = DiskWriteBudget::new(
            hoimin_core::DiskPolicy {
                max_owned_bytes: count("limit").try_into().unwrap(),
                min_free_bytes: NonZeroU64::MIN,
            },
            None,
            DiskMeter::new(
                vec![
                    RootCapability::open(metadata).unwrap(),
                    RootCapability::open(artifacts).unwrap(),
                ],
                SystemAvailableSpace,
            ),
        );
        let destination = tempfile::tempdir().unwrap();
        let destination = Utf8Path::from_path(destination.path()).unwrap();
        let estimate = count("estimate");
        let bytes = vec![b'x'; usize::try_from(count("logical")).unwrap()];
        let logical = Utf8Path::new("target.py");
        let permissions = fs::metadata(metadata.join("manifest"))
            .unwrap()
            .permissions();
        let mut writer = SnapshotWriter::new(metadata, destination, 1, PreflightLimits::default());
        writer.space.owned = Some(budget.measure_owned_copy_space(destination).unwrap());
        writer.space.check(estimate, estimate).unwrap();

        let copied = writer.write_reader(logical, &mut bytes.as_slice(), estimate, permissions);

        if expected["snapshot"] == true {
            copied.unwrap();
            assert_eq!(fs::read(destination.join(logical)).unwrap(), bytes);
        } else {
            assert!(matches!(
                copied,
                Err(WorkspaceError::OwnedWorkspaceLimit { .. })
            ));
            assert_eq!(fs::metadata(destination.join(logical)).unwrap().len(), 0);
        }
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_copy_reserve_admittedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_copy_reserve_snapshotBoundaryStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_copy_reserve_emptyAtReserveStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_copy_reserve_grewStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_copy_reserve_workerBoundaryStep_0.itf.json"))]
    fn quint_reduce_copy_reserve_uses_the_measurement_for_each_stage(#[case] trace: &str) {
        let states = crate::quint_itf::states(trace);
        let expected = &states.last().unwrap()["s"];
        let value = |field: &str| crate::quint_itf::number(&expected[field]);
        let reserve = NonZeroU64::new(value("reserve")).unwrap();
        let snapshot_space = CopySpace {
            reserve,
            available: value("snapshotFree"),
        };
        let worker_space = CopySpace {
            reserve,
            available: value("workerFree"),
        };
        let snapshot = tempfile::tempdir().unwrap();
        let root = Utf8Path::from_path(snapshot.path()).unwrap();
        let source = tempfile::NamedTempFile::new().unwrap();
        let permissions = source.as_file().metadata().unwrap().permissions();
        let path = Utf8Path::new("target.py");
        let estimate = value("estimate");
        let actual = vec![b'x'; usize::try_from(value("actual")).unwrap()];
        let mut writer = SnapshotWriter::new(root, root, 1, PreflightLimits::default());
        writer.space.free = Some(snapshot_space);

        let snapshot_written = snapshot_space.check(estimate).and_then(|()| {
            writer.write_reader(path, &mut actual.as_slice(), estimate, permissions)
        });
        let worker_admission = snapshot_written
            .as_ref()
            .is_ok_and(|entry| worker_space.check(entry.size).is_ok());

        assert_eq!(
            snapshot_written.is_ok(),
            expected["snapshot"].as_bool().unwrap()
        );
        assert_eq!(worker_admission, expected["worker"].as_bool().unwrap());
        let destination = root.join(path);
        if snapshot_written.is_ok() {
            assert_eq!(fs::read(destination).unwrap(), actual);
        } else if destination.exists() {
            assert_eq!(fs::metadata(destination).unwrap().len(), 0);
        }
    }

    #[test]
    fn preflight_reads_and_hashes_source_contents_twice() {
        let source = tempfile::tempdir().unwrap();
        let contents = vec![b'x'; 1024 * 1024];
        fs::write(source.path().join("target.py"), &contents).unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();
        crate::workspace::manifest::reset_source_content_metrics();

        let plan =
            WorkspacePlan::preflight(source_root, EffectId(6), 1, CopyOptions::default()).unwrap();

        assert_eq!(plan.manifest.logical_bytes(), 1024 * 1024);
        assert_eq!(
            crate::workspace::manifest::source_content_metrics(),
            crate::workspace::manifest::SourceContentMetrics {
                reads: 2,
                read_bytes: 2 * 1024 * 1024,
                hashes: 2,
                hash_bytes: 2 * 1024 * 1024,
            }
        );
    }

    #[test]
    fn inventory_counts_unique_paths_without_reading_contents() {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"12345").unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();
        let options = CopyOptions {
            includes: vec!["target.py".to_owned()],
            excludes: Vec::new(),
            literal_exclusions: Vec::new(),
        };
        crate::workspace::manifest::reset_source_content_metrics();

        assert_eq!(inventory_logical_bytes(source_root, &options).unwrap(), 5);
        assert_eq!(
            crate::workspace::manifest::source_content_metrics(),
            crate::workspace::manifest::SourceContentMetrics {
                reads: 0,
                read_bytes: 0,
                hashes: 0,
                hash_bytes: 0,
            }
        );
    }

    #[test]
    fn owned_limit_check_rejects_equality_and_overflow() {
        assert_eq!(
            enforce_owned_limit(5, 2, Some(10)),
            Err(WorkspaceError::OwnedWorkspaceLimit {
                planned: 10,
                limit: 10,
            })
        );
        assert_eq!(
            enforce_owned_limit(u64::MAX, 2, None),
            Err(WorkspaceError::CopySizeOverflow)
        );
    }

    #[test]
    fn owned_byte_limit_stops_before_snapshot_creation() {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"12345").unwrap();
        let source = Utf8Path::from_path(source.path()).unwrap();
        let parent = tempfile::tempdir().unwrap();
        let parent = Utf8Path::from_path(parent.path()).unwrap();
        let coordinator = ManagedRootCoordinator::open(parent).unwrap();
        let root =
            Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap());
        crate::workspace::manifest::reset_source_content_metrics();
        reset_snapshot_write_metrics();

        let error = WorkspacePlan::preflight_validated_in(
            source,
            EffectId(7),
            1,
            CopyOptions::default(),
            Some(Arc::clone(&root)),
            PreflightLimits {
                owned: Some(10),
                ..PreflightLimits::default()
            },
            // Admission failure must return before the caller's validation callback.
            #[cfg_attr(coverage_nightly, coverage(off))]
            |_, _| -> Result<(), Infallible> {
                panic!("validation ran after owned admission failed")
            },
        )
        .unwrap_err();

        assert!(matches!(
            error,
            ValidatedPreflightError::Workspace(WorkspaceError::OwnedWorkspaceLimit {
                planned: 10,
                limit: 10
            })
        ));
        let names = fs::read_dir(root.path())
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect::<Vec<_>>();
        assert_eq!(
            names.len(),
            2,
            "snapshot child must not be created: {names:?}"
        );
        assert_eq!(
            crate::workspace::manifest::source_content_metrics(),
            crate::workspace::manifest::SourceContentMetrics {
                reads: 0,
                read_bytes: 0,
                hashes: 0,
                hash_bytes: 0,
            }
        );
        assert_eq!(snapshot_write_metrics(), (0, 0));
    }

    #[test]
    fn source_growth_is_rechecked_before_the_first_snapshot_write() {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"1234").unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();

        assert_eq!(
            inventory_logical_bytes(source_root, &CopyOptions::default()).unwrap(),
            4
        );
        fs::write(source.path().join("target.py"), b"12345").unwrap();
        let parent = tempfile::tempdir().unwrap();
        let parent = Utf8Path::from_path(parent.path()).unwrap();
        let coordinator = ManagedRootCoordinator::open(parent).unwrap();
        let root =
            Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap());
        reset_snapshot_write_metrics();

        let error = create_pending_disk_snapshot(
            source_root,
            &CopyOptions::default(),
            1,
            PreflightLimits {
                owned: Some(10),
                ..PreflightLimits::default()
            },
            Some(&root),
            SnapshotSpace::default(),
        )
        .unwrap_err();

        assert_eq!(
            error,
            WorkspaceError::OwnedWorkspaceLimit {
                planned: 10,
                limit: 10,
            }
        );
        assert_eq!(snapshot_write_metrics(), (0, 0));
        let names = fs::read_dir(root.path())
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect::<Vec<_>>();
        assert_eq!(names.len(), 2, "partial snapshot leaked: {names:?}");
    }

    #[rstest::rstest]
    #[case::b_1234_as_slice(b"1234".as_slice(), b"12".as_slice())]
    #[case::b_12(b"12", b"1234")]
    fn added_file_crossing_the_limit_cleans_a_partial_snapshot(
        #[case] original: &[u8],
        #[case] added: &[u8],
    ) {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), original).unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();

        assert_eq!(
            inventory_logical_bytes(source_root, &CopyOptions::default()).unwrap(),
            original.len() as u64
        );
        fs::write(source.path().join("added.py"), added).unwrap();
        let parent = tempfile::tempdir().unwrap();
        let parent = Utf8Path::from_path(parent.path()).unwrap();
        let coordinator = ManagedRootCoordinator::open(parent).unwrap();
        let root =
            Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap());
        reset_snapshot_write_metrics();

        let error = create_pending_disk_snapshot(
            source_root,
            &CopyOptions::default(),
            1,
            PreflightLimits {
                owned: Some(10),
                ..PreflightLimits::default()
            },
            Some(&root),
            SnapshotSpace::default(),
        )
        .unwrap_err();

        assert_eq!(
            error,
            WorkspaceError::OwnedWorkspaceLimit {
                planned: 12,
                limit: 10,
            }
        );
        let (writes, written_bytes) = snapshot_write_metrics();
        assert_eq!(writes, 1);
        assert!(matches!(written_bytes, 2 | 4), "{written_bytes}");
        let names = fs::read_dir(root.path())
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect::<Vec<_>>();
        assert_eq!(names.len(), 2, "partial snapshot leaked: {names:?}");
    }

    #[test]
    fn source_shrink_uses_the_actual_manifest_size() {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"12345").unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();

        assert_eq!(
            inventory_logical_bytes(source_root, &CopyOptions::default()).unwrap(),
            5
        );
        fs::write(source.path().join("target.py"), b"123").unwrap();

        let (manifest, _, snapshot) = create_pending_disk_snapshot(
            source_root,
            &CopyOptions::default(),
            1,
            PreflightLimits {
                owned: Some(12),
                ..PreflightLimits::default()
            },
            None,
            SnapshotSpace::default(),
        )
        .unwrap();

        assert_eq!(manifest.logical_bytes(), 3);
        assert_eq!(fs::read(snapshot.root.join("target.py")).unwrap(), b"123");
    }

    #[test]
    fn stream_growth_checks_the_owned_limit_before_writing_the_next_chunk() {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("data"), b"x").unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();
        let snapshot = tempfile::tempdir().unwrap();
        let snapshot_root = Utf8Path::from_path(snapshot.path()).unwrap();
        let block = super::super::stream::BUFFER_BYTES;
        let bytes = vec![b'x'; 2 * block];
        let permissions = fs::metadata(source_root.join("data"))
            .unwrap()
            .permissions();
        let limit = 2 * (block as u64 + 1);
        let mut writer = SnapshotWriter::new(
            source_root,
            snapshot_root,
            1,
            PreflightLimits {
                owned: Some(limit),
                ..PreflightLimits::default()
            },
        );

        let error = writer
            .write_reader(
                Utf8Path::new("data"),
                &mut std::io::Cursor::new(&bytes),
                1,
                permissions,
            )
            .unwrap_err();

        assert_eq!(
            error,
            WorkspaceError::OwnedWorkspaceLimit {
                planned: 4 * block as u64,
                limit
            }
        );
        assert_eq!(
            fs::metadata(snapshot_root.join("data")).unwrap().len(),
            block as u64
        );
        assert!(writer.first_entries.is_empty());
        assert!(writer.files.is_empty());
        assert_eq!(writer.logical_bytes, 0);
    }

    #[test]
    fn streaming_materialization_releases_partial_charges_and_allows_retry() {
        let source = tempfile::tempdir().unwrap();
        let block = super::super::stream::BUFFER_BYTES;
        let original = vec![b'x'; block + 1];
        fs::write(source.path().join("data"), &original).unwrap();
        let root = Utf8Path::from_path(source.path()).unwrap();
        let plan = WorkspacePlan::preflight(root, EffectId(1), 1, CopyOptions::default()).unwrap();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: plan.aggregate_bytes(),
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &plan.completed()).unwrap();
        let request = grant.create_worker(EffectId(2), 0).unwrap();
        let fault = crate::io_faults::arm_after("copy.worker.write", 1);

        assert!(matches!(
            plan.create_worker(&request),
            Err(WorkspaceError::Io {
                operation: "copy worker file",
                ..
            })
        ));
        assert!(fault.triggered());
        assert_eq!(plan.observed_copy_bytes(), 0);
        let worker = plan.create_worker(&request).unwrap();
        assert_eq!(plan.observed_copy_bytes(), original.len() as u64);
        assert_eq!(worker.read("data").unwrap(), original);
    }

    #[test]
    fn snapshot_inside_source_is_rejected_before_content_reads_or_writes() {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"payload\n").unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();
        let managed_parent = source.path().join("managed");
        fs::create_dir(&managed_parent).unwrap();
        let managed_parent = Utf8Path::from_path(&managed_parent).unwrap();
        let coordinator = ManagedRootCoordinator::open(managed_parent).unwrap();
        let root =
            Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap());
        let inventory = inventory_logical_bytes(source_root, &CopyOptions::default()).unwrap();
        let limit = inventory
            .checked_add(1_024)
            .unwrap()
            .checked_mul(2)
            .unwrap();
        let validation_called = Cell::new(false);
        crate::workspace::manifest::reset_source_content_metrics();
        reset_snapshot_write_metrics();

        let error = WorkspacePlan::preflight_validated_in(
            source_root,
            EffectId(7),
            1,
            CopyOptions::default(),
            Some(Arc::clone(&root)),
            PreflightLimits {
                owned: Some(limit),
                ..PreflightLimits::default()
            },
            // A snapshot inside its source must be rejected before validation can run.
            #[cfg_attr(coverage_nightly, coverage(off))]
            |_, _| -> Result<(), Infallible> {
                validation_called.set(true);
                panic!("validation ran before rejecting the nested snapshot")
            },
        )
        .unwrap_err();

        let ValidatedPreflightError::Workspace(WorkspaceError::Io {
            operation,
            path,
            message,
        }) = error
        else {
            // Entering this arm means the test failed to observe its required error variant.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("expected nested-snapshot error, got {error:?}") })(
                )
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("expected nested-snapshot error, got {error:?}")
            }
        };

        assert_eq!(operation, "create shared snapshot");
        assert_eq!(
            message,
            "snapshot directory resolves inside original workspace"
        );
        let canonical_source = fs::canonicalize(source_root).unwrap();
        assert!(super::super::relative_inside(path.as_std_path(), &canonical_source).is_some());
        assert!(!validation_called.get());
        assert_eq!(
            crate::workspace::manifest::source_content_metrics(),
            crate::workspace::manifest::SourceContentMetrics {
                reads: 0,
                read_bytes: 0,
                hashes: 0,
                hash_bytes: 0,
            }
        );
        assert_eq!(snapshot_write_metrics(), (0, 0));
        assert_eq!(
            fs::read(source.path().join("target.py")).unwrap(),
            b"payload\n"
        );
        let names = fs::read_dir(root.path())
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect::<Vec<_>>();
        assert_eq!(names.len(), 2, "rejected snapshot child leaked: {names:?}");
    }

    #[test]
    fn snapshot_and_worker_are_materialized_below_the_leased_root() {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"pass\n").unwrap();
        let source = Utf8Path::from_path(source.path()).unwrap();
        let parent = tempfile::tempdir().unwrap();
        let parent = Utf8Path::from_path(parent.path()).unwrap();
        let coordinator = ManagedRootCoordinator::open(parent).unwrap();
        let root =
            Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap());
        let plan = WorkspacePlan::preflight_validated_in(
            source,
            EffectId(7),
            1,
            CopyOptions::default(),
            Some(Arc::clone(&root)),
            PreflightLimits {
                owned: Some(1_024),
                ..PreflightLimits::default()
            },
            |_, _| Ok::<_, Infallible>(()),
        )
        .unwrap();
        let completed = plan.completed();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &completed).unwrap();

        let mut worker = plan
            .create_worker(&grant.create_worker(EffectId(8), 0).unwrap())
            .unwrap();

        assert!(worker.root().starts_with(root.path()));
        worker.try_cleanup().unwrap();
        drop((worker, plan));
        assert_eq!(
            root.cleanup(Duration::from_secs(1))
                .disposition
                .report_status(),
            hoimin_core::DiskCleanupStatus::Clean
        );
    }

    fn plan_with_padding(
        workers: u32,
        padding_bytes: usize,
    ) -> (
        tempfile::TempDir,
        WorkspacePlan,
        hoimin_core::WorkspaceCopyGrant,
        u64,
    ) {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"original\n").unwrap();
        fs::write(source.path().join("padding.bin"), vec![b'x'; padding_bytes]).unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();
        let plan =
            WorkspacePlan::preflight(source_root, EffectId(7), workers, CopyOptions::default())
                .unwrap();
        let completed = plan.completed();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        (
            source,
            plan,
            grant,
            u64::try_from(padding_bytes + b"original\n".len()).unwrap(),
        )
    }

    #[rstest::rstest]
    #[case::temporary_owner("copy.worker.temp", "create worker")]
    #[case::root_directory("copy.worker.root", "create worker root")]
    #[case::bytes("copy.worker.write", "copy worker file")]
    #[case::permissions("copy.worker.permissions", "copy worker permissions")]
    fn worker_creation_io_failure_releases_charge_and_allows_the_same_request_to_retry(
        #[case] point: &'static str,
        #[case] operation: &str,
    ) {
        let (_source, plan, grant, bytes) = plan_with_padding(1, 0);
        let request = grant.create_worker(EffectId(8), 0).unwrap();

        let fault = crate::io_faults::arm(point);

        let result = plan.create_worker(&request);
        let fault_was_triggered = fault.triggered();

        let copy_bytes_after_failure = plan.observed_copy_bytes();
        let worker = plan.create_worker(&request).unwrap();

        assert_eq!(worker.read("target.py").unwrap(), b"original\n");
        assert_eq!(plan.observed_copy_bytes(), bytes);
        assert!(
            fault_was_triggered,
            "worker materialization boundary was not checked: {point}"
        );
        assert!(
            matches!(result, Err(WorkspaceError::Io { operation: actual, message, .. }) if actual == operation && message.contains(point))
        );
        assert_eq!(copy_bytes_after_failure, 0);
    }

    #[rstest::rstest]
    #[case::temporary_owner("copy.snapshot.temp", "create shared snapshot")]
    #[case::root_directory("copy.snapshot.root", "create shared snapshot root")]
    #[case::canonical_source("copy.snapshot.canonical_source", "canonicalize root")]
    #[case::canonical_snapshot("copy.snapshot.canonical_root", "canonicalize shared snapshot")]
    #[case::nested_directory("copy.snapshot.parent", "create shared snapshot directory")]
    #[case::output_open("copy.snapshot.open", "write shared snapshot")]
    #[case::output_bytes("copy.snapshot.write", "write shared snapshot")]
    #[case::source_metadata("copy.original.metadata", "read original metadata")]
    #[case::snapshot_reader("snapshot.metadata", "read original metadata")]
    #[case::empty_directory("copy.snapshot.directory", "create shared snapshot directory")]
    fn snapshot_creation_io_failure_preserves_the_source_and_allows_retry(
        #[case] point: &'static str,
        #[case] operation: &str,
    ) {
        let source = tempfile::tempdir().unwrap();
        fs::create_dir_all(source.path().join("nested/empty")).unwrap();
        fs::write(source.path().join("nested/target.py"), b"original\n").unwrap();
        let root = Utf8Path::from_path(source.path()).unwrap();

        let fault = crate::io_faults::arm(point);

        let result = WorkspacePlan::preflight(root, EffectId(7), 1, CopyOptions::default());
        let fault_was_triggered = fault.triggered();

        let bytes_before_retry = fs::read(root.join("nested/target.py")).unwrap();
        let plan = WorkspacePlan::preflight(root, EffectId(7), 1, CopyOptions::default()).unwrap();

        assert_eq!(plan.manifest().logical_bytes(), 9);
        assert!(
            fault_was_triggered,
            "snapshot creation boundary was not checked: {point}"
        );
        assert!(
            matches!(result, Err(WorkspaceError::Io { operation: actual, message, .. }) if actual == operation && message.contains(point))
        );
        assert_eq!(bytes_before_retry, b"original\n");
    }

    #[test]
    fn snapshot_creation_rejects_a_managed_owner_whose_cleanup_has_started() {
        let source = tempfile::tempdir().unwrap();
        let root = Utf8Path::from_path(source.path()).unwrap();
        fs::write(root.join("target.py"), b"original\n").unwrap();
        let parent = tempfile::tempdir().unwrap();
        let coordinator =
            ManagedRootCoordinator::open(Utf8Path::from_path(parent.path()).unwrap()).unwrap();
        let owner =
            Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap());
        owner.cleanup(Duration::from_secs(1));

        let result = create_pending_disk_snapshot(
            root,
            &CopyOptions::default(),
            1,
            PreflightLimits::default(),
            Some(&owner),
            SnapshotSpace::default(),
        );

        assert!(
            matches!(result, Err(WorkspaceError::Io { operation: "create managed child", message, .. }) if message == "managed root cleanup has started")
        );
        assert_eq!(fs::read(root.join("target.py")).unwrap(), b"original\n");
    }

    #[test]
    fn worker_creation_rejects_a_managed_owner_whose_cleanup_has_started() {
        let source = tempfile::tempdir().unwrap();
        let root = Utf8Path::from_path(source.path()).unwrap();
        fs::write(root.join("target.py"), b"original\n").unwrap();
        let parent = tempfile::tempdir().unwrap();
        let coordinator =
            ManagedRootCoordinator::open(Utf8Path::from_path(parent.path()).unwrap()).unwrap();
        let owner =
            Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap());
        let plan = WorkspacePlan::preflight_validated_in(
            root,
            EffectId(7),
            1,
            CopyOptions::default(),
            Some(Arc::clone(&owner)),
            PreflightLimits::default(),
            |_, _| Ok::<(), Infallible>(()),
        )
        .unwrap();
        owner.cleanup(Duration::from_secs(1));

        let result = plan.materialize_worker(0);

        assert!(
            matches!(result, Err(WorkspaceError::Io { operation: "create managed child", message, .. }) if message == "managed root cleanup has started")
        );
        assert_eq!(plan.observed_copy_bytes(), 0);
        assert_eq!(fs::read(root.join("target.py")).unwrap(), b"original\n");
    }

    #[test]
    fn worker_rechecks_capacity_before_creating_its_directory() {
        let source = tempfile::tempdir().unwrap();
        let root = Utf8Path::from_path(source.path()).unwrap();
        fs::write(root.join("target.py"), b"original\n").unwrap();
        let parent = tempfile::tempdir().unwrap();
        let coordinator =
            ManagedRootCoordinator::open(Utf8Path::from_path(parent.path()).unwrap()).unwrap();
        let owner =
            Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap());
        let mut plan = WorkspacePlan::preflight_with_storage(
            root,
            EffectId(1),
            1,
            CopyOptions::default(),
            Some(Arc::clone(&owner)),
            (
                PreflightLimits::default(),
                PreflightStorage {
                    reserve: NonZeroU64::new(1),
                    ..PreflightStorage::default()
                },
            ),
            |_, _| Ok::<(), Infallible>(()),
        )
        .unwrap();
        plan.copy_reserve = Some(NonZeroU64::MAX);

        let result = plan.materialize_worker(0);

        assert!(matches!(
            result,
            Err(WorkspaceError::CopyFilesystemReserve { .. })
        ));
        assert_eq!(plan.observed_copy_bytes(), 0);
        assert!(fs::read_dir(owner.path()).unwrap().all(|entry| {
            !entry
                .unwrap()
                .file_name()
                .to_string_lossy()
                .starts_with("worker-")
        }));
    }

    #[test]
    fn a_snapshot_owner_inside_the_source_is_rejected_and_rolled_back() {
        let source = tempfile::tempdir().unwrap();
        let root = Utf8Path::from_path(source.path()).unwrap();
        fs::write(root.join("target.py"), b"original\n").unwrap();
        let coordinator = ManagedRootCoordinator::open(root).unwrap();
        let owner =
            Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap());
        let result = WorkspacePlan::preflight_validated_in(
            root,
            EffectId(7),
            1,
            CopyOptions::default(),
            Some(Arc::clone(&owner)),
            PreflightLimits::default(),
            |_, _| Ok::<(), Infallible>(()),
        );
        assert!(
            matches!(result, Err(ValidatedPreflightError::Workspace(WorkspaceError::Io { operation: "create shared snapshot", message, .. })) if message.contains("snapshot directory resolves inside original workspace"))
        );
        assert_eq!(fs::read(root.join("target.py")).unwrap(), b"original\n");
        assert!(
            !fs::read_dir(owner.path())
                .unwrap()
                .map(Result::unwrap)
                .any(|entry| entry.file_name().to_string_lossy().starts_with("snapshot-"))
        );
    }

    #[rstest::rstest]
    #[case::validate(WorkspacePlan::validate_grant)]
    #[case::accept(WorkspacePlan::accept_grant)]
    fn poisoned_worker_state_rejects_grants_without_charging_copy_bytes(
        #[case] action: fn(&WorkspacePlan, &CreateWorker) -> Result<(), WorkspaceError>,
    ) {
        let (_source, plan, grant, _bytes) = plan_with_padding(1, 0);
        let request = grant.create_worker(EffectId(8), 0).unwrap();
        let panic = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _guard = plan.state.lock().unwrap();
            panic!("poison worker state");
        }));

        assert!(panic.is_err());
        let result = action(&plan, &request);

        assert!(matches!(result, Err(WorkspaceError::StatePoisoned)));
        assert_eq!(plan.observed_copy_bytes(), 0);
    }

    #[test]
    fn materialization_io_counts_full_tree_work() {
        const WORKERS: u32 = 2;
        const PADDING_BYTES: usize = 1024 * 1024;
        let (_source, plan, grant, fixture_bytes) = plan_with_padding(WORKERS, PADDING_BYTES);

        let first = plan
            .create_worker(&grant.create_worker(EffectId(8), 0).unwrap())
            .unwrap();
        let second = plan
            .create_worker(&grant.create_worker(EffectId(9), 1).unwrap())
            .unwrap();
        plan.verify_originals().unwrap();

        #[cfg(feature = "contracts")]
        let expected_snapshot_hash_bytes = 2 * fixture_bytes;
        #[cfg(not(feature = "contracts"))]
        let expected_snapshot_hash_bytes = 0;

        assert_eq!(
            plan.materialization_io_snapshot(),
            MaterializationIoSnapshot {
                original_manifest_builds: 1,
                original_bytes: fixture_bytes,
                original_hash_bytes: fixture_bytes,
                snapshot_bytes: 2 * fixture_bytes,
                snapshot_hash_bytes: expected_snapshot_hash_bytes,
            }
        );
        assert_eq!(plan.observed_copy_bytes(), 2 * fixture_bytes);
        drop((first, second));
    }

    #[test]
    #[ignore = "manual before/after performance evidence"]
    fn benchmark_worker_materialization_io() {
        const WORKERS: u32 = 8;
        const PADDING_BYTES: usize = 8 * 1024 * 1024;
        let (_source, plan, grant, fixture_bytes) = plan_with_padding(WORKERS, PADDING_BYTES);
        let started = Instant::now();

        let materialized = (0..WORKERS)
            .map(|worker| {
                plan.create_worker(
                    &grant
                        .create_worker(EffectId(u64::from(worker) + 8), worker)
                        .unwrap(),
                )
                .unwrap()
            })
            .collect::<Vec<_>>();
        plan.verify_originals().unwrap();

        let metrics = plan.materialization_io_snapshot();
        eprintln!(
            "workers={WORKERS} fixture_bytes={fixture_bytes} original_manifest_builds={} original_bytes={} original_hash_bytes={} snapshot_bytes={} snapshot_hash_bytes={} copied_bytes={} elapsed_ms={}",
            metrics.original_manifest_builds,
            metrics.original_bytes,
            metrics.original_hash_bytes,
            metrics.snapshot_bytes,
            metrics.snapshot_hash_bytes,
            plan.observed_copy_bytes(),
            started.elapsed().as_millis(),
        );
        drop(materialized);
    }

    #[test]
    fn duplicate_include_reads_each_visit_but_writes_and_charges_once() {
        let source = tempfile::tempdir().unwrap();
        let bytes = b"payload\n";
        fs::write(source.path().join("target.py"), bytes).unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();
        let options = CopyOptions {
            includes: vec!["target.py".to_owned()],
            excludes: Vec::new(),
            literal_exclusions: Vec::new(),
        };
        crate::workspace::manifest::reset_source_content_metrics();
        reset_snapshot_write_metrics();

        let plan = WorkspacePlan::preflight(source_root, EffectId(7), 1, options).unwrap();

        let bytes_len = u64::try_from(bytes.len()).unwrap();

        assert_eq!(plan.manifest.logical_bytes(), bytes_len);
        assert_eq!(snapshot_write_metrics(), (1, bytes_len));
        assert_eq!(
            crate::workspace::manifest::source_content_metrics(),
            crate::workspace::manifest::SourceContentMetrics {
                reads: 4,
                read_bytes: 4 * bytes_len,
                hashes: 4,
                hash_bytes: 4 * bytes_len,
            }
        );

        let completed = plan.completed();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        let worker = plan
            .create_worker(&grant.create_worker(EffectId(8), 0).unwrap())
            .unwrap();
        assert_eq!(worker.read("target.py").unwrap(), bytes);
        assert_eq!(plan.observed_copy_bytes(), bytes_len);
    }

    #[test]
    fn duplicate_path_content_drift_does_not_replace_the_first_snapshot() {
        let source = tempfile::tempdir().unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();
        let snapshot = tempfile::tempdir().unwrap();
        let snapshot_root = Utf8Path::from_path(snapshot.path()).unwrap();
        let first_bytes = b"first\n";
        let second_bytes = b"other\n";
        fs::write(source.path().join("target.py"), first_bytes).unwrap();
        let entry = |bytes: &[u8]| ManifestEntry {
            path: Utf8PathBuf::from("target.py"),
            size: u64::try_from(bytes.len()).unwrap(),
            blake3: blake3::hash(bytes),
        };
        reset_snapshot_write_metrics();
        let mut writer = SnapshotWriter::new(
            source_root,
            snapshot_root,
            1,
            PreflightLimits {
                owned: None,
                ..PreflightLimits::default()
            },
        );

        writer.write(&entry(first_bytes), first_bytes).unwrap();
        fs::write(source.path().join("target.py"), second_bytes).unwrap();

        let error = writer
            .write(&entry(second_bytes), second_bytes)
            .unwrap_err();

        assert_eq!(
            error,
            WorkspaceError::OriginalChanged {
                path: Utf8PathBuf::from("target.py"),
            }
        );
        assert_eq!(
            fs::read(snapshot.path().join("target.py")).unwrap(),
            first_bytes
        );
        assert_eq!(snapshot_write_metrics(), (1, 6));
    }

    #[cfg(windows)]
    #[test]
    fn disk_snapshot_rejects_paths_that_alias_on_its_filesystem() {
        let source = tempfile::tempdir().unwrap();
        let source_root = Utf8PathBuf::from_path_buf(source.path().to_owned()).unwrap();
        let snapshot = tempfile::tempdir().unwrap();
        let snapshot_root = Utf8Path::from_path(snapshot.path()).unwrap();
        let bytes = b"same source bytes";
        fs::write(source.path().join("TARGET.py"), bytes).unwrap();
        let entry = |path: &str| ManifestEntry {
            path: Utf8PathBuf::from(path),
            size: u64::try_from(bytes.len()).unwrap(),
            blake3: blake3::hash(bytes),
        };
        let mut writer = SnapshotWriter::new(
            &source_root,
            snapshot_root,
            0,
            PreflightLimits {
                owned: None,
                ..PreflightLimits::default()
            },
        );
        writer.write(&entry("TARGET.py"), bytes).unwrap();

        let error = writer.write(&entry("target.py"), bytes).unwrap_err();

        assert_eq!(
            error,
            WorkspaceError::SnapshotPathCollision {
                path: Utf8PathBuf::from("target.py"),
            }
        );
        assert_eq!(error.code(), "workspace.path.collision");
    }

    fn create_request(
        ledger: &mut BudgetLedger,
        completed: &PreflightCompleted,
        worker: u32,
    ) -> (CreateWorker, ReservationId) {
        let grant = reserve_workspace_copy(ledger, completed).unwrap();
        let reservation = grant.reservation_id();
        (
            grant.create_worker(EffectId(99), worker).unwrap(),
            reservation,
        )
    }

    #[test]
    fn worker_root_is_opened_before_copy_allowance_is_charged() {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"copied bytes").unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();
        let plan =
            WorkspacePlan::preflight(source_root, EffectId(7), 1, CopyOptions::default()).unwrap();
        let completed = plan.completed();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let (request, _) = create_request(&mut ledger, &completed, 0);
        plan.accept_grant(&request).unwrap();
        let opened_path = Arc::new(Mutex::new(None));
        let captured_path = Arc::clone(&opened_path);

        let error = plan
            .materialize_worker_with_root_opener(0, move |path| {
                *captured_path.lock().unwrap() = Some(path.clone());
                Err(WorkspaceError::io(
                    "injected worker root open",
                    path,
                    "failure",
                ))
            })
            .unwrap_err();

        assert!(matches!(error, WorkspaceError::Io { .. }));
        assert_eq!(plan.observed_copy_bytes(), 0);
        let opened_path = opened_path.lock().unwrap().take().unwrap();
        assert!(!opened_path.exists());
    }

    #[test]
    fn validation_runs_after_snapshot_creation_and_failure_cleans_it() {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"payload\n").unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();
        let parent = tempfile::tempdir().unwrap();
        let parent = Utf8Path::from_path(parent.path()).unwrap();
        let coordinator = ManagedRootCoordinator::open(parent).unwrap();
        let root =
            Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap());
        let saw_snapshot = Cell::new(false);
        reset_snapshot_write_metrics();

        let error = WorkspacePlan::preflight_validated_in(
            source_root,
            EffectId(7),
            1,
            CopyOptions::default(),
            Some(Arc::clone(&root)),
            PreflightLimits {
                owned: Some(1_024),
                ..PreflightLimits::default()
            },
            |_, _| {
                let snapshot = fs::read_dir(root.path())
                    .unwrap()
                    .map(|entry| entry.unwrap().path())
                    .find(|path| {
                        path.file_name()
                            .is_some_and(|name| name.to_string_lossy().starts_with("snapshot-"))
                    })
                    .expect("validation should observe the pending snapshot");

                assert_eq!(
                    fs::read(snapshot.join("workspace").join("target.py")).unwrap(),
                    b"payload\n"
                );
                saw_snapshot.set(true);
                Err("rejected")
            },
        )
        .unwrap_err();

        assert!(matches!(
            error,
            ValidatedPreflightError::Validation("rejected")
        ));
        assert!(saw_snapshot.get());
        assert_eq!(snapshot_write_metrics(), (1, 8));
        let names = fs::read_dir(root.path())
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect::<Vec<_>>();
        assert_eq!(
            names.len(),
            2,
            "failed validation leaked snapshot: {names:?}"
        );
    }

    #[test]
    fn managed_final_verification_failure_removes_its_partial_child() {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"before\n").unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();
        let parent = tempfile::tempdir().unwrap();
        let parent = Utf8Path::from_path(parent.path()).unwrap();
        let coordinator = ManagedRootCoordinator::open(parent).unwrap();
        let root =
            Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap());

        let error = WorkspacePlan::preflight_validated_in(
            source_root,
            EffectId(7),
            1,
            CopyOptions::default(),
            Some(Arc::clone(&root)),
            PreflightLimits {
                owned: Some(1_024),
                ..PreflightLimits::default()
            },
            |source, _| fs::write(source.join("target.py"), b"second\n"),
        )
        .unwrap_err();

        assert!(matches!(
            error,
            ValidatedPreflightError::Workspace(WorkspaceError::OriginalChanged { .. })
        ));
        let names = fs::read_dir(root.path())
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect::<Vec<_>>();
        assert_eq!(names.len(), 2, "partial snapshot leaked: {names:?}");
    }

    #[test]
    fn final_verification_detects_added_and_removed_paths_and_cleans_snapshot() {
        fn add_file(root: &Utf8Path) {
            fs::write(root.join("added.py"), b"added\n").unwrap();
        }

        fn remove_file(root: &Utf8Path) {
            fs::remove_file(root.join("target.py")).unwrap();
        }

        fn assert_detected(mutate: fn(&Utf8Path), expected_path: &str) {
            let source = tempfile::tempdir().unwrap();
            fs::write(source.path().join("target.py"), b"before\n").unwrap();
            let source_root = Utf8Path::from_path(source.path()).unwrap();
            let parent = tempfile::tempdir().unwrap();
            let parent = Utf8Path::from_path(parent.path()).unwrap();
            let coordinator = ManagedRootCoordinator::open(parent).unwrap();
            let root =
                Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap());

            let error = WorkspacePlan::preflight_validated_in(
                source_root,
                EffectId(7),
                1,
                CopyOptions::default(),
                Some(Arc::clone(&root)),
                PreflightLimits {
                    owned: Some(1_024),
                    ..PreflightLimits::default()
                },
                |source, _| {
                    mutate(source);
                    Ok::<_, Infallible>(())
                },
            )
            .unwrap_err();

            assert!(matches!(
                error,
                ValidatedPreflightError::Workspace(WorkspaceError::OriginalChanged { path })
                    if path == Utf8Path::new(expected_path)
            ));
            let names = fs::read_dir(root.path())
                .unwrap()
                .map(|entry| entry.unwrap().file_name())
                .collect::<Vec<_>>();
            assert_eq!(names.len(), 2, "partial snapshot leaked: {names:?}");
        }

        assert_detected(add_file, "added.py");
        assert_detected(remove_file, "target.py");
    }

    #[test]
    fn managed_worker_open_failure_removes_its_partial_child() {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"payload\n").unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();
        let parent = tempfile::tempdir().unwrap();
        let parent = Utf8Path::from_path(parent.path()).unwrap();
        let coordinator = ManagedRootCoordinator::open(parent).unwrap();
        let root =
            Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap());
        let plan = WorkspacePlan::preflight_validated_in(
            source_root,
            EffectId(7),
            1,
            CopyOptions::default(),
            Some(Arc::clone(&root)),
            PreflightLimits {
                owned: Some(1_024),
                ..PreflightLimits::default()
            },
            |_, _| Ok::<_, Infallible>(()),
        )
        .unwrap();

        let error = plan
            .materialize_worker_with_root_opener(0, |path| {
                Err(WorkspaceError::io(
                    "injected worker root open",
                    path,
                    "failure",
                ))
            })
            .unwrap_err();

        assert!(matches!(error, WorkspaceError::Io { .. }));
        let names = fs::read_dir(root.path())
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect::<Vec<_>>();
        assert_eq!(names.len(), 3, "partial worker leaked: {names:?}");
    }

    #[test]
    fn failed_snapshot_copy_rolls_back_only_the_slot_and_keeps_the_bound_reservation() {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"original\n").unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();
        let plan =
            WorkspacePlan::preflight(source_root, EffectId(14), 1, CopyOptions::default()).unwrap();
        let completed = plan.completed();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: 2 * completed.aggregate_logical_bytes,
            processes: 1,
        });
        let winner = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        let foreign = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        let winner_request = winner.create_worker(EffectId(15), 0).unwrap();
        let foreign_request = foreign.create_worker(EffectId(16), 0).unwrap();
        let snapshot_path = plan.snapshot.root.join("target.py");
        fs::remove_file(&snapshot_path).unwrap();

        let failed = plan.create_worker(&winner_request).unwrap_err();

        let WorkspaceError::Io {
            operation, path, ..
        } = failed
        else {
            // Entering this arm means the test failed to observe its required error variant.
            #[cfg(coverage_nightly)]
            {
                (#[coverage(off)]
                || -> ! { panic!("expected snapshot-read failure, got {failed:?}") })(
                )
            }
            #[cfg(not(coverage_nightly))]
            {
                panic!("expected snapshot-read failure, got {failed:?}")
            }
        };

        let failure_operation = operation;
        let failure_path = path;
        let workers_after_failure = plan.materialized_workers();
        let copy_bytes_after_failure = plan.observed_copy_bytes();
        let reservation_after_failure = plan.reservation_id();

        let foreign_request_error = plan.create_worker(&foreign_request).unwrap_err();

        fs::write(snapshot_path, b"original\n").unwrap();
        let worker = plan.create_worker(&winner_request).unwrap();

        assert_eq!(plan.materialized_workers(), 1);
        assert_eq!(
            plan.observed_copy_bytes(),
            completed.per_worker_logical_bytes
        );
        assert_eq!(worker.read("target.py").unwrap(), b"original\n");
        assert_eq!(failure_operation, "read shared snapshot");
        assert_eq!(failure_path, Utf8Path::new("target.py"));
        assert_eq!(workers_after_failure, 0);
        assert_eq!(copy_bytes_after_failure, 0);
        assert_eq!(reservation_after_failure, Some(winner.reservation_id()));
        assert_eq!(
            foreign_request_error,
            WorkspaceError::ReservationMismatch {
                expected: winner.reservation_id(),
                received: foreign.reservation_id(),
            }
        );
    }

    #[test]
    fn failed_snapshot_copy_preserves_sibling_manifest_and_charge() {
        // Arrange: one successful sibling before a later snapshot read fails.
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"original\n").unwrap();
        let root = Utf8Path::from_path(source.path()).unwrap();
        let plan = WorkspacePlan::preflight(root, EffectId(14), 2, CopyOptions::default()).unwrap();
        let completed = plan.completed();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        let sibling = plan
            .create_worker(&grant.create_worker(EffectId(15), 0).unwrap())
            .unwrap();
        let retained = sibling.manifest().clone();
        fs::remove_file(plan.snapshot.root.join("target.py")).unwrap();

        // Act.
        let failed = plan
            .create_worker(&grant.create_worker(EffectId(16), 1).unwrap())
            .unwrap_err();

        // Assert: only the failed slot rolls back; the sibling owns its content and charge.
        assert!(matches!(
            failed,
            WorkspaceError::Io {
                operation: "read shared snapshot",
                ..
            }
        ));
        assert_eq!(plan.materialized_workers(), 1);
        assert_eq!(plan.observed_copy_bytes(), 9);
        assert_eq!(sibling.manifest(), &retained);
        assert_eq!(sibling.read("target.py").unwrap(), b"original\n");
        drop(sibling);
        assert_eq!(plan.observed_copy_bytes(), 0);
        assert_eq!(plan.materialized_workers(), 0);
    }

    #[test]
    fn surviving_workers_reset_independently_after_all_plans_drop() {
        // independent worker owners from the same immutable snapshot.
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"original\n").unwrap();
        let root = Utf8Path::from_path(source.path()).unwrap();
        let plan = WorkspacePlan::preflight(root, EffectId(14), 2, CopyOptions::default()).unwrap();
        let completed = plan.completed();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        let mut first = plan
            .create_worker(&grant.create_worker(EffectId(15), 0).unwrap())
            .unwrap();
        let second = plan
            .create_worker(&grant.create_worker(EffectId(16), 1).unwrap())
            .unwrap();
        let cloned_plan = plan.clone();

        assert_eq!(cloned_plan.manifest(), first.manifest());
        drop(plan);
        drop(cloned_plan);
        fs::write(source.path().join("target.py"), b"external change\n").unwrap();
        fs::write(first.root().join("target.py"), b"worker change\n").unwrap();

        first.reset().unwrap();

        // the surviving worker's reset uses retained snapshot metadata and bytes.
        assert_eq!(first.read("target.py").unwrap(), b"original\n");
        assert_eq!(second.read("target.py").unwrap(), b"original\n");
        assert_eq!(first.manifest(), second.manifest());
    }

    #[test]
    fn changing_one_worker_preserves_sibling_snapshot_expectations() {
        // Arrange.
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"original\n").unwrap();
        let root = Utf8Path::from_path(source.path()).unwrap();
        let plan = WorkspacePlan::preflight(root, EffectId(14), 2, CopyOptions::default()).unwrap();
        let completed = plan.completed();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        let mut first = plan
            .create_worker(&grant.create_worker(EffectId(15), 0).unwrap())
            .unwrap();
        let second = plan
            .create_worker(&grant.create_worker(EffectId(16), 1).unwrap())
            .unwrap();

        let mut candidate = hoimin_core::MutationCandidate {
            id: String::new(),
            sequence: 0,
            path: Utf8PathBuf::from("target.py"),
            span: hoimin_core::ByteSpan {
                start: 0,
                length: 8,
            },
            original: "original".into(),
            replacement: "mutated!".into(),
            operator: "test".into(),
            line: 1,
            column: 0,
            symbol: None,
            file_hash: blake3::hash(b"original\n").to_hex().to_string(),
        };
        candidate.id = hoimin_core::validate_candidate(
            b"original\n",
            &hoimin_core::CandidateDescriptor::from(&candidate),
        )
        .unwrap()
        .to_string();

        // Act.
        first.apply_mutation(&candidate).unwrap();

        // Assert: a shared expected hash cannot be updated from worker content.
        assert_eq!(first.read("target.py").unwrap(), b"mutated!\n");
        assert_eq!(
            first.manifest().entries()[0].blake3,
            blake3::hash(b"original\n")
        );
        assert_eq!(second.read("target.py").unwrap(), b"original\n");
        assert_eq!(
            second.manifest().entries()[0].blake3,
            blake3::hash(b"original\n")
        );
    }

    #[test]
    fn initial_grant_is_published_before_another_worker_can_materialize() {
        let source = tempfile::tempdir().unwrap();
        fs::write(source.path().join("target.py"), b"copied bytes").unwrap();
        let source_root = Utf8Path::from_path(source.path()).unwrap();
        let mut plan =
            WorkspacePlan::preflight(source_root, EffectId(7), 2, CopyOptions::default()).unwrap();
        let completed = plan.completed();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        let first = grant.create_worker(EffectId(8), 0).unwrap();
        let second = grant.create_worker(EffectId(9), 1).unwrap();
        let (entered_tx, entered_rx) = mpsc::sync_channel(0);
        let (release_tx, release_rx) = mpsc::sync_channel(0);
        plan.initial_grant_hook = Some(Arc::new(InitialGrantHook {
            entered: entered_tx,
            release: Mutex::new(release_rx),
        }));
        let plan = Arc::new(plan);
        let (result_tx, result_rx) = channel();

        let first_plan = Arc::clone(&plan);
        let first_result = result_tx.clone();
        let first_thread = thread::spawn(move || {
            first_result.send(first_plan.create_worker(&first)).unwrap();
        });
        entered_rx.recv_timeout(Duration::from_secs(1)).unwrap();

        let second_plan = Arc::clone(&plan);
        let second_thread = thread::spawn(move || {
            result_tx.send(second_plan.create_worker(&second)).unwrap();
        });

        assert!(result_rx.recv_timeout(Duration::from_millis(50)).is_err());

        release_tx.send(()).unwrap();
        let workers = [
            result_rx.recv_timeout(Duration::from_secs(1)).unwrap(),
            result_rx.recv_timeout(Duration::from_secs(1)).unwrap(),
        ];
        first_thread.join().unwrap();
        second_thread.join().unwrap();

        assert!(workers.iter().all(Result::is_ok));
        assert_eq!(plan.materialized_workers(), 2);
        assert_eq!(
            plan.observed_copy_bytes(),
            completed.aggregate_logical_bytes
        );
        drop(workers);
    }

    #[test]
    fn dropping_materialization_pause_controller_releases_waiting_worker() {
        let (pause, controller) = MaterializationPause::new(0);
        let (completed_tx, completed_rx) = mpsc::sync_channel(0);
        let worker = thread::spawn(move || {
            pause.pause(0);
            completed_tx.send(()).unwrap();
        });
        controller
            .wait_until_entered(Duration::from_secs(1))
            .expect("worker did not reach the materialization pause");

        drop(controller);

        completed_rx
            .recv_timeout(Duration::from_secs(1))
            .expect("dropping the controller must release the worker");
        worker.join().unwrap();
    }

    #[test]
    fn materialization_pause_entry_wait_is_bounded() {
        let (_pause, controller) = MaterializationPause::new(0);

        assert_eq!(
            controller.wait_until_entered(Duration::ZERO),
            Err(RecvTimeoutError::Timeout)
        );
    }

    #[test]
    fn plan_state_atomically_binds_one_initial_reservation_and_worker_slot() {
        let completed = PreflightCompleted {
            id: EffectId(7),
            per_worker_logical_bytes: 9,
            requested_workers: 2,
            aggregate_logical_bytes: 18,
            fingerprint: None,
        };
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes * 2,
            processes: 1,
        });
        let (first, first_reservation) = create_request(&mut ledger, &completed, 0);
        let (second, second_reservation) = create_request(&mut ledger, &completed, 1);
        let state = Arc::new(Mutex::new(PlanState::default()));
        let barrier = Arc::new(Barrier::new(2));
        let attempts = [
            (first, first_reservation, 0),
            (second, second_reservation, 1),
        ]
        .map(|(request, reservation, worker)| {
            let state = Arc::clone(&state);
            let barrier = Arc::clone(&barrier);
            thread::spawn(move || {
                barrier.wait();

                let result = state.lock().unwrap().accept_grant(
                    &request,
                    completed.id,
                    2,
                    completed.aggregate_logical_bytes,
                );
                (reservation, worker, result)
            })
        })
        .map(|thread| thread.join().unwrap());
        let winner = attempts.iter().find(|attempt| attempt.2.is_ok()).unwrap();
        let loser = attempts.iter().find(|attempt| attempt.2.is_err()).unwrap();

        assert_eq!(
            attempts.iter().filter(|attempt| attempt.2.is_ok()).count(),
            1
        );
        assert_eq!(
            loser.2,
            Err(WorkspaceError::ReservationMismatch {
                expected: winner.0,
                received: loser.0,
            })
        );
        let state = state.lock().unwrap();
        assert_eq!(state.reservation, Some(winner.0));
        assert_eq!(state.workers, BTreeSet::from([winner.1]));
        drop(state);
    }
}

#[cfg(test)]
#[path = "copy_coverage_tests.rs"]
mod coverage_tests;
