#[cfg(test)]
mod cleanup_capability_oracle_tests;
mod copy;
mod disk;
#[cfg(test)]
mod lean_oracle_tests;
mod manifest;
mod mutation;
mod operation;
mod owned;
#[cfg(unix)]
pub(crate) use owned::verify_current_user_owned_metadata;
mod reset;
mod root;
#[cfg(windows)]
pub(crate) use root::windows::{
    file_identity_io, install_archive_noreplace, remove_entry_io_checked_with_guard,
    rename_regular_file_noreplace,
};
mod stream;
#[cfg(all(test, unix))]
mod test_file_size_limit;

#[cfg(test)]
use std::cell::Cell;
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsString;
use std::fmt;
use std::fs::{self, File};
use std::path::{Component, Path, PathBuf};
#[cfg(test)]
use std::sync::Barrier;
use std::sync::{Arc, Mutex};

use camino::{Utf8Path, Utf8PathBuf};
use hoimin_core::{
    ApplyMutation, Cleanup, CleanupFinished, CreateWorker, EffectFailed, EffectFailure, EffectId,
    MutationApplied, OriginalsVerified, Preflight, PreflightCompleted, ResetWorker, RunEvent,
    VerifyOriginals, WorkerCreated, WorkerReset,
};

pub use copy::WorkspacePlan;
#[cfg(test)]
pub(crate) use copy::{MaterializationPause, MaterializationPauseController};
use copy::{PreflightStorage, ValidatedPreflightError};
#[cfg(test)]
pub(crate) use disk::DiskMeasurement;
pub(crate) use disk::{
    DiskMeter, DiskMonitor, DiskWriteBudget, DiskWriteClaim, DiskWriteReservation, FilesystemKey,
    MeterReading, OwnedWriteBudget, RootCapability, RunRootMarkerBudget, SystemAvailableSpace,
    available_for_managed_roots, measure_managed_roots,
};
pub(crate) use manifest::selected_copy_membership;
pub use manifest::{ManifestEntry, WorkspaceManifest};
#[cfg(test)]
pub(crate) use manifest::{reset_source_content_metrics, source_content_metrics};
use operation::{WorkerOperationOutcome, create_worker, reset_worker};
#[cfg(test)]
pub(crate) use owned::cleanup_marker_authorized;
pub(crate) use owned::{
    CleanupDisposition, CleanupEvidence, CleanupRecord, ManagedChild, ManagedRootCoordinator,
    ManagedRunRoot, OwnerKind, ReclaimReport, create_owned_directory, truncate_diagnostic_detail,
};
use root::WorkerRoot;

const WORKSPACE_PATH_POLICY: hoimin_core::RelativePathPolicy = if cfg!(unix) {
    hoimin_core::RelativePathPolicy::UnixWorkspace
} else {
    hoimin_core::RelativePathPolicy::Portable
};

#[cfg(test)]
pub(crate) fn build_validation_manifest(
    root: &Utf8Path,
    options: &CopyOptions,
) -> Result<WorkspaceManifest, WorkspaceError> {
    manifest::build_manifest(root, options).map(|(manifest, _)| manifest)
}

/// Each worker-tree level may retain a directory and iterator handle while it
/// is being visited. Keep enough headroom for the process's other open files.
pub(super) const MAX_WORKER_TREE_DEPTH: usize = 128;

#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct CopyOptions {
    pub literal_exclusions: Vec<LiteralExclusion>,
    pub includes: Vec<String>,
    pub excludes: Vec<String>,
}

/// Literal normalized root-relative paths that user includes cannot restore.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum LiteralExclusion {
    File(Utf8PathBuf),
    Tree(Utf8PathBuf),
}

impl LiteralExclusion {
    fn path(&self) -> &Utf8Path {
        match self {
            Self::File(path) | Self::Tree(path) => path,
        }
    }
}

#[derive(Clone, Debug, Eq, Ord, PartialEq, PartialOrd)]
pub enum WorkspaceDiagnostic {
    SymlinkSkipped { path: Utf8PathBuf },
}

#[derive(Clone, Debug, Eq, PartialEq, thiserror::Error)]
pub enum WorkspaceError {
    #[error("workspace root is not a directory: {0}")]
    RootNotDirectory(Utf8PathBuf),
    #[error(
        "--import-root {path} is unavailable in the copied worker: expected a directory; check workspace copy exclusions"
    )]
    ImportRootUnavailable { path: Utf8PathBuf },
    #[error("workspace worker count must be non-zero")]
    ZeroWorkers,
    #[error("workspace copy size overflow")]
    CopySizeOverflow,
    #[error("workspace copy grant {requested} does not match expected aggregate {expected}")]
    InvalidGrant { requested: u64, expected: u64 },
    #[error("workspace preflight {received:?} does not match plan preflight {expected:?}")]
    PreflightMismatch {
        expected: EffectId,
        received: EffectId,
    },
    #[error("worker {worker} is outside requested worker count {requested_workers}")]
    WorkerOutOfRange { worker: u32, requested_workers: u32 },
    #[error("workspace allowance {received} does not match plan allowance {expected}")]
    AllowanceMismatch { expected: u64, received: u64 },
    #[error("workspace reservation {received:?} does not match bound reservation {expected:?}")]
    ReservationMismatch {
        expected: hoimin_core::ReservationId,
        received: hoimin_core::ReservationId,
    },
    #[error("observed workspace copy reached {observed} bytes, allowance is {allowance}")]
    CopyAllowanceExceeded { observed: u64, allowance: u64 },
    #[error("planned owned workspace reaches {planned} bytes, limit is {limit}")]
    OwnedWorkspaceLimit { planned: u64, limit: u64 },
    #[error(
        "write needs {additional} bytes with {available} bytes free and a {reserve}-byte reserve"
    )]
    CopyFilesystemReserve {
        available: u64,
        reserve: u64,
        additional: u64,
    },
    #[error("worker {worker} already exists")]
    WorkerAlreadyExists { worker: u32 },
    #[error("original workspace changed: {path}")]
    OriginalChanged { path: Utf8PathBuf },
    #[error("mutation target is not in the manifest: {path}")]
    MutationTargetMissing { path: Utf8PathBuf },
    #[error("mutation target hash does not match: {path}")]
    MutationHashMismatch { path: Utf8PathBuf },
    #[error("mutation target shares its file with another hard link: {path}")]
    MutationTargetShared { path: Utf8PathBuf },
    #[error("mutation span is invalid: {path}")]
    MutationSpanInvalid { path: Utf8PathBuf },
    #[error("mutation original bytes do not match: {path}")]
    MutationOriginalMismatch { path: Utf8PathBuf },
    #[error("worker restore failed for {path}: {message}")]
    WorkspaceRestore { path: Utf8PathBuf, message: String },
    #[error("worker {worker} does not exist")]
    WorkerMissing { worker: u32 },
    #[error("workspace path is not a normalized root-relative path: {path}")]
    InvalidPath { path: Utf8PathBuf },
    #[error("workspace snapshot path collides on the destination filesystem: {path}")]
    SnapshotPathCollision { path: Utf8PathBuf },
    #[error("workspace tree depth exceeds limit {limit}: {path}")]
    TreeDepthExceeded { path: Utf8PathBuf, limit: usize },
    #[error("workspace plan state was poisoned")]
    StatePoisoned,
    #[error("invalid workspace include/exclude glob: {0}")]
    InvalidGlob(String),
    #[error("workspace walk failed: {0}")]
    Walk(String),
    #[error("workspace path is not valid UTF-8")]
    NonUtf8Path,
    #[error("workspace path escaped its root")]
    OutsideRoot,
    #[error("cannot construct PYTHONPATH: {0}")]
    PythonPath(String),
    #[error("{operation} failed for {path}: {message}")]
    Io {
        operation: &'static str,
        path: Utf8PathBuf,
        message: String,
    },
}

impl WorkspaceError {
    pub(crate) fn io(
        operation: &'static str,
        path: impl AsRef<Utf8Path>,
        error: impl fmt::Display,
    ) -> Self {
        Self::Io {
            operation,
            path: path.as_ref().to_owned(),
            message: error.to_string(),
        }
    }

    #[must_use]
    pub const fn code(&self) -> &'static str {
        match self {
            Self::InvalidGrant { .. }
            | Self::CopyAllowanceExceeded { .. }
            | Self::CopySizeOverflow => "workspace.copy.limit",
            Self::OwnedWorkspaceLimit { .. } => hoimin_core::WORKSPACE_SIZE_EXCEEDED,
            Self::CopyFilesystemReserve { .. } => hoimin_core::FILESYSTEM_RESERVE_REACHED,
            Self::PreflightMismatch { .. } => "workspace.preflight.mismatch",
            Self::WorkerOutOfRange { .. } => "workspace.worker.out_of_range",
            Self::AllowanceMismatch { .. } => "workspace.allowance.mismatch",
            Self::ReservationMismatch { .. } => "workspace.grant.invalid",
            Self::OriginalChanged { .. } => "workspace.original.changed",
            Self::WorkspaceRestore { .. } => "workspace.restore",
            Self::MutationTargetShared { .. } => "workspace.mutation.shared",
            Self::MutationTargetMissing { .. }
            | Self::MutationHashMismatch { .. }
            | Self::MutationSpanInvalid { .. }
            | Self::MutationOriginalMismatch { .. } => "workspace.mutation.invalid",
            Self::ImportRootUnavailable { .. } => "workspace.import_root.unavailable",
            Self::InvalidGlob(_) => "workspace.glob.invalid",
            Self::InvalidPath { .. } => "workspace.path.invalid",
            Self::SnapshotPathCollision { .. } => "workspace.path.collision",
            Self::TreeDepthExceeded { .. } => "workspace.path.depth",
            _ => "workspace.io",
        }
    }
}

#[derive(Debug)]
pub(crate) struct SnapshotFile {
    permissions: fs::Permissions,
    permission_fingerprint: PermissionFingerprint,
}

#[cfg(test)]
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub(crate) struct ResetIoMetrics {
    pub(crate) tree_walks: u64,
    pub(crate) snapshot_bytes: u64,
    pub(crate) worker_bytes: u64,
}

#[cfg(test)]
thread_local! {
    static RESET_IO_METRICS: Cell<ResetIoMetrics> = const { Cell::new(ResetIoMetrics {
        tree_walks: 0,
        snapshot_bytes: 0,
        worker_bytes: 0,
    }) };
}

#[cfg(test)]
pub(crate) fn reset_io_metrics() {
    RESET_IO_METRICS.set(ResetIoMetrics::default());
}

#[cfg(test)]
pub(crate) fn current_reset_io_metrics() -> ResetIoMetrics {
    RESET_IO_METRICS.with(Cell::get)
}

#[cfg(test)]
pub(crate) fn record_reset_tree_walk() {
    RESET_IO_METRICS.with(|metrics| {
        let mut current = metrics.get();
        current.tree_walks += 1;
        metrics.set(current);
    });
}

#[cfg(test)]
pub(crate) fn record_reset_snapshot_bytes(bytes: usize) {
    RESET_IO_METRICS.with(|metrics| {
        let mut current = metrics.get();
        current.snapshot_bytes += bytes as u64;
        metrics.set(current);
    });
}

#[cfg(test)]
pub(crate) fn record_reset_worker_bytes(bytes: usize) {
    RESET_IO_METRICS.with(|metrics| {
        let mut current = metrics.get();
        current.worker_bytes += bytes as u64;
        metrics.set(current);
    });
}

impl SnapshotFile {
    fn new(permissions: fs::Permissions) -> Self {
        Self {
            permission_fingerprint: permission_fingerprint(&permissions),
            permissions,
        }
    }
}

#[derive(Debug)]
pub(crate) enum OwnedWorkspaceDirectory {
    Temporary(tempfile::TempDir),
    Managed(ManagedChild),
}

impl From<tempfile::TempDir> for OwnedWorkspaceDirectory {
    fn from(value: tempfile::TempDir) -> Self {
        Self::Temporary(value)
    }
}

impl From<ManagedChild> for OwnedWorkspaceDirectory {
    fn from(value: ManagedChild) -> Self {
        Self::Managed(value)
    }
}

impl OwnedWorkspaceDirectory {
    fn path(&self) -> &Path {
        match self {
            Self::Temporary(temp) => temp.path(),
            Self::Managed(child) => child.path().as_std_path(),
        }
    }

    fn try_cleanup(&self) -> Result<(), WorkspaceError> {
        match self {
            Self::Temporary(temp) => fs::remove_dir_all(temp.path())
                .or_else(|error| {
                    if error.kind() == std::io::ErrorKind::NotFound {
                        Ok(())
                    } else {
                        Err(error)
                    }
                })
                .map_err(|error| {
                    WorkspaceError::io(
                        "remove temporary workspace",
                        Utf8Path::from_path(temp.path()).unwrap_or(Utf8Path::new("<temporary>")),
                        error,
                    )
                }),
            Self::Managed(child) => child.cleanup(),
        }
    }

    fn open_cleanup_handle(&self) -> Result<Option<File>, WorkspaceError> {
        match self {
            Self::Temporary(temp) => {
                root::open_cleanup_directory(temp.path())
                    .map(Some)
                    .map_err(|error| {
                        WorkspaceError::io(
                            "open cleanup wrapper",
                            Utf8Path::from_path(temp.path())
                                .unwrap_or(Utf8Path::new("<temporary>")),
                            error,
                        )
                    })
            }
            Self::Managed(_) => Ok(None),
        }
    }

    fn is_managed(&self) -> bool {
        matches!(self, Self::Managed(_))
    }
}

fn worker_cleanup_error(error: WorkspaceError) -> WorkspaceError {
    match error {
        WorkspaceError::Io { path, message, .. } => WorkspaceError::Io {
            // Preserve the effect-level operation that predates the owned-root implementation.
            // The ownership strategy is an internal detail of a worker cleanup request.
            operation: "remove worker workspace",
            path,
            message,
        },
        error => error,
    }
}

#[derive(Debug)]
pub(crate) struct DiskSnapshot {
    // Close the retained directory before its owner removes it (notably on Windows).
    reader: WorkerRoot,
    _owner: OwnedWorkspaceDirectory,
    #[cfg(test)]
    root: Utf8PathBuf,
    files: BTreeMap<Utf8PathBuf, SnapshotFile>,
}

struct SnapshotReader {
    data: crate::finite_file::SnapshotReader,
    expected_size: u64,
}

impl SnapshotReader {
    fn rewind(&mut self) -> std::io::Result<()> {
        self.data.rewind_with_length(self.expected_size)
    }
}

impl std::io::Read for SnapshotReader {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        let count = std::io::Read::read(&mut self.data, buffer)?;
        #[cfg(test)]
        record_reset_snapshot_bytes(count);
        Ok(count)
    }
}

impl DiskSnapshot {
    fn with_file<T>(
        &self,
        path: &Utf8Path,
        expected_size: u64,
        consume: impl FnOnce(&mut SnapshotReader) -> Result<T, WorkspaceError>,
    ) -> Result<T, WorkspaceError> {
        let file = self
            .reader
            .with_read_file(path, Ok)
            .map_err(|error| match error {
                WorkspaceError::Io { path, message, .. } => WorkspaceError::Io {
                    operation: "read shared snapshot",
                    path,
                    message,
                },
                error => error,
            })?;
        let observed = file
            .metadata()
            .map_err(|error| WorkspaceError::io("inspect shared snapshot", path, error))?
            .len();
        if observed != expected_size {
            return Err(WorkspaceError::WorkspaceRestore {
                path: path.to_owned(),
                message: format!(
                    "shared snapshot length is {observed} bytes, expected {expected_size}"
                ),
            });
        }
        consume(&mut SnapshotReader {
            data: crate::finite_file::SnapshotReader::with_length(file, expected_size),
            expected_size,
        })
    }
}

#[cfg(windows)]
type PermissionFingerprint = bool;

#[cfg(unix)]
type PermissionFingerprint = u32;

#[cfg(windows)]
fn permission_fingerprint(permissions: &fs::Permissions) -> PermissionFingerprint {
    permissions.readonly()
}

#[cfg(unix)]
fn permission_fingerprint(permissions: &fs::Permissions) -> PermissionFingerprint {
    use std::os::unix::fs::PermissionsExt;
    permissions.mode()
}

fn make_cleanup_wrapper_accessible(
    wrapper: &File,
    error_path: &Utf8Path,
) -> Result<(), WorkspaceError> {
    let metadata = wrapper
        .metadata()
        .map_err(|error| WorkspaceError::io("inspect cleanup wrapper", error_path, error))?;
    #[cfg(test)]
    crate::source_file::parent_opened("cleanup-wrapper", error_path);
    let mut permissions = metadata.permissions();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;

        if permissions.mode() & 0o700 != 0o700 {
            permissions.set_mode(permissions.mode() | 0o700);
            wrapper.set_permissions(permissions).map_err(|error| {
                WorkspaceError::io("prepare cleanup wrapper", error_path, error)
            })?;
        }
    }
    #[cfg(windows)]
    if permissions.readonly() {
        #[allow(clippy::permissions_set_readonly_false)]
        permissions.set_readonly(false);
        wrapper
            .set_permissions(permissions)
            .map_err(|error| WorkspaceError::io("prepare cleanup wrapper", error_path, error))?;
    }
    Ok(())
}

#[derive(Debug)]
pub struct WorkerWorkspace {
    // Rust drops fields in declaration order after Drop::drop. Keep both capabilities ahead of
    // the TempDir owner so even unwinding cannot ask Windows to delete an open directory.
    root: WorkerRoot,
    cleanup_wrapper: Option<File>,
    temp: OwnedWorkspaceDirectory,
    manifest: WorkspaceManifest,
    snapshot: Arc<DiskSnapshot>,
    allowance: Arc<copy::CopyAllowance>,
    plan_state: Arc<Mutex<copy::PlanState>>,
    worker: u32,
    charged: u64,
    cleanup_complete: bool,
    cleanup_on_drop: bool,
}

impl WorkerWorkspace {
    pub(crate) fn set_write_budget(&mut self, budget: Option<OwnedWriteBudget>) {
        self.root.set_write_budget(budget);
    }

    #[cfg(test)]
    pub(crate) fn set_test_write_reserve(&mut self, reserve: std::num::NonZeroU64) {
        self.root.set_write_reserve(Some(reserve));
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn from_materialized(
        temp: OwnedWorkspaceDirectory,
        cleanup_wrapper: Option<File>,
        root: WorkerRoot,
        manifest: WorkspaceManifest,
        snapshot: Arc<DiskSnapshot>,
        allowance: Arc<copy::CopyAllowance>,
        plan_state: Arc<Mutex<copy::PlanState>>,
        worker: u32,
        charged: u64,
    ) -> Self {
        let cleanup_on_drop = !temp.is_managed();
        Self {
            root,
            cleanup_wrapper,
            temp,
            manifest,
            snapshot,
            allowance,
            plan_state,
            worker,
            charged,
            cleanup_complete: false,
            cleanup_on_drop,
        }
    }

    #[must_use]
    pub fn root(&self) -> &Utf8Path {
        self.root.path()
    }

    #[must_use]
    pub const fn manifest(&self) -> &WorkspaceManifest {
        &self.manifest
    }

    /// # Errors
    /// Returns `InvalidPath` or an I/O failure when the path cannot be read.
    pub fn read(&self, path: impl AsRef<Utf8Path>) -> Result<Vec<u8>, WorkspaceError> {
        self.root.read(path.as_ref())
    }

    /// # Errors
    /// Returns `InvalidPath` or an I/O failure when the file cannot be written.
    pub fn write(
        &mut self,
        path: impl AsRef<Utf8Path>,
        contents: &[u8],
    ) -> Result<(), WorkspaceError> {
        self.root.write(path.as_ref(), contents)
    }

    /// # Errors
    /// Returns `InvalidPath` or an I/O failure when the file cannot be removed.
    pub fn remove(&mut self, path: impl AsRef<Utf8Path>) -> Result<(), WorkspaceError> {
        self.root.remove_file(path.as_ref())
    }

    /// # Errors
    /// Returns `InvalidPath` when the supplied path is not root-relative.
    pub fn exists(&self, path: impl AsRef<Utf8Path>) -> Result<bool, WorkspaceError> {
        self.root.try_exists(path.as_ref())
    }

    /// # Errors
    /// Returns an I/O failure when the temporary workspace cannot be removed.
    pub fn try_cleanup(&mut self) -> Result<(), WorkspaceError> {
        if self.cleanup_complete {
            return Ok(());
        }
        if self.temp.is_managed() {
            self.root.close();
            return match self.temp.try_cleanup().map_err(worker_cleanup_error) {
                Ok(()) => {
                    self.cleanup_complete = true;
                    Ok(())
                }
                Err(error) => Err(error),
            };
        }
        let wrapper_error_path = Utf8PathBuf::from_path_buf(self.temp.path().to_owned())
            .unwrap_or_else(|_| self.root.path().to_owned());
        if let Some(wrapper) = self.cleanup_wrapper.as_ref() {
            self.root
                .clear_for_cleanup()
                .map_err(worker_cleanup_error)?;
            make_cleanup_wrapper_accessible(wrapper, &wrapper_error_path)?;
            self.root.close();
            self.cleanup_wrapper = None;
        }
        #[cfg(test)]
        crate::source_file::parent_opened("cleanup-final", &wrapper_error_path);
        match self.temp.try_cleanup().map_err(worker_cleanup_error) {
            Ok(()) => {
                self.cleanup_complete = true;
                Ok(())
            }
            Err(error) => Err(error),
        }
    }

    fn retain_for_janitor(&mut self) {
        self.cleanup_on_drop = false;
    }
}

impl Drop for WorkerWorkspace {
    fn drop(&mut self) {
        // Managed cleanup must close its descendant before publishing child quiescence. Ordinary
        // cleanup needs both retained capabilities live until its capability-bound phase ends.
        if self.temp.is_managed() {
            self.root.close();
        }
        let cleanup_failed =
            self.cleanup_on_drop && !self.cleanup_complete && self.try_cleanup().is_err();
        self.root.close();
        self.cleanup_wrapper = None;
        if cleanup_failed {
            return;
        }
        if fs::symlink_metadata(self.temp.path()).is_ok() {
            return;
        }
        self.allowance.release(self.charged);
        if let Ok(mut state) = self.plan_state.lock() {
            state.workers.remove(&self.worker);
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct CommandEnvironment {
    pub cwd: Utf8PathBuf,
    pub env: BTreeMap<OsString, OsString>,
}

impl CommandEnvironment {
    const ENVIRONMENT_ID: &str = "HOIMIN_ENVIRONMENT_ID";

    /// Hooks use original code and imports, but retain the workspace's
    /// identity. A hook never receives a mutant ID, even on a reset.
    pub(crate) fn for_hook(
        project: &Utf8Path,
        worker: &Utf8Path,
        run_id: &str,
        environment_id: &str,
    ) -> Self {
        let mut hook = Self {
            cwd: project.to_owned(),
            env: std::env::vars_os().collect(),
        };
        Self::write_identity(&mut hook.env, worker, run_id, None);
        Self::bind_environment(&mut hook.env, environment_id);
        hook
    }

    /// A workspace test runs in the same directory that identifies its worker.
    pub(crate) fn set_execution_metadata(&mut self, run_id: &str, mutant_id: Option<&str>) {
        Self::write_identity(&mut self.env, &self.cwd, run_id, mutant_id);
    }

    /// Add the lease selected for a prepared test or hook.
    pub(crate) fn bind_environment(env: &mut BTreeMap<OsString, OsString>, id: &str) {
        env.insert(Self::ENVIRONMENT_ID.into(), id.into());
    }

    fn write_identity(
        env: &mut BTreeMap<OsString, OsString>,
        worker: &Utf8Path,
        run_id: &str,
        mutant_id: Option<&str>,
    ) {
        let reserved = [
            "HOIMIN_WORKER_ROOT",
            "HOIMIN_RUN_ID",
            "HOIMIN_MUTANT_ID",
            Self::ENVIRONMENT_ID,
        ];
        env.retain(|key, _| !reserved.iter().any(|name| key.eq_ignore_ascii_case(name)));
        env.insert("HOIMIN_WORKER_ROOT".into(), worker.as_str().into());
        env.insert("HOIMIN_RUN_ID".into(), run_id.into());
        if let Some(id) = mutant_id {
            env.insert("HOIMIN_MUTANT_ID".into(), id.into());
        }
    }
}

/// # Errors
/// Returns `PythonPath` if the rewritten environment cannot be encoded.
pub fn build_command_environment(
    original_root: &Utf8Path,
    worker_root: &Utf8Path,
    source_roots: &[Utf8PathBuf],
    inherited: &BTreeMap<OsString, OsString>,
) -> Result<CommandEnvironment, WorkspaceError> {
    build_command_environment_with_import_roots(
        original_root,
        worker_root,
        &[],
        source_roots,
        inherited,
    )
}

/// Builds worker PYTHONPATH in explicit import-root, source-root, inherited-path order.
///
/// # Errors
/// Returns `PythonPath` if the OS cannot represent the joined paths.
pub fn build_command_environment_with_import_roots(
    original_root: &Utf8Path,
    worker_root: &Utf8Path,
    import_roots: &[Utf8PathBuf],
    source_roots: &[Utf8PathBuf],
    inherited: &BTreeMap<OsString, OsString>,
) -> Result<CommandEnvironment, WorkspaceError> {
    let mut env = inherited.clone();
    let inherited_pythonpath = take_pythonpath(&mut env);
    let mut paths = Vec::<PathBuf>::new();
    let mut seen = BTreeSet::<OsString>::new();

    push_unique(
        worker_root.as_std_path().to_path_buf(),
        &mut paths,
        &mut seen,
    );
    for root in import_roots {
        let path = if root == "." {
            worker_root.to_owned()
        } else {
            worker_root.join(root)
        };
        push_unique(path.into_std_path_buf(), &mut paths, &mut seen);
    }
    for source in source_roots {
        let path = rewrite_project_path(original_root, worker_root, source.as_std_path());
        push_unique(path, &mut paths, &mut seen);
    }
    for path in std::env::split_paths(&inherited_pythonpath) {
        let path = rewrite_project_path(original_root, worker_root, &path);
        push_unique(path, &mut paths, &mut seen);
    }
    let pythonpath = std::env::join_paths(paths)
        .map_err(|error| WorkspaceError::PythonPath(error.to_string()))?;
    env.insert(OsString::from("PYTHONPATH"), pythonpath);
    Ok(CommandEnvironment {
        cwd: worker_root.to_owned(),
        env,
    })
}

#[cfg(windows)]
// Keys must be owned before they can be removed from the same map.
#[allow(
    clippy::needless_collect,
    reason = "keys borrow the map before mutable removal"
)]
fn take_pythonpath(env: &mut BTreeMap<OsString, OsString>) -> OsString {
    let keys = env
        .keys()
        .filter(|key| key.to_string_lossy().eq_ignore_ascii_case("PYTHONPATH"))
        .cloned()
        .collect::<Vec<_>>();
    let paths = keys
        .into_iter()
        .filter_map(|key| env.remove(&key))
        .flat_map(|value| std::env::split_paths(&value).collect::<Vec<_>>())
        .collect::<Vec<_>>();
    std::env::join_paths(paths).unwrap_or_default()
}

#[cfg(not(windows))]
fn take_pythonpath(env: &mut BTreeMap<OsString, OsString>) -> OsString {
    env.remove(std::ffi::OsStr::new("PYTHONPATH"))
        .unwrap_or_default()
}

fn rewrite_project_path(original_root: &Utf8Path, worker_root: &Utf8Path, path: &Path) -> PathBuf {
    let absolute = if path.is_absolute() {
        path.to_path_buf()
    } else {
        original_root.as_std_path().join(path)
    };
    let normalized = fs::canonicalize(&absolute).unwrap_or_else(|_| lexical_normalize(&absolute));
    let normalized_root = fs::canonicalize(original_root)
        .unwrap_or_else(|_| lexical_normalize(original_root.as_std_path()));
    relative_inside(&normalized, &normalized_root)
        .map(|relative| worker_root.as_std_path().join(relative))
        .unwrap_or(normalized)
}

pub(crate) fn relative_inside(path: &Path, root: &Path) -> Option<PathBuf> {
    if let Ok(relative) = path.strip_prefix(root) {
        return Some(relative.to_path_buf());
    }
    relative_inside_platform(path, root)
}

#[cfg(windows)]
fn relative_inside_platform(path: &Path, root: &Path) -> Option<PathBuf> {
    let path_components = path.components().collect::<Vec<_>>();
    let root_components = root.components().collect::<Vec<_>>();
    if root_components.len() > path_components.len()
        || !root_components
            .iter()
            .zip(&path_components)
            .all(|(left, right)| {
                left.as_os_str()
                    .to_string_lossy()
                    .eq_ignore_ascii_case(&right.as_os_str().to_string_lossy())
            })
    {
        return None;
    }
    Some(
        path_components[root_components.len()..]
            .iter()
            .map(|component| component.as_os_str())
            .collect(),
    )
}

#[cfg(not(windows))]
fn relative_inside_platform(_path: &Path, _root: &Path) -> Option<PathBuf> {
    None
}

fn lexical_normalize(path: &Path) -> PathBuf {
    let mut normalized = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                normalized.pop();
            }
            _ => normalized.push(component.as_os_str()),
        }
    }
    normalized
}

fn push_unique(path: PathBuf, paths: &mut Vec<PathBuf>, seen: &mut BTreeSet<OsString>) {
    let key = path_key(&path);
    if seen.insert(key) {
        paths.push(path);
    }
}

#[cfg(windows)]
fn path_key(path: &Path) -> OsString {
    OsString::from(lexical_normalize(path).to_string_lossy().to_lowercase())
}

#[cfg(not(windows))]
fn path_key(path: &Path) -> OsString {
    lexical_normalize(path).into_os_string()
}

/// A registered worker owns either usable state or cleanup-only state, never both.
#[derive(Debug)]
enum WorkerSlot {
    Active(WorkerWorkspace),
    PendingCleanup(WorkerWorkspace),
}

impl WorkerSlot {
    fn into_workspace(self) -> WorkerWorkspace {
        match self {
            Self::Active(workspace) | Self::PendingCleanup(workspace) => workspace,
        }
    }

    fn workspace_mut(&mut self) -> &mut WorkerWorkspace {
        match self {
            Self::Active(workspace) | Self::PendingCleanup(workspace) => workspace,
        }
    }
}

#[derive(Debug)]
pub struct WorkspaceHandler {
    original_root: Utf8PathBuf,
    source_roots: Vec<Utf8PathBuf>,
    import_roots: Vec<Utf8PathBuf>,
    requested_workers: u32,
    options: CopyOptions,
    plan: Option<Arc<WorkspacePlan>>,
    workers: BTreeMap<u32, WorkerSlot>,
    managed_root: Option<Arc<ManagedRunRoot>>,
    copy_budget: Option<Arc<DiskWriteBudget>>,
    preflight_limits: copy::PreflightLimits,
    #[cfg(test)]
    materialization_pause: Option<MaterializationPause>,
    #[cfg(test)]
    preflight_pause: Option<PreflightPause>,
    #[cfg(test)]
    pub(crate) preflight_probe: Option<PreflightProbe>,
}

#[cfg(test)]
#[derive(Debug)]
pub(crate) struct PreflightProbe {
    pub before: Vec<(Utf8PathBuf, Vec<u8>)>,
    pub after: Vec<(Utf8PathBuf, Vec<u8>)>,
    pub published: Arc<std::sync::atomic::AtomicBool>,
}

#[cfg(test)]
#[derive(Clone, Debug)]
pub(crate) struct PreflightPause {
    entered: Arc<Barrier>,
    release: Arc<Barrier>,
}

#[cfg(test)]
#[derive(Debug)]
pub(crate) struct PreflightPauseController {
    entered: Arc<Barrier>,
    release: Arc<Barrier>,
}

#[cfg(test)]
impl PreflightPause {
    pub(crate) fn new() -> (Self, PreflightPauseController) {
        let entered = Arc::new(Barrier::new(2));
        let release = Arc::new(Barrier::new(2));
        (
            Self {
                entered: Arc::clone(&entered),
                release: Arc::clone(&release),
            },
            PreflightPauseController { entered, release },
        )
    }

    fn wait(&self) {
        self.entered.wait();
        self.release.wait();
    }
}

#[cfg(test)]
impl PreflightPauseController {
    pub(crate) fn wait_until_entered(&self) {
        self.entered.wait();
    }

    pub(crate) fn release(&self) {
        self.release.wait();
    }
}

pub(crate) enum WorkspaceTask {
    Create {
        request: CreateWorker,
        plan: Arc<WorkspacePlan>,
        import_roots: Vec<Utf8PathBuf>,
        pending: Option<Box<WorkerWorkspace>>,
    },
    Apply {
        request: Box<ApplyMutation>,
        workspace: Box<WorkerWorkspace>,
    },
    Reset {
        request: ResetWorker,
        workspace: Box<WorkerWorkspace>,
    },
    Verify {
        request: VerifyOriginals,
        plan: Arc<WorkspacePlan>,
    },
}

pub(crate) struct WorkspaceTaskCompletion {
    id: EffectId,
    event: RunEvent,
    ownership: WorkspaceOwnership,
}

// Event success does not determine ownership: failed Apply still returns Active.
enum WorkspaceOwnership {
    Active(u32, Box<WorkerWorkspace>),
    PendingCleanup(u32, Box<WorkerWorkspace>),
    None,
}

impl WorkspaceTaskCompletion {
    pub(crate) fn active_worker_mut(&mut self) -> Option<&mut WorkerWorkspace> {
        match &mut self.ownership {
            WorkspaceOwnership::Active(_, workspace) => Some(workspace),
            _ => None,
        }
    }

    fn from_operation(
        id: EffectId,
        worker: u32,
        success: RunEvent,
        outcome: WorkerOperationOutcome,
    ) -> Self {
        match outcome {
            WorkerOperationOutcome::Active(workspace) => Self {
                id,
                event: success,
                ownership: WorkspaceOwnership::Active(worker, workspace),
            },
            WorkerOperationOutcome::Failed { error, pending } => Self {
                id,
                event: RunEvent::EffectFailed(effect_failed(id, error)),
                ownership: pending.map_or(WorkspaceOwnership::None, |workspace| {
                    WorkspaceOwnership::PendingCleanup(worker, workspace)
                }),
            },
        }
    }

    #[cfg(test)]
    pub(crate) fn event(&self) -> &RunEvent {
        &self.event
    }
}

impl WorkspaceTask {
    #[must_use]
    pub(crate) fn id(&self) -> EffectId {
        match self {
            Self::Create { request, .. } => request.id(),
            Self::Apply { request, .. } => request.id,
            Self::Reset { request, .. } => request.id,
            Self::Verify { request, .. } => request.id,
        }
    }

    /// Runs with exclusive ownership; completion owns every surviving active or pending workspace.
    /// The handler regains ownership only when it accepts the completion.
    pub(crate) fn execute(self) -> WorkspaceTaskCompletion {
        match self {
            Self::Create {
                request,
                plan,
                import_roots,
                pending,
            } => {
                let id = request.id();
                let worker = request.worker();
                let success = RunEvent::WorkerCreated(WorkerCreated {
                    id,
                    worker,
                    reservation_id: request.reservation_id(),
                });
                WorkspaceTaskCompletion::from_operation(
                    id,
                    worker,
                    success,
                    create_worker(&plan, &request, &import_roots, pending),
                )
            }
            Self::Apply {
                request,
                mut workspace,
            } => {
                let id = request.id;
                let worker = request.worker;
                let event = match workspace.apply_mutation(&request.candidate) {
                    Ok(()) => RunEvent::MutationApplied(MutationApplied { id, worker }),
                    Err(error) => RunEvent::EffectFailed(effect_failed(id, error)),
                };
                WorkspaceTaskCompletion {
                    id,
                    event,
                    ownership: WorkspaceOwnership::Active(worker, workspace),
                }
            }
            Self::Reset { request, workspace } => {
                let id = request.id;
                let worker = request.worker;
                WorkspaceTaskCompletion::from_operation(
                    id,
                    worker,
                    RunEvent::WorkerReset(WorkerReset { id, worker }),
                    reset_worker(workspace),
                )
            }
            Self::Verify { request, plan } => {
                let id = request.id;
                let event = match plan.verify_originals() {
                    Ok(()) => RunEvent::OriginalsVerified(OriginalsVerified {
                        id,
                        checkpoint: request.checkpoint,
                    }),
                    Err(error) => RunEvent::EffectFailed(effect_failed(id, error)),
                };
                WorkspaceTaskCompletion {
                    id,
                    event,
                    ownership: WorkspaceOwnership::None,
                }
            }
        }
    }
}

impl WorkspaceHandler {
    #[must_use]
    pub const fn new(
        original_root: Utf8PathBuf,
        source_roots: Vec<Utf8PathBuf>,
        requested_workers: u32,
        options: CopyOptions,
    ) -> Self {
        Self {
            original_root,
            source_roots,
            import_roots: Vec::new(),
            requested_workers,
            options,
            plan: None,
            workers: BTreeMap::new(),
            managed_root: None,
            copy_budget: None,
            preflight_limits: copy::PreflightLimits {
                copy: None,
                owned: None,
            },
            #[cfg(test)]
            materialization_pause: None,
            #[cfg(test)]
            preflight_pause: None,
            #[cfg(test)]
            preflight_probe: None,
        }
    }

    #[must_use]
    pub fn with_import_roots(mut self, roots: Vec<Utf8PathBuf>) -> Self {
        self.import_roots = roots;
        self
    }

    #[must_use]
    pub(crate) fn with_managed_root(mut self, root: Arc<ManagedRunRoot>) -> Self {
        self.managed_root = Some(root);
        self
    }

    #[must_use]
    pub(crate) fn with_copy_disk_budget(mut self, budget: Arc<DiskWriteBudget>) -> Self {
        self.preflight_limits.owned = Some(budget.policy().max_owned_bytes.get());
        self.copy_budget = Some(budget);
        self
    }

    #[must_use]
    pub(crate) const fn with_max_copy_bytes(mut self, limit: u64) -> Self {
        self.preflight_limits.copy = Some(limit);
        self
    }

    pub(crate) fn set_literal_exclusions(&mut self, exclusions: Vec<LiteralExclusion>) {
        self.options.literal_exclusions = exclusions;
    }

    #[cfg(test)]
    pub(crate) fn set_materialization_pause(&mut self, pause: MaterializationPause) {
        self.materialization_pause = Some(pause);
    }

    #[cfg(test)]
    pub(crate) fn set_preflight_pause(&mut self, pause: PreflightPause) {
        self.preflight_pause = Some(pause);
    }

    /// # Errors
    /// Returns `EffectFailed` for invalid workspace roots, manifests, or copy limits.
    #[allow(
        clippy::needless_pass_by_value,
        reason = "event ownership is the workspace state-machine boundary"
    )]
    pub fn handle_preflight(
        &mut self,
        request: Preflight,
    ) -> Result<PreflightCompleted, EffectFailed> {
        self.handle_preflight_validated(request, |_, _| Ok(()))
    }

    #[allow(
        clippy::needless_pass_by_value,
        reason = "event ownership is the workspace state-machine boundary"
    )]
    pub(crate) fn handle_preflight_validated(
        &mut self,
        request: Preflight,
        validate: impl FnOnce(&Utf8Path, &WorkspaceManifest) -> Result<(), EffectFailed>,
    ) -> Result<PreflightCompleted, EffectFailed> {
        #[cfg(test)]
        if let Some(pause) = &self.preflight_pause {
            pause.wait();
        }
        // Reproduce a live edit after capture without racing the copier.
        #[cfg(test)]
        let probe = self.preflight_probe.take();
        #[cfg(test)]
        let validate = |root: &Utf8Path, manifest: &WorkspaceManifest| {
            let Some(probe) = &probe else {
                return validate(root, manifest);
            };
            for (path, bytes) in &probe.before {
                std::fs::write(root.join(path), bytes).unwrap();
            }
            validate(root, manifest)?;
            for (path, bytes) in &probe.after {
                std::fs::write(root.join(path), bytes).unwrap();
            }
            Ok(())
        };
        let id = request.id;
        match WorkspacePlan::preflight_with_storage(
            &self.original_root,
            id,
            self.requested_workers,
            self.options.clone(),
            self.managed_root.clone(),
            (
                self.preflight_limits,
                PreflightStorage {
                    budget: self.copy_budget.clone(),
                    ..PreflightStorage::default()
                },
            ),
            validate,
        ) {
            Ok(plan) => {
                #[cfg(test)]
                let plan = plan.with_materialization_pause(self.materialization_pause.clone());
                #[cfg(test)]
                if let Some(probe) = probe {
                    probe
                        .published
                        .store(true, std::sync::atomic::Ordering::Release);
                }
                let completed = plan.completed();
                self.plan = Some(Arc::new(plan));
                Ok(completed)
            }
            Err(ValidatedPreflightError::Workspace(error)) => Err(effect_failed(id, error)),
            Err(ValidatedPreflightError::Validation(error)) => Err(error),
        }
    }

    /// Transfers pending cleanup ownership to the task after checking active workers and plan presence.
    /// An admission error leaves handler ownership unchanged; execution validates grants before cleanup.
    pub(crate) fn prepare_create_task(
        &mut self,
        request: CreateWorker,
    ) -> Result<WorkspaceTask, EffectFailed> {
        let id = request.id();
        let worker = request.worker();
        if self.worker(worker).is_some() {
            return Err(effect_failed(
                id,
                WorkspaceError::WorkerAlreadyExists { worker },
            ));
        }
        let plan = self
            .plan
            .clone()
            .ok_or(WorkspaceError::WorkerMissing { worker })
            .map_err(|error| effect_failed(id, error))?;
        let pending = self
            .workers
            .remove(&worker)
            .map(|slot| Box::new(slot.into_workspace()));
        Ok(WorkspaceTask::Create {
            request,
            plan,
            import_roots: self.import_roots.clone(),
            pending,
        })
    }

    pub(crate) fn prepare_apply_task(
        &mut self,
        request: ApplyMutation,
    ) -> Result<WorkspaceTask, EffectFailed> {
        let id = request.id;
        let worker = request.worker;
        let workspace = self
            .take_active(worker)
            .ok_or(WorkspaceError::WorkerMissing { worker })
            .map_err(|error| effect_failed(id, error))?;
        Ok(WorkspaceTask::Apply {
            request: Box::new(request),
            workspace: Box::new(workspace),
        })
    }

    /// Removes the active worker until acceptance. Success returns it active; failed reset
    /// returns pending ownership only when discard cleanup also fails. Missing workers remain absent.
    pub(crate) fn prepare_reset_task(
        &mut self,
        request: ResetWorker,
    ) -> Result<WorkspaceTask, EffectFailed> {
        let id = request.id;
        let worker = request.worker;
        let workspace = self
            .take_active(worker)
            .ok_or(WorkspaceError::WorkerMissing { worker })
            .map_err(|error| effect_failed(id, error))?;
        Ok(WorkspaceTask::Reset {
            request,
            workspace: Box::new(workspace),
        })
    }

    pub(crate) fn prepare_verify_task(
        &self,
        request: VerifyOriginals,
    ) -> Result<WorkspaceTask, EffectFailed> {
        let id = request.id;
        let plan = self
            .plan
            .clone()
            .ok_or(WorkspaceError::WorkerMissing { worker: 0 })
            .map_err(|error| effect_failed(id, error))?;
        Ok(WorkspaceTask::Verify { request, plan })
    }

    pub(crate) fn prepare_originals_check(&self) -> Result<copy::OriginalsCheck, WorkspaceError> {
        self.plan
            .as_ref()
            .map(|plan| plan.originals_check())
            .ok_or(WorkspaceError::WorkerMissing { worker: 0 })
    }

    pub(crate) fn accept_task_completion(
        &mut self,
        completion: WorkspaceTaskCompletion,
    ) -> Result<RunEvent, EffectFailed> {
        let returned = match completion.ownership {
            WorkspaceOwnership::Active(worker, workspace) => {
                Some((worker, WorkerSlot::Active(*workspace)))
            }
            WorkspaceOwnership::PendingCleanup(worker, workspace) => {
                Some((worker, WorkerSlot::PendingCleanup(*workspace)))
            }
            WorkspaceOwnership::None => None,
        };
        if let Some((worker, slot)) = returned {
            match self.workers.entry(worker) {
                std::collections::btree_map::Entry::Vacant(entry) => {
                    entry.insert(slot);
                }
                std::collections::btree_map::Entry::Occupied(_) => {
                    return Err(EffectFailed::other(
                        completion.id,
                        "shell.blocking_io",
                        format!("blocking completion returned duplicate worker {worker}"),
                    ));
                }
            }
        }
        Ok(completion.event)
    }

    /// Publishes a worker only after copied import-root validation. Failed validation or cleanup
    /// retains pending ownership; invalid grants leave pending workspaces untouched.
    ///
    /// # Errors
    /// Returns `EffectFailed` for missing plans, invalid grants, duplicate workers, or I/O failures.
    #[allow(
        clippy::needless_pass_by_value,
        reason = "event ownership is the workspace state-machine boundary"
    )]
    pub fn handle_create_worker(
        &mut self,
        request: CreateWorker,
    ) -> Result<WorkerCreated, EffectFailed> {
        let id = request.id();
        let worker = request.worker();
        let reservation_id = request.reservation_id();
        if self.worker(worker).is_some() {
            return Err(effect_failed(
                id,
                WorkspaceError::WorkerAlreadyExists { worker },
            ));
        }
        let plan = self
            .plan
            .as_ref()
            .ok_or(WorkspaceError::WorkerMissing { worker })
            .map_err(|error| effect_failed(id, error))?;
        let pending = self
            .workers
            .remove(&worker)
            .map(|slot| Box::new(slot.into_workspace()));
        let outcome = create_worker(plan, &request, &self.import_roots, pending);
        self.accept_operation(id, worker, outcome)?;
        Ok(WorkerCreated {
            id,
            worker,
            reservation_id,
        })
    }

    /// Applies the request candidate to its worker, retaining the worker on success or failure.
    ///
    /// # Errors
    /// Returns `EffectFailed` for missing workers, changed originals, invalid mutations, or I/O failures.
    #[allow(
        clippy::needless_pass_by_value,
        reason = "event ownership is the workspace state-machine boundary"
    )]
    pub fn handle_apply_mutation(
        &mut self,
        request: ApplyMutation,
    ) -> Result<MutationApplied, EffectFailed> {
        let id = request.id;
        self.worker_mut(request.worker)
            .ok_or(WorkspaceError::WorkerMissing {
                worker: request.worker,
            })
            .and_then(|workspace| workspace.apply_mutation(&request.candidate))
            .map(|()| MutationApplied {
                id,
                worker: request.worker,
            })
            .map_err(|error| effect_failed(id, error))
    }

    /// Success keeps the worker active. Failed reset discards it; failed discard retains it pending.
    /// The original depth error takes precedence over discard diagnostics.
    ///
    /// # Errors
    /// Returns `EffectFailed` for missing workers, changed originals, or restoration failures.
    #[allow(
        clippy::needless_pass_by_value,
        reason = "event ownership is the workspace state-machine boundary"
    )]
    pub fn handle_reset_worker(
        &mut self,
        request: ResetWorker,
    ) -> Result<WorkerReset, EffectFailed> {
        let id = request.id;
        let worker = request.worker;
        let workspace = self
            .take_active(worker)
            .ok_or(WorkspaceError::WorkerMissing { worker })
            .map_err(|error| effect_failed(id, error))?;
        self.accept_operation(id, worker, reset_worker(Box::new(workspace)))?;
        Ok(WorkerReset { id, worker })
    }

    // Synchronous callers have exclusive registry access. Owned completions use
    // accept_task_completion instead, including its duplicate-completion checks.
    fn accept_operation(
        &mut self,
        id: EffectId,
        worker: u32,
        outcome: WorkerOperationOutcome,
    ) -> Result<(), EffectFailed> {
        match outcome {
            WorkerOperationOutcome::Active(workspace) => {
                self.workers.insert(worker, WorkerSlot::Active(*workspace));
                Ok(())
            }
            WorkerOperationOutcome::Failed { error, pending } => {
                if let Some(workspace) = pending {
                    self.workers
                        .insert(worker, WorkerSlot::PendingCleanup(*workspace));
                }
                Err(effect_failed(id, error))
            }
        }
    }

    /// # Errors
    /// Returns `EffectFailed` for invalid reservations or worker cleanup failures.
    pub fn handle_cleanup(&mut self, request: Cleanup) -> Result<CleanupFinished, EffectFailed> {
        if let Some(bound) = self.plan.as_ref().and_then(|plan| plan.reservation_id()) {
            match request.reservations.as_slice() {
                [received] if *received != bound => {
                    return Err(effect_failed(
                        request.id,
                        WorkspaceError::ReservationMismatch {
                            expected: bound,
                            received: *received,
                        },
                    ));
                }
                [received] if *received == bound => {}
                _ => {
                    return Err(effect_failed(
                        request.id,
                        WorkspaceError::InvalidGrant {
                            requested: request.reservations.len() as u64,
                            expected: 1,
                        },
                    ));
                }
            }
        }
        self.close()
            .map_err(|error| effect_failed(request.id, error))?;
        Ok(CleanupFinished {
            id: request.id,
            released_reservations: request.reservations,
        })
    }

    /// # Errors
    /// Returns `EffectFailed` when preflight is absent or source contents changed.
    #[allow(
        clippy::needless_pass_by_value,
        reason = "event ownership is the workspace state-machine boundary"
    )]
    pub fn handle_verify_originals(
        &self,
        request: VerifyOriginals,
    ) -> Result<OriginalsVerified, EffectFailed> {
        let id = request.id;
        self.plan
            .as_ref()
            .ok_or(WorkspaceError::WorkerMissing { worker: 0 })
            .and_then(|plan| plan.verify_originals())
            .map(|()| OriginalsVerified {
                id,
                checkpoint: request.checkpoint,
            })
            .map_err(|error| effect_failed(id, error))
    }

    #[must_use]
    pub fn worker(&self, worker: u32) -> Option<&WorkerWorkspace> {
        match self.workers.get(&worker) {
            Some(WorkerSlot::Active(workspace)) => Some(workspace),
            _ => None,
        }
    }

    pub fn worker_mut(&mut self, worker: u32) -> Option<&mut WorkerWorkspace> {
        match self.workers.get_mut(&worker) {
            Some(WorkerSlot::Active(workspace)) => Some(workspace),
            _ => None,
        }
    }

    #[must_use]
    pub fn worker_count(&self) -> usize {
        self.workers
            .values()
            .filter(|slot| matches!(slot, WorkerSlot::Active(_)))
            .count()
    }

    #[must_use]
    pub fn pending_cleanup_count(&self) -> usize {
        self.workers
            .values()
            .filter(|slot| matches!(slot, WorkerSlot::PendingCleanup(_)))
            .count()
    }

    /// # Errors
    /// Returns the first worker cleanup failure.
    pub fn close(&mut self) -> Result<(), WorkspaceError> {
        let mut first_error = None;
        // Preserve the original diagnostic priority: active workers, then pending, by worker ID.
        for active in [true, false] {
            for slot in self
                .workers
                .values_mut()
                .filter(|slot| matches!(slot, WorkerSlot::Active(_)) == active)
            {
                if let Err(error) = slot.workspace_mut().try_cleanup()
                    && first_error.is_none()
                {
                    first_error = Some(error);
                }
            }
        }
        if let Some(error) = first_error {
            return Err(error);
        }
        self.workers.clear();
        self.plan = None;
        Ok(())
    }

    pub(crate) fn retain_workers_for_janitor(&mut self) {
        for slot in self.workers.values_mut() {
            slot.workspace_mut().retain_for_janitor();
        }
    }

    pub(crate) fn take_managed_workers_for_cleanup(&mut self) -> impl Send + 'static + use<> {
        debug_assert!(self.managed_root.is_some());
        self.retain_workers_for_janitor();
        (std::mem::take(&mut self.workers), self.plan.take())
    }

    // Admission must not remove a pending slot: its cleanup and copy charge are still owned here.
    fn take_active(&mut self, worker: u32) -> Option<WorkerWorkspace> {
        if self.worker(worker).is_some() {
            self.workers.remove(&worker).map(WorkerSlot::into_workspace)
        } else {
            None
        }
    }

    #[must_use]
    pub fn observed_copy_bytes(&self) -> u64 {
        self.plan
            .as_ref()
            .map_or_default(|plan| plan.observed_copy_bytes())
    }

    #[must_use]
    pub fn materialized_worker_slots(&self) -> usize {
        self.plan
            .as_ref()
            .map_or_default(|plan| plan.materialized_workers())
    }

    /// # Errors
    /// Returns `WorkerMissing` or `PythonPath` when the environment cannot be built.
    pub fn command_environment(
        &self,
        worker: u32,
        inherited: &BTreeMap<OsString, OsString>,
    ) -> Result<CommandEnvironment, WorkspaceError> {
        let workspace = self
            .worker(worker)
            .ok_or(WorkspaceError::WorkerMissing { worker })?;
        build_command_environment_with_import_roots(
            &self.original_root,
            workspace.root(),
            &self.import_roots,
            &self.source_roots,
            inherited,
        )
    }
}

// Called while worker materialization is owned by the blocking workspace task.
fn validate_copied_import_roots(
    workspace: &WorkerWorkspace,
    roots: &[Utf8PathBuf],
) -> Result<(), WorkspaceError> {
    for root in roots {
        if !workspace.root().join(root).is_dir() {
            return Err(WorkspaceError::ImportRootUnavailable { path: root.clone() });
        }
    }
    Ok(())
}

pub(crate) fn effect_failed(id: EffectId, error: WorkspaceError) -> EffectFailed {
    let code = error.code().to_owned();
    let message = error.to_string();
    let failure = match error {
        WorkspaceError::WorkspaceRestore { path, message } => {
            EffectFailure::WorkspaceRestore { path, message }
        }
        WorkspaceError::OriginalChanged { path } => EffectFailure::OriginalChanged { path },
        WorkspaceError::InvalidGrant {
            requested,
            expected,
        }
        | WorkspaceError::CopyAllowanceExceeded {
            observed: requested,
            allowance: expected,
        } => EffectFailure::CopyLimit {
            requested,
            allowance: expected,
        },
        WorkspaceError::ReservationMismatch { expected, received } => {
            EffectFailure::InvalidWorkspaceGrant { expected, received }
        }
        WorkspaceError::PreflightMismatch { expected, received } => {
            EffectFailure::WorkspacePreflightMismatch { expected, received }
        }
        WorkspaceError::WorkerOutOfRange {
            worker,
            requested_workers,
        } => EffectFailure::WorkspaceWorkerOutOfRange {
            worker,
            requested_workers,
        },
        WorkspaceError::AllowanceMismatch { expected, received } => {
            EffectFailure::WorkspaceAllowanceMismatch { expected, received }
        }
        WorkspaceError::InvalidPath { path } => EffectFailure::InvalidWorkspacePath { path },
        WorkspaceError::MutationTargetMissing { path }
        | WorkspaceError::MutationHashMismatch { path }
        | WorkspaceError::MutationTargetShared { path }
        | WorkspaceError::MutationSpanInvalid { path }
        | WorkspaceError::MutationOriginalMismatch { path } => EffectFailure::InvalidMutation {
            code,
            path,
            message,
        },
        WorkspaceError::WorkerMissing { worker }
        | WorkspaceError::WorkerAlreadyExists { worker } => EffectFailure::WorkerMissing { worker },
        WorkspaceError::Io {
            operation,
            path,
            message,
        } => EffectFailure::Io {
            code,
            operation: operation.to_owned(),
            path: Some(path),
            message,
        },
        _other => EffectFailure::Io {
            code,
            operation: "workspace".to_owned(),
            path: None,
            message,
        },
    };
    EffectFailed { id, failure }
}

#[cfg(test)]
mod task_tests {
    #[cfg(unix)]
    mod mutation_write_oracle;
    mod worker_recovery_oracle;

    use camino::Utf8Path;
    use hoimin_core::{
        ApplyMutation, BudgetLedger, ByteSpan, CANDIDATE_SCHEMA_VERSION, CandidateIdentity,
        EffectId, MutationCandidate, Preflight, ResetWorker, RunBudgets, RunEvent,
        reserve_workspace_copy, stable_mutant_id,
    };
    use proptest::prelude::*;

    use super::{CopyOptions, WorkerSlot, WorkspaceHandler, WorkspaceOwnership};

    fn pending_workspace(handler: &WorkspaceHandler, worker: u32) -> &super::WorkerWorkspace {
        match handler.workers.get(&worker) {
            Some(WorkerSlot::PendingCleanup(workspace)) => workspace,
            _ => panic!("expected pending worker {worker}"),
        }
    }

    #[cfg(windows)]
    #[test]
    fn temporary_cleanup_handle_restores_readonly_while_pinning_the_wrapper() {
        let parent = tempfile::tempdir().unwrap();
        let owner =
            super::OwnedWorkspaceDirectory::Temporary(tempfile::tempdir_in(parent.path()).unwrap());
        let path = owner.path();
        let wrapper = owner.open_cleanup_handle().unwrap().unwrap();
        let original_permissions = wrapper.metadata().unwrap().permissions();
        let mut readonly = original_permissions.clone();
        readonly.set_readonly(true);
        std::fs::set_permissions(path, readonly).unwrap();

        let restored =
            super::make_cleanup_wrapper_accessible(&wrapper, Utf8Path::from_path(path).unwrap());
        let still_readonly = wrapper.metadata().unwrap().permissions().readonly();
        std::fs::set_permissions(path, original_permissions).unwrap();
        restored.unwrap();

        assert!(!still_readonly);

        let renamed = parent.path().join("renamed");
        assert!(
            std::fs::rename(path, &renamed).is_err(),
            "the cleanup handle must prevent wrapper replacement"
        );
        drop(wrapper);
        std::fs::rename(path, &renamed).unwrap();
    }

    #[test]
    fn unavailable_import_root_retains_cleanup_without_publishing_worker() {
        let project = tempfile::tempdir().unwrap();
        std::fs::write(project.path().join("a.py"), "value = 1\n").unwrap();
        let root = Utf8Path::from_path(project.path()).unwrap().to_owned();
        let mut handler = WorkspaceHandler::new(root, Vec::new(), 1, CopyOptions::default())
            .with_import_roots(vec!["missing".into()]);
        let completed = handler
            .handle_preflight(Preflight { id: EffectId(1) })
            .unwrap();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        let request = grant.create_worker(EffectId(2), 0).unwrap();
        let failed = handler.handle_create_worker(request).unwrap_err();

        assert_eq!(failed.failure.code(), "workspace.import_root.unavailable");
        assert_eq!(handler.worker_count(), 0);
        assert_eq!(handler.pending_cleanup_count(), 1);
        let copied_root = pending_workspace(&handler, 0).root().to_owned();
        assert!(copied_root.is_dir());
        handler.close().unwrap();
        assert_eq!(handler.pending_cleanup_count(), 0);
        assert!(!copied_root.exists());
        assert_eq!(
            std::fs::read_to_string(project.path().join("a.py")).unwrap(),
            "value = 1\n"
        );
    }

    #[test]
    fn unavailable_import_root_task_retains_cleanup_without_publishing_worker() {
        let project = tempfile::tempdir().unwrap();
        std::fs::write(project.path().join("a.py"), "value = 1\n").unwrap();
        let root = Utf8Path::from_path(project.path()).unwrap().to_owned();
        let mut handler = WorkspaceHandler::new(root, Vec::new(), 1, CopyOptions::default())
            .with_import_roots(vec!["missing".into()]);
        let completed = handler
            .handle_preflight(Preflight { id: EffectId(1) })
            .unwrap();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        let request = grant.create_worker(EffectId(2), 0).unwrap();
        let completion = handler.prepare_create_task(request).unwrap().execute();
        let event = handler.accept_task_completion(completion).unwrap();
        let RunEvent::EffectFailed(failed) = event else {
            panic!("unexpected publication: {event:?}")
        };

        assert_eq!(failed.failure.code(), "workspace.import_root.unavailable");
        assert_eq!(handler.worker_count(), 0);
        assert_eq!(handler.pending_cleanup_count(), 1);
        let copied_root = pending_workspace(&handler, 0).root().to_owned();
        assert!(copied_root.is_dir());
        handler.close().unwrap();
        assert_eq!(handler.pending_cleanup_count(), 0);
        assert!(!copied_root.exists());
        assert_eq!(
            std::fs::read_to_string(project.path().join("a.py")).unwrap(),
            "value = 1\n"
        );
    }

    fn prepared_handler() -> (
        tempfile::TempDir,
        WorkspaceHandler,
        hoimin_core::CreateWorker,
    ) {
        let project = tempfile::tempdir().unwrap();
        std::fs::create_dir(project.path().join("pkg")).unwrap();
        std::fs::write(project.path().join("pkg/a.py"), b"original\n").unwrap();
        let root = Utf8Path::from_path(project.path()).unwrap().to_owned();
        let mut handler = WorkspaceHandler::new(root, Vec::new(), 1, CopyOptions::default());
        let completed = handler
            .handle_preflight(Preflight { id: EffectId(1) })
            .unwrap();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        handler
            .handle_create_worker(grant.create_worker(EffectId(2), 0).unwrap())
            .unwrap();
        let retry = grant.create_worker(EffectId(5), 0).unwrap();
        (project, handler, retry)
    }

    fn candidate(handler: &WorkspaceHandler) -> MutationCandidate {
        let worker = handler.worker(0).unwrap();
        let mut candidate = MutationCandidate {
            id: "candidate".into(),
            sequence: 1,
            path: "pkg/a.py".into(),
            span: ByteSpan {
                start: 0,
                length: 8,
            },
            original: "original".into(),
            replacement: "mutated!".into(),
            operator: "test".into(),
            line: 1,
            column: 0,
            symbol: None,
            file_hash: worker
                .manifest()
                .entry(Utf8Path::new("pkg/a.py"))
                .unwrap()
                .blake3
                .to_hex()
                .to_string(),
        };
        candidate.id = stable_mutant_id(&CandidateIdentity {
            schema_version: CANDIDATE_SCHEMA_VERSION,
            file_hash: candidate.file_hash.clone(),
            path: candidate.path.clone(),
            span: candidate.span,
            operator: candidate.operator.clone(),
            replacement: candidate.replacement.clone(),
        })
        .to_string();
        candidate
    }

    #[test]
    fn workspace_task_round_trips_worker_ownership_for_apply_and_reset() {
        let (_project, mut handler, _retry) = prepared_handler();
        let candidate = candidate(&handler);
        let apply = handler
            .prepare_apply_task(ApplyMutation {
                id: EffectId(3),
                worker: 0,
                candidate: candidate.clone(),
            })
            .unwrap();

        assert!(handler.worker(0).is_none());

        let event = handler.accept_task_completion(apply.execute()).unwrap();

        assert!(matches!(event, RunEvent::MutationApplied(_)));
        assert_eq!(
            handler.worker(0).unwrap().read("pkg/a.py").unwrap(),
            b"mutated!\n"
        );

        let reset = handler
            .prepare_reset_task(ResetWorker {
                id: EffectId(4),
                worker: 0,
            })
            .unwrap();
        assert!(handler.worker(0).is_none());

        let event = handler.accept_task_completion(reset.execute()).unwrap();

        assert!(matches!(event, RunEvent::WorkerReset(_)));
        assert_eq!(
            handler.worker(0).unwrap().read("pkg/a.py").unwrap(),
            b"original\n"
        );
        assert_eq!(handler.worker_count(), 1);
        assert_eq!(handler.pending_cleanup_count(), 0);
    }

    fn create_overdeep_tree(root: &Utf8Path) -> camino::Utf8PathBuf {
        let mut directory = cap_primitives::fs::open_ambient_dir(
            root.as_std_path(),
            cap_primitives::ambient_authority(),
        )
        .unwrap();
        let mut deepest = root.to_owned();
        for index in 0..=super::MAX_WORKER_TREE_DEPTH {
            let name = format!("d{index}");
            let path = std::path::Path::new(&name);
            cap_primitives::fs::create_dir(
                &directory,
                path,
                &cap_primitives::fs::DirOptions::new(),
            )
            .unwrap();
            directory = cap_primitives::fs::open_dir_nofollow(&directory, path).unwrap();
            deepest.push(name);
        }
        drop(directory);
        deepest
    }

    #[rstest::rstest]
    #[case::false_1(false)]
    #[case::true_2(true)]
    fn cleanup_retains_failed_slots_and_prioritizes_active_errors(#[case] effect: bool) {
        let project = tempfile::tempdir().unwrap();
        std::fs::write(project.path().join("a.py"), b"original\n").unwrap();
        let mut handler = WorkspaceHandler::new(
            Utf8Path::from_path(project.path()).unwrap().to_owned(),
            Vec::new(),
            2,
            CopyOptions::default(),
        );
        let completed = handler
            .handle_preflight(Preflight { id: EffectId(70) })
            .unwrap();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        for worker in [0, 1] {
            handler
                .handle_create_worker(
                    grant
                        .create_worker(EffectId(71 + u64::from(worker)), worker)
                        .unwrap(),
                )
                .unwrap();
        }
        let active_root = handler.worker(1).unwrap().root().to_owned();
        let pending = handler.take_active(0).unwrap();
        let pending_root = pending.root().to_owned();
        handler
            .workers
            .insert(0, WorkerSlot::PendingCleanup(pending));
        let pending_deepest = create_overdeep_tree(&pending_root);
        let active_deepest = create_overdeep_tree(&active_root);

        let message = if effect {
            handler
                .handle_cleanup(grant.cleanup(EffectId(73)))
                .unwrap_err()
                .failure
                .message()
        } else {
            handler.close().unwrap_err().to_string()
        };

        assert!(message.contains(active_root.as_str()), "{message}");
        assert!(!message.contains(pending_root.as_str()), "{message}");
        assert_eq!(handler.worker_count(), 1);
        assert_eq!(handler.pending_cleanup_count(), 1);
        assert_eq!(handler.materialized_worker_slots(), 2);
        assert_eq!(handler.observed_copy_bytes(), 18);
        std::fs::remove_dir(pending_deepest).unwrap();
        std::fs::remove_dir(active_deepest).unwrap();
        handler.handle_cleanup(grant.cleanup(EffectId(74))).unwrap();
        assert_eq!(handler.worker_count(), 0);
        assert_eq!(handler.pending_cleanup_count(), 0);
        assert_eq!(handler.materialized_worker_slots(), 0);
        assert_eq!(handler.observed_copy_bytes(), 0);
        assert!(!active_root.exists());
        assert!(!pending_root.exists());
    }

    #[test]
    fn reset_task_preserves_depth_error_and_pending_copy_accounting() {
        let (_project, mut handler, retry) = prepared_handler();
        let root = handler.worker(0).unwrap().root().to_owned();
        let deepest = create_overdeep_tree(&root);
        let task = handler
            .prepare_reset_task(ResetWorker {
                id: EffectId(51),
                worker: 0,
            })
            .unwrap();
        let completion = task.execute();

        assert_eq!(handler.worker_count(), 0);
        assert_eq!(handler.pending_cleanup_count(), 0);
        let RunEvent::EffectFailed(failed) = handler.accept_task_completion(completion).unwrap()
        else {
            panic!("deep reset must fail");
        };
        assert_eq!(failed.failure.code(), "workspace.path.depth");
        assert_eq!(handler.pending_cleanup_count(), 1);
        assert_eq!(handler.observed_copy_bytes(), 9);
        assert_eq!(handler.materialized_worker_slots(), 1);
        let expected = pending_workspace(&handler, 0)
            .manifest()
            .entry(Utf8Path::new("pkg/a.py"))
            .unwrap();
        assert_eq!(expected.size, 9);
        assert_eq!(expected.blake3, blake3::hash(b"original\n"));
        std::fs::remove_dir(deepest).unwrap();
        let task = handler.prepare_create_task(retry).unwrap();
        assert!(matches!(
            handler.accept_task_completion(task.execute()).unwrap(),
            RunEvent::WorkerCreated(_)
        ));
        assert!(!root.exists());
        assert_eq!(handler.pending_cleanup_count(), 0);
        assert_eq!(handler.worker_count(), 1);
        handler.close().unwrap();
    }

    #[rstest::rstest]
    #[case::false_1(false)]
    #[case::true_2(true)]
    fn failed_reset_releases_ownership_after_successful_discard_in_both_paths(#[case] owned: bool) {
        let (_project, mut handler, retry) = prepared_handler();
        let workspace = handler.worker(0).unwrap();
        let old_root = workspace.root().to_owned();
        let snapshot_file = workspace.snapshot.root.join("pkg/a.py");
        std::fs::remove_file(&snapshot_file).unwrap();
        let request = ResetWorker {
            id: EffectId(60),
            worker: 0,
        };

        let failed = if owned {
            let completion = handler.prepare_reset_task(request).unwrap().execute();
            let RunEvent::EffectFailed(failed) =
                handler.accept_task_completion(completion).unwrap()
            else {
                panic!("missing snapshot must fail reset");
            };
            failed
        } else {
            handler.handle_reset_worker(request).unwrap_err()
        };

        assert_eq!(failed.failure.code(), "workspace.restore");
        assert_eq!(handler.worker_count(), 0);
        assert_eq!(handler.pending_cleanup_count(), 0);
        assert_eq!(handler.materialized_worker_slots(), 0);
        assert_eq!(handler.observed_copy_bytes(), 0);
        assert!(!old_root.exists());
        std::fs::write(snapshot_file, b"original\n").unwrap();
        handler.handle_create_worker(retry).unwrap();
        assert_eq!(handler.worker_count(), 1);
        handler.close().unwrap();
    }

    #[rstest::rstest]
    #[case::false_1(false)]
    #[case::true_2(true)]
    fn janitor_transfer_retains_active_and_pending_managed_directories(#[case] pending: bool) {
        let project = tempfile::tempdir().unwrap();
        std::fs::write(project.path().join("a.py"), b"original\n").unwrap();
        let managed_parent = tempfile::tempdir().unwrap();
        let coordinator = super::ManagedRootCoordinator::open(
            Utf8Path::from_path(managed_parent.path()).unwrap(),
        )
        .unwrap();

        let managed_root = std::sync::Arc::new(
            super::ManagedRunRoot::create(&coordinator, super::OwnerKind::PublicExecution).unwrap(),
        );
        let mut handler = WorkspaceHandler::new(
            Utf8Path::from_path(project.path()).unwrap().to_owned(),
            Vec::new(),
            1,
            CopyOptions::default(),
        )
        .with_managed_root(managed_root);
        if pending {
            handler = handler.with_import_roots(vec!["missing".into()]);
        }
        let completed = handler
            .handle_preflight(Preflight { id: EffectId(61) })
            .unwrap();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        let created = handler.handle_create_worker(grant.create_worker(EffectId(62), 0).unwrap());

        assert_eq!(created.is_err(), pending);
        let root = if pending {
            pending_workspace(&handler, 0).root().to_owned()
        } else {
            handler.worker(0).unwrap().root().to_owned()
        };

        handler.retain_workers_for_janitor();
        drop(handler);

        assert_eq!(std::fs::read(root.join("a.py")).unwrap(), b"original\n");
    }

    #[cfg(windows)]
    #[test]
    fn reset_task_retains_failed_discard_and_retry_releases_old_workspace() {
        use std::os::windows::fs::OpenOptionsExt;
        let (_project, mut handler, retry) = prepared_handler();
        let old_root = handler.worker(0).unwrap().root().to_owned();
        let locked = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .share_mode(0)
            .open(old_root.join("pkg/a.py"))
            .unwrap();
        let task = handler
            .prepare_reset_task(ResetWorker {
                id: EffectId(41),
                worker: 0,
            })
            .unwrap();

        assert_eq!(handler.worker_count(), 0);
        let completion = task.execute();
        assert_eq!(handler.pending_cleanup_count(), 0);
        let RunEvent::EffectFailed(failed) = handler.accept_task_completion(completion).unwrap()
        else {
            panic!("locked reset must fail");
        };
        assert!(
            matches!(failed.failure, hoimin_core::EffectFailure::WorkspaceRestore { ref message, .. } if message.contains("discard cleanup failed"))
        );
        assert_eq!(handler.pending_cleanup_count(), 1);
        assert_eq!(handler.observed_copy_bytes(), 9);
        assert_eq!(handler.materialized_worker_slots(), 1);
        let blocked = handler.prepare_create_task(retry.clone()).unwrap();
        assert!(matches!(
            handler.accept_task_completion(blocked.execute()).unwrap(),
            RunEvent::EffectFailed(_)
        ));
        assert_eq!(handler.pending_cleanup_count(), 1);
        assert!(old_root.exists());
        drop(locked);
        let task = handler.prepare_create_task(retry).unwrap();
        assert!(matches!(
            handler.accept_task_completion(task.execute()).unwrap(),
            RunEvent::WorkerCreated(_)
        ));
        assert_eq!(handler.pending_cleanup_count(), 0);
        assert_eq!(handler.worker_count(), 1);
        assert!(!old_root.exists());
        handler.close().unwrap();
    }

    #[rstest::rstest]
    #[case::false_1(false)]
    #[case::true_2(true)]
    fn foreign_create_grant_preserves_pending_workspace_in_both_paths(#[case] owned: bool) {
        let (_project, mut handler, retry) = prepared_handler();
        let (_foreign_project, mut foreign, _foreign_retry) = prepared_handler();
        foreign.close().unwrap();
        let completed = foreign
            .handle_preflight(Preflight { id: EffectId(999) })
            .unwrap();
        let mut foreign_ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: 9,
            processes: 1,
        });
        let foreign_grant = reserve_workspace_copy(&mut foreign_ledger, &completed).unwrap();
        let foreign_request = foreign_grant.create_worker(EffectId(998), 0).unwrap();
        let pending = handler.take_active(0).unwrap();
        let old_root = pending.root().to_owned();
        handler
            .workers
            .insert(0, WorkerSlot::PendingCleanup(pending));
        let failed = if owned {
            let task = handler.prepare_create_task(foreign_request).unwrap();

            assert_eq!(handler.pending_cleanup_count(), 0);
            let completion = task.execute();
            assert!(old_root.join("pkg/a.py").is_file());
            let RunEvent::EffectFailed(failed) =
                handler.accept_task_completion(completion).unwrap()
            else {
                panic!("foreign grant must fail");
            };
            failed
        } else {
            handler.handle_create_worker(foreign_request).unwrap_err()
        };
        assert_eq!(failed.failure.code(), "workspace.preflight.mismatch");
        assert_eq!(handler.worker_count(), 0);
        assert_eq!(handler.pending_cleanup_count(), 1);
        assert_eq!(
            std::fs::read(old_root.join("pkg/a.py")).unwrap(),
            b"original\n"
        );
        assert_eq!(handler.observed_copy_bytes(), 9);
        assert_eq!(handler.materialized_worker_slots(), 1);
        if owned {
            let task = handler.prepare_create_task(retry).unwrap();
            assert!(matches!(
                handler.accept_task_completion(task.execute()).unwrap(),
                RunEvent::WorkerCreated(_)
            ));
        } else {
            handler.handle_create_worker(retry).unwrap();
        }
        assert!(!old_root.exists());
        assert_eq!(handler.worker_count(), 1);
        assert_eq!(handler.pending_cleanup_count(), 0);
        foreign.close().unwrap();
        handler.close().unwrap();
    }

    fn apply_request(
        handler: &mut WorkspaceHandler,
        request: ApplyMutation,
        owned: bool,
    ) -> Result<hoimin_core::MutationApplied, hoimin_core::EffectFailed> {
        if owned {
            let task = handler.prepare_apply_task(request)?;
            match handler.accept_task_completion(task.execute())? {
                RunEvent::MutationApplied(applied) => Ok(applied),
                RunEvent::EffectFailed(failed) => Err(failed),
                event => panic!("unexpected apply completion: {event:?}"),
            }
        } else {
            handler.handle_apply_mutation(request)
        }
    }

    #[rstest::rstest]
    #[case::false_1(false)]
    #[case::true_2(true)]
    fn apply_uses_request_candidate_in_both_paths(#[case] owned: bool) {
        let (project, mut handler, _retry) = prepared_handler();
        let worker_root = handler.worker(0).unwrap().root().to_owned();
        let request = ApplyMutation {
            id: EffectId(31),
            worker: 0,
            candidate: candidate(&handler),
        };

        let applied = apply_request(&mut handler, request, owned).unwrap();

        assert_eq!(applied.id, EffectId(31));
        assert_eq!(applied.worker, 0);
        assert_eq!(
            std::fs::read(worker_root.join("pkg/a.py")).unwrap(),
            b"mutated!\n"
        );
        assert_eq!(
            std::fs::read(project.path().join("pkg/a.py")).unwrap(),
            b"original\n"
        );
        assert_eq!(handler.worker(0).unwrap().root(), worker_root);
        assert_eq!(handler.worker_count(), 1);
        assert_eq!(handler.pending_cleanup_count(), 0);
        handler.close().unwrap();
    }

    #[test]
    fn managed_mutation_checks_owned_capacity_before_writing_replacement() {
        use std::sync::Arc;

        use super::{
            DiskWriteBudget, ManagedRootCoordinator, ManagedRunRoot, OwnerKind,
            measure_managed_roots,
        };

        let project = tempfile::tempdir().unwrap();
        std::fs::create_dir(project.path().join("pkg")).unwrap();
        std::fs::write(project.path().join("pkg/a.py"), b"original\n").unwrap();
        let parent = tempfile::tempdir().unwrap();
        let coordinator =
            ManagedRootCoordinator::open(Utf8Path::from_path(parent.path()).unwrap()).unwrap();
        let execution =
            Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicExecution).unwrap());
        let delivery =
            Arc::new(ManagedRunRoot::create(&coordinator, OwnerKind::PublicDelivery).unwrap());
        let roots = [Arc::clone(&execution), Arc::clone(&delivery)];
        let capacity = 2048;
        let budget = DiskWriteBudget::for_managed_roots(
            hoimin_core::DiskPolicy {
                max_owned_bytes: capacity.try_into().unwrap(),
                min_free_bytes: std::num::NonZeroU64::MIN,
            },
            roots.clone(),
        );
        let mut handler = WorkspaceHandler::new(
            Utf8Path::from_path(project.path()).unwrap().to_owned(),
            Vec::new(),
            1,
            CopyOptions::default(),
        )
        .with_managed_root(execution)
        .with_copy_disk_budget(Arc::new(budget));
        let completed = handler
            .handle_preflight(Preflight { id: EffectId(1) })
            .unwrap();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        handler
            .handle_create_worker(grant.create_worker(EffectId(2), 0).unwrap())
            .unwrap();
        let observed = measure_managed_roots(&roots).unwrap().owned_bytes;
        let filler = usize::try_from(capacity - observed - 1).unwrap();
        std::fs::write(delivery.path().join("late-file"), vec![0; filler]).unwrap();
        let mut candidate = candidate(&handler);
        candidate.replacement = "original_but_longer".into();
        candidate.id = stable_mutant_id(&CandidateIdentity {
            schema_version: CANDIDATE_SCHEMA_VERSION,
            file_hash: candidate.file_hash.clone(),
            path: candidate.path.clone(),
            span: candidate.span,
            operator: candidate.operator.clone(),
            replacement: candidate.replacement.clone(),
        })
        .to_string();

        let error = apply_request(
            &mut handler,
            ApplyMutation {
                id: EffectId(3),
                worker: 0,
                candidate,
            },
            true,
        )
        .unwrap_err();
        assert_eq!(error.failure.code(), hoimin_core::WORKSPACE_SIZE_EXCEEDED);
        assert!(measure_managed_roots(&roots).unwrap().owned_bytes < capacity);
        handler.close().unwrap();
    }

    #[rstest::rstest]
    #[case::false_1(false)]
    #[case::true_2(true)]
    fn apply_rejects_invalid_request_candidate_and_retains_worker_in_both_paths(
        #[case] owned: bool,
    ) {
        let (project, mut handler, _retry) = prepared_handler();
        let worker_root = handler.worker(0).unwrap().root().to_owned();
        let mut invalid = candidate(&handler);
        invalid.original = "invalid!".into();
        let request = ApplyMutation {
            id: EffectId(32),
            worker: 0,
            candidate: invalid,
        };

        let failed = apply_request(&mut handler, request, owned).unwrap_err();

        assert_eq!(failed.id, EffectId(32));
        assert!(matches!(
            failed.failure,
            hoimin_core::EffectFailure::InvalidMutation { code, path, .. }
                if code == "workspace.mutation.invalid" && path == "pkg/a.py"
        ));
        assert_eq!(
            std::fs::read(worker_root.join("pkg/a.py")).unwrap(),
            b"original\n"
        );
        assert_eq!(
            std::fs::read(project.path().join("pkg/a.py")).unwrap(),
            b"original\n"
        );
        assert_eq!(handler.worker(0).unwrap().root(), worker_root);
        assert_eq!(handler.worker_count(), 1);
        assert_eq!(handler.pending_cleanup_count(), 0);
        handler.close().unwrap();
    }

    // Rejecting a completion must preserve the first owner regardless of either classification.
    #[rstest::rstest]
    #[case::false_false_1(false, false)]
    #[case::true_true_2(true, true)]
    #[case::true_false_3(true, false)]
    #[case::false_true_4(false, true)]
    fn duplicate_workspace_task_completion_preserves_the_registered_worker(
        #[case] registered_pending: bool,
        #[case] returned_pending: bool,
    ) {
        let (_project, mut handler, _retry) = prepared_handler();
        let candidate = candidate(&handler);
        let task = handler
            .prepare_apply_task(ApplyMutation {
                id: EffectId(3),
                worker: 0,
                candidate,
            })
            .unwrap();
        let mut completion = task.execute();
        if returned_pending {
            let WorkspaceOwnership::Active(worker, workspace) = completion.ownership else {
                panic!("apply must return active ownership");
            };
            completion.ownership = WorkspaceOwnership::PendingCleanup(worker, workspace);
        }
        let (_other_project, mut other, _other_retry) = prepared_handler();
        let registered = other.take_active(0).unwrap();
        let registered_root = registered.root().to_owned();
        if registered_pending {
            handler
                .workers
                .insert(0, WorkerSlot::PendingCleanup(registered));
        } else {
            handler.workers.insert(0, WorkerSlot::Active(registered));
        }

        let result = handler.accept_task_completion(completion);

        assert!(
            result.is_err(),
            "duplicate must fail: registered_pending={registered_pending}, returned_pending={returned_pending}"
        );
        assert_eq!(result.unwrap_err().failure.code(), "shell.blocking_io");
        assert_eq!(handler.worker_count(), usize::from(!registered_pending));
        assert_eq!(
            handler.pending_cleanup_count(),
            usize::from(registered_pending)
        );
        let registered = if registered_pending {
            pending_workspace(&handler, 0)
        } else {
            handler.worker(0).unwrap()
        };
        assert_eq!(registered.root(), registered_root);
        assert_eq!(
            std::fs::read(registered_root.join("pkg/a.py")).unwrap(),
            b"original\n"
        );
        handler.close().unwrap();
        assert!(!registered_root.exists());
    }

    // A pending worker must never be consumed by active-only operations, even across retries.
    proptest::proptest! {
        #![proptest_config(proptest::test_runner::Config::with_cases(32))]
        #[test]
        fn pending_ownership_survives_rejected_active_operations(
            operations in proptest::collection::vec(0_u8..7, 1..16),
        ) {
            let (_project, mut handler, _retry) = prepared_handler();
            let candidate = candidate(&handler);
            let pending = handler.take_active(0).unwrap();
            let root = pending.root().to_owned();
            handler.workers.insert(0, WorkerSlot::PendingCleanup(pending));

            for operation in operations {
                match operation {
                    0 => { prop_assert!(handler.worker(0).is_none()); }
                    1 => { prop_assert!(handler.worker_mut(0).is_none()); }
                    2 => { prop_assert!(handler.command_environment(0, &std::collections::BTreeMap::new()).is_err()); }
                    3 => {

                        let result = handler.prepare_apply_task(ApplyMutation {
                            id: EffectId(40), worker: 0, candidate: candidate.clone(),
                        });

                        prop_assert!(result.is_err());
                    }
                    4 => {

                        let result = handler.prepare_reset_task(ResetWorker { id: EffectId(41), worker: 0 });

                        prop_assert!(result.is_err());
                    }
                    5 => {

                        let result = handler.handle_reset_worker(ResetWorker { id: EffectId(42), worker: 0 });

                        prop_assert!(result.is_err());
                    }
                    _ => {

                        let result = handler.handle_apply_mutation(ApplyMutation {
                            id: EffectId(43), worker: 0, candidate: candidate.clone(),
                        });

                        prop_assert!(result.is_err());
                    }
                }
                prop_assert_eq!(handler.worker_count(), 0);
                prop_assert_eq!(handler.pending_cleanup_count(), 1);
                prop_assert_eq!(handler.materialized_worker_slots(), 1);
                prop_assert_eq!(handler.observed_copy_bytes(), 9);
                prop_assert_eq!(std::fs::read(root.join("pkg/a.py")).unwrap(), b"original\n");
            }
            handler.close().unwrap();
            prop_assert!(!root.exists());
        }
    }

    #[rstest::rstest]
    #[case::false_1(false)]
    #[case::true_2(true)]
    fn verify_completions_do_not_transfer_worker_ownership(#[case] changed: bool) {
        let (project, mut handler, _retry) = prepared_handler();
        let root = handler.worker(0).unwrap().root().to_owned();
        if changed {
            std::fs::write(project.path().join("pkg/a.py"), b"changed!\n").unwrap();
        }
        let task = handler
            .prepare_verify_task(hoimin_core::VerifyOriginals {
                id: EffectId(50),
                checkpoint: hoimin_core::IntegrityCheckpoint::PostMaterialization,
            })
            .unwrap();

        let event = handler.accept_task_completion(task.execute()).unwrap();

        assert_eq!(matches!(event, RunEvent::EffectFailed(_)), changed);
        assert_eq!(handler.worker(0).unwrap().root(), root);
        assert_eq!(handler.worker_count(), 1);
        assert_eq!(handler.pending_cleanup_count(), 0);
        assert_eq!(handler.materialized_worker_slots(), 1);
        handler.close().unwrap();
    }

    #[test]
    fn create_task_drops_a_cleaned_pending_worker_before_replacement() {
        let (_project, mut handler, retry) = prepared_handler();
        let pending = handler.take_active(0).unwrap();
        let old_root = pending.root().to_owned();
        handler
            .workers
            .insert(0, WorkerSlot::PendingCleanup(pending));
        let task = handler.prepare_create_task(retry).unwrap();

        let event = handler.accept_task_completion(task.execute()).unwrap();

        assert!(matches!(event, RunEvent::WorkerCreated(_)));
        assert_eq!(handler.worker_count(), 1);
        assert_eq!(handler.pending_cleanup_count(), 0);
        assert_ne!(handler.worker(0).unwrap().root(), old_root);
        assert!(!old_root.exists());
    }

    #[cfg(windows)]
    #[test]
    fn dropping_a_managed_worker_closes_its_root_before_releasing_child_lifetime() {
        let project = tempfile::tempdir().unwrap();
        std::fs::create_dir(project.path().join("pkg")).unwrap();
        std::fs::write(project.path().join("pkg/a.py"), b"original\n").unwrap();
        let project_root = Utf8Path::from_path(project.path()).unwrap().to_owned();
        let managed_parent = tempfile::tempdir().unwrap();
        let managed_parent_path = Utf8Path::from_path(managed_parent.path()).unwrap();
        let coordinator = super::ManagedRootCoordinator::open(managed_parent_path).unwrap();
        let managed_root = std::sync::Arc::new(
            super::ManagedRunRoot::create(&coordinator, super::OwnerKind::PublicExecution).unwrap(),
        );
        let mut handler =
            WorkspaceHandler::new(project_root, Vec::new(), 1, CopyOptions::default())
                .with_managed_root(std::sync::Arc::clone(&managed_root));
        let completed = handler
            .handle_preflight(Preflight { id: EffectId(1) })
            .unwrap();
        let mut ledger = BudgetLedger::new(RunBudgets {
            memory: 1,
            copy: completed.aggregate_logical_bytes,
            processes: 1,
        });
        let grant = reserve_workspace_copy(&mut ledger, &completed).unwrap();
        handler
            .handle_create_worker(grant.create_worker(EffectId(2), 0).unwrap())
            .unwrap();
        let mut worker = handler.take_active(0).unwrap();
        let super::OwnedWorkspaceDirectory::Managed(child) = &mut worker.temp else {
            panic!("managed root must create a managed worker");
        };
        let (published, release) = child.pause_after_quiescence_for_test();

        let replacement_snapshot = tempfile::tempdir().unwrap();
        let replacement_root = Utf8Path::from_path(replacement_snapshot.path())
            .unwrap()
            .to_owned();
        let original_snapshot = std::mem::replace(
            &mut worker.snapshot,
            std::sync::Arc::new(super::DiskSnapshot {
                reader: super::WorkerRoot::open(replacement_root.clone()).unwrap(),
                _owner: replacement_snapshot.into(),
                root: replacement_root,
                files: std::collections::BTreeMap::new(),
            }),
        );
        drop(handler);
        drop(original_snapshot);
        let drop_thread = std::thread::spawn(move || drop(worker));

        published.wait();
        let during_drop = managed_root.cleanup(std::time::Duration::from_secs(5));
        release.wait();
        drop_thread.join().unwrap();
        let cleanup = managed_root.cleanup(std::time::Duration::from_secs(5));

        assert_eq!(
            cleanup.disposition.report_status(),
            hoimin_core::DiskCleanupStatus::Clean,
            "test cleanup did not recover: {cleanup:?}"
        );

        assert_eq!(
            during_drop.disposition.report_status(),
            hoimin_core::DiskCleanupStatus::Clean,
            "worker root outlived its managed-child lifetime: {during_drop:?}"
        );
    }
}
