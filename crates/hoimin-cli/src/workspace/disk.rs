//! Bounded disk measurement for Hoimin-owned workspace roots.

use std::collections::BTreeMap;
#[cfg(unix)]
use std::collections::BTreeSet;
use std::io;
use std::num::NonZeroU64;
use std::sync::{Arc, Mutex, mpsc};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use camino::{Utf8Path, Utf8PathBuf};

const MAX_TREE_ENTRIES: usize = 250_000;
const MAX_TREE_DEPTH: usize = 128;
const MAX_SCAN_DURATION: Duration = Duration::from_secs(5);

#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd)]
pub(crate) struct FilesystemKey(pub(crate) u64);

#[derive(Debug)]
pub(crate) struct RootCapability {
    pub(crate) dir: cap_std::fs::Dir,
    pub(crate) display_path: Utf8PathBuf,
}

impl RootCapability {
    #[cfg(all(test, unix))]
    pub(crate) fn open(path: &Utf8Path) -> io::Result<Self> {
        let dir = cap_std::fs::Dir::open_ambient_dir(path, cap_std::ambient_authority())?;
        Ok(Self {
            dir,
            display_path: path.to_owned(),
        })
    }

    #[cfg(all(test, windows))]
    pub(crate) fn open(path: &Utf8Path) -> io::Result<Self> {
        Ok(Self {
            dir: open_windows_meter_root(path, None)?,
            display_path: path.to_owned(),
        })
    }

    #[cfg(unix)]
    pub(crate) fn from_dir(dir: &cap_std::fs::Dir, display_path: Utf8PathBuf) -> io::Result<Self> {
        Ok(Self {
            dir: dir.try_clone()?,
            display_path,
        })
    }

    #[cfg(windows)]
    pub(crate) fn from_dir(dir: &cap_std::fs::Dir, display_path: Utf8PathBuf) -> io::Result<Self> {
        Ok(Self {
            dir: dir.try_clone()?,
            display_path,
        })
    }
}

pub(crate) trait AvailableSpace: Send + Sync {
    fn available(&self, root: &RootCapability) -> io::Result<u64>;
    fn filesystem_key(&self, root: &RootCapability) -> io::Result<FilesystemKey>;
}

#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct SystemAvailableSpace;

#[cfg(unix)]
impl SystemAvailableSpace {
    fn filesystem_at(file: &std::fs::File) -> io::Result<FilesystemKey> {
        use std::os::unix::fs::MetadataExt;
        file.metadata()
            .map(|metadata| FilesystemKey(metadata.dev()))
    }

    pub(super) fn available_at(file: &std::fs::File) -> io::Result<u64> {
        use std::mem::MaybeUninit;
        use std::os::fd::AsRawFd;

        let mut value = MaybeUninit::<libc::statvfs>::uninit();
        // SAFETY: value is a writable statvfs buffer and file remains open for this call.
        if unsafe { libc::fstatvfs(file.as_raw_fd(), value.as_mut_ptr()) } != 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: fstatvfs succeeded and initialized the entire structure.
        let value = unsafe { value.assume_init() };
        let available_blocks = statvfs_value_to_u64(value.f_bavail);
        let fragment_size = statvfs_value_to_u64(value.f_frsize);
        available_blocks
            .checked_mul(fragment_size)
            .ok_or_else(|| io::Error::other("available-space overflow"))
    }
}

#[cfg(unix)]
impl AvailableSpace for SystemAvailableSpace {
    fn available(&self, root: &RootCapability) -> io::Result<u64> {
        Self::available_at(&root.dir.try_clone()?.into_std_file())
    }

    fn filesystem_key(&self, root: &RootCapability) -> io::Result<FilesystemKey> {
        use cap_fs_ext::MetadataExt;

        root.dir
            .metadata(".")
            .map(|metadata| FilesystemKey(metadata.dev()))
    }
}

#[cfg(unix)]
#[allow(
    clippy::useless_conversion,
    reason = "libc statvfs fields vary between Unix ABIs"
)]
fn statvfs_value_to_u64<T: Into<u64>>(value: T) -> u64 {
    value.into()
}

#[cfg(windows)]
impl SystemAvailableSpace {
    fn filesystem_at(file: &std::fs::File) -> io::Result<FilesystemKey> {
        super::root::windows::file_identity_io(file).map(|(volume, _)| FilesystemKey(volume))
    }

    pub(super) fn available_at(file: &std::fs::File) -> io::Result<u64> {
        use std::os::windows::io::AsRawHandle;

        use windows_sys::Win32::Storage::FileSystem::{
            GetDiskFreeSpaceExW, GetFinalPathNameByHandleW, GetVolumeInformationW,
            GetVolumeNameForVolumeMountPointW, GetVolumePathNameW,
        };

        let expected_volume = super::root::windows::file_identity_io(file)?.0;
        let handle = file.as_raw_handle();
        // SAFETY: a null buffer with zero length requests the required UTF-16 length.
        let required = unsafe { GetFinalPathNameByHandleW(handle, std::ptr::null_mut(), 0, 0) };
        if required == 0 {
            return Err(io::Error::last_os_error());
        }
        let capacity = required
            .checked_add(1)
            .and_then(|value| usize::try_from(value).ok())
            .ok_or_else(|| io::Error::other("final path length overflow"))?;
        let mut final_path = vec![0_u16; capacity];
        // SAFETY: final_path is writable for its declared capacity and handle remains open.
        let written =
            unsafe { GetFinalPathNameByHandleW(handle, final_path.as_mut_ptr(), required + 1, 0) };
        if written == 0 || written > required {
            return Err(io::Error::last_os_error());
        }
        final_path.truncate(
            usize::try_from(written).map_err(|_| io::Error::other("final path overflow"))?,
        );
        final_path.push(0);
        let mut volume_path = vec![0_u16; 32_768];
        // SAFETY: both UTF-16 buffers are NUL-terminated/writable for their declared lengths.
        if unsafe {
            GetVolumePathNameW(
                final_path.as_ptr(),
                volume_path.as_mut_ptr(),
                u32::try_from(volume_path.len()).expect("fixed Windows path capacity"),
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        let mut volume_name = [0_u16; 128];
        // SAFETY: volume_path is NUL-terminated and volume_name is writable.
        if unsafe {
            GetVolumeNameForVolumeMountPointW(
                volume_path.as_ptr(),
                volume_name.as_mut_ptr(),
                u32::try_from(volume_name.len()).expect("fixed volume-name capacity"),
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        let volume_serial = |path: *const u16| -> io::Result<u64> {
            let mut serial = 0_u32;
            // SAFETY: path is a NUL-terminated volume GUID and serial is writable.
            if unsafe {
                GetVolumeInformationW(
                    path,
                    std::ptr::null_mut(),
                    0,
                    &raw mut serial,
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    0,
                )
            } == 0
            {
                Err(io::Error::last_os_error())
            } else {
                Ok(u64::from(serial))
            }
        };
        if volume_serial(volume_name.as_ptr())? != expected_volume {
            return Err(io::Error::other(
                "capacity volume does not match the open managed-root handle",
            ));
        }
        let mut available = 0_u64;
        // SAFETY: volume_name is a NUL-terminated volume GUID and output is writable.
        if unsafe {
            GetDiskFreeSpaceExW(
                volume_name.as_ptr(),
                &raw mut available,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        if volume_serial(volume_name.as_ptr())? != expected_volume {
            return Err(io::Error::other(
                "capacity volume identity changed during the query",
            ));
        }
        Ok(available)
    }
}

#[cfg(windows)]
impl AvailableSpace for SystemAvailableSpace {
    fn available(&self, root: &RootCapability) -> io::Result<u64> {
        Self::available_at(&root.dir.try_clone()?.into_std_file())
    }

    fn filesystem_key(&self, root: &RootCapability) -> io::Result<FilesystemKey> {
        let file = root.dir.try_clone()?.into_std_file();
        super::root::windows::file_identity_io(&file).map(|(volume, _)| FilesystemKey(volume))
    }
}

#[derive(Clone, Copy, Debug)]
pub(super) struct CopySpace {
    pub(super) available: u64,
    pub(super) reserve: NonZeroU64,
}

impl CopySpace {
    pub(super) fn check(self, additional: u64) -> Result<(), super::WorkspaceError> {
        let reserve = self.reserve.get();
        if self
            .available
            .checked_sub(additional)
            .is_some_and(|free| free > reserve)
        {
            Ok(())
        } else {
            Err(super::WorkspaceError::CopyFilesystemReserve {
                available: self.available,
                reserve,
                additional,
            })
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct MeterReading {
    pub(crate) owned_bytes: u64,
    pub(crate) available_by_filesystem: BTreeMap<FilesystemKey, u64>,
    pub(crate) conservative_entries: bool,
    pub(crate) elapsed: Duration,
}

#[derive(Debug)]
pub(crate) struct DiskMeter<S> {
    roots: Vec<RootCapability>,
    space: S,
}

#[derive(Clone, Copy, Debug)]
pub(crate) struct OwnedCopySpace {
    owned: u64,
    limit: u64,
}

impl OwnedCopySpace {
    pub(crate) fn check(self, additional: u64) -> Result<u64, super::WorkspaceError> {
        let planned = self.owned.saturating_add(additional);
        if planned < self.limit {
            Ok(planned)
        } else {
            Err(super::WorkspaceError::OwnedWorkspaceLimit {
                planned,
                limit: self.limit,
            })
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub(crate) struct RunRootMarkerBudget {
    owned: OwnedCopySpace,
    reserve: NonZeroU64,
}

impl RunRootMarkerBudget {
    pub(super) fn unoccupied(policy: hoimin_core::DiskPolicy) -> Self {
        Self::from_owned(0, policy)
    }

    fn from_owned(owned: u64, policy: hoimin_core::DiskPolicy) -> Self {
        Self {
            owned: OwnedCopySpace {
                owned,
                limit: policy.max_owned_bytes.get(),
            },
            reserve: policy.min_free_bytes,
        }
    }

    pub(crate) fn measure(
        output: &RootCapability,
        policy: hoimin_core::DiskPolicy,
    ) -> Result<Self, super::WorkspaceError> {
        let mut state = WalkState::default();
        crate::io_faults::checked_io!(
            "root.markers.owned",
            measure_owned_tree(output, Instant::now(), &mut state)
        )
        .map_err(|error| {
            super::WorkspaceError::io("measure owned output bytes", &output.display_path, error)
        })?;
        Ok(Self::from_owned(state.owned_bytes, policy))
    }

    pub(super) fn pair_bytes(json_bytes: u64) -> u64 {
        // The lease and heartbeat each append one newline to the same JSON.
        json_bytes.saturating_add(1).saturating_mul(2)
    }

    #[cfg(test)]
    pub(super) fn check(
        self,
        json_bytes: u64,
        available: impl FnOnce() -> Result<u64, super::WorkspaceError>,
    ) -> Result<(), super::WorkspaceError> {
        self.check_growth(Self::pair_bytes(json_bytes), available)
    }

    pub(super) fn check_growth(
        self,
        additional: u64,
        available: impl FnOnce() -> Result<u64, super::WorkspaceError>,
    ) -> Result<(), super::WorkspaceError> {
        self.owned.check(additional)?;
        CopySpace {
            available: available()?,
            reserve: self.reserve,
        }
        .check(additional)
    }
}

/// Bounds the owned bytes added by the serial writes of one trial.
#[derive(Debug)]
pub(crate) struct OwnedWriteBudget {
    limit: NonZeroU64,
    upper_owned: Mutex<u64>,
    meter: DiskMeter<SystemAvailableSpace>,
}

impl OwnedWriteBudget {
    pub(crate) fn new(
        limit: NonZeroU64,
        sampled_owned: u64,
        meter: DiskMeter<SystemAvailableSpace>,
    ) -> Self {
        Self {
            limit,
            upper_owned: Mutex::new(sampled_owned),
            meter,
        }
    }

    pub(super) fn admit(&self, path: &Utf8Path, bytes: u64) -> Result<(), super::WorkspaceError> {
        let mut upper_owned = self
            .upper_owned
            .lock()
            .map_err(|_| super::WorkspaceError::StatePoisoned)?;
        *upper_owned = admit_owned_write(self.limit.get(), *upper_owned, bytes, || {
            crate::io_faults::checked_io!("workspace.write.owned.measure", self.meter.measure())
                .map(|reading| reading.owned_bytes)
                .map_err(|error| {
                    super::WorkspaceError::io("measure owned bytes before write", path, error)
                })
        })?;
        Ok(())
    }
}

#[derive(Debug)]
pub(crate) struct DiskWriteBudget {
    policy: hoimin_core::DiskPolicy,
    meter: WriteBudgetMeter,
    refresh_on_first_write: bool,
    state: Mutex<DiskWriteClaims>,
    unused_reservations: Mutex<Vec<(FilesystemKey, WriteBytes)>>,
}

#[derive(Debug)]
enum WriteBudgetMeter {
    Capabilities(DiskMeter<SystemAvailableSpace>),
    ManagedRoots([Arc<super::ManagedRunRoot>; 2]),
}

impl WriteBudgetMeter {
    fn measure(&self) -> io::Result<MeterReading> {
        match self {
            Self::Capabilities(meter) => meter.measure(),
            Self::ManagedRoots(roots) => measure_managed_roots(roots),
        }
    }
}

#[derive(Debug, Default)]
struct DiskWriteClaims {
    upper_owned: u64,
    pending: u64,
    external_staged: u64,
    pending_by_filesystem: BTreeMap<FilesystemKey, u64>,
}

impl DiskWriteClaims {
    fn measured_with_claims(&self, owned_bytes: u64) -> u64 {
        owned_bytes
            .saturating_add(self.pending)
            .saturating_add(self.external_staged)
    }

    fn release_pending(&mut self, filesystem: FilesystemKey, bytes: WriteBytes) {
        self.pending -= bytes.owned;
        if bytes.filesystem != 0 {
            let remaining = self
                .pending_by_filesystem
                .get_mut(&filesystem)
                .expect("an admitted write has a pending filesystem charge");
            *remaining -= bytes.filesystem;
            if *remaining == 0 {
                self.pending_by_filesystem.remove(&filesystem);
            }
        }
    }
}

#[must_use]
#[derive(Debug)]
pub(crate) struct DiskWriteReservation(Option<DiskWriteClaim>);

impl DiskWriteReservation {
    /// Assume responsibility for the charge immediately before the first possible write.
    pub(crate) fn begin_write(mut self) -> DiskWriteClaim {
        self.0.take().expect("unused reservation owns its charge")
    }
}

impl Drop for DiskWriteReservation {
    fn drop(&mut self) {
        if let Some(claim) = self.0.take()
            && !claim.bytes.is_empty()
            && let Ok(mut unused) = claim.budget.unused_reservations.lock()
        {
            // Dropping an async reservation must avoid the accounting lock held during disk I/O.
            unused.push((claim.filesystem, claim.bytes));
        }
    }
}

#[derive(Debug)]
pub(crate) struct DiskWriteClaim {
    budget: Arc<DiskWriteBudget>,
    filesystem: FilesystemKey,
    bytes: WriteBytes,
}

#[derive(Clone, Copy, Debug)]
struct WriteBytes {
    owned: u64,
    filesystem: u64,
}

impl WriteBytes {
    fn is_empty(self) -> bool {
        self.owned == 0 && self.filesystem == 0
    }
}

impl DiskWriteBudget {
    #[cfg(test)]
    pub(crate) fn external_staged_for_test(&self) -> u64 {
        self.state.lock().unwrap().external_staged
    }

    pub(crate) fn new(
        policy: hoimin_core::DiskPolicy,
        sampled_owned: Option<u64>,
        meter: DiskMeter<SystemAvailableSpace>,
    ) -> Self {
        Self::with_meter(policy, sampled_owned, WriteBudgetMeter::Capabilities(meter))
    }

    fn with_meter(
        policy: hoimin_core::DiskPolicy,
        sampled_owned: Option<u64>,
        meter: WriteBudgetMeter,
    ) -> Self {
        Self {
            policy,
            meter,
            refresh_on_first_write: sampled_owned.is_none(),
            state: Mutex::new(DiskWriteClaims {
                upper_owned: sampled_owned.unwrap_or(policy.max_owned_bytes.get()),
                ..DiskWriteClaims::default()
            }),
            unused_reservations: Mutex::default(),
        }
    }

    pub(crate) fn for_managed_roots(
        policy: hoimin_core::DiskPolicy,
        roots: [Arc<super::ManagedRunRoot>; 2],
    ) -> Self {
        Self::with_meter(policy, None, WriteBudgetMeter::ManagedRoots(roots))
    }

    pub(super) const fn policy(&self) -> hoimin_core::DiskPolicy {
        self.policy
    }

    fn reconcile_unused(&self, state: &mut DiskWriteClaims) -> Result<(), super::WorkspaceError> {
        let mut unused = self
            .unused_reservations
            .lock()
            .map_err(|_| super::WorkspaceError::StatePoisoned)?;
        for (filesystem, bytes) in unused.drain(..) {
            state.upper_owned -= bytes.owned;
            state.release_pending(filesystem, bytes);
        }
        Ok(())
    }

    pub(super) fn measure_owned_copy_space(
        &self,
        path: &Utf8Path,
    ) -> Result<OwnedCopySpace, super::WorkspaceError> {
        let mut state = self
            .state
            .lock()
            .map_err(|_| super::WorkspaceError::StatePoisoned)?;
        self.reconcile_unused(&mut state)?;
        let measured = crate::io_faults::checked_io!("copy.owned.measure", self.meter.measure())
            .map_err(|error| super::WorkspaceError::io("measure owned copy space", path, error))?;
        Ok(OwnedCopySpace {
            owned: state.measured_with_claims(measured.owned_bytes),
            limit: self.policy.max_owned_bytes.get(),
        })
    }

    pub(super) fn reserve_copy(
        self: &Arc<Self>,
        root: &super::ManagedRunRoot,
        bytes: u64,
    ) -> Result<DiskWriteReservation, super::WorkspaceError> {
        let destination = root.disk_capability().map_err(|error| {
            super::WorkspaceError::io("open copy capacity root", root.path(), error)
        })?;
        let filesystem = SystemAvailableSpace
            .filesystem_key(&destination)
            .map_err(|error| {
                super::WorkspaceError::io("identify copy filesystem", root.path(), error)
            })?;
        self.reserve_with(root.path(), bytes, filesystem, true, || {
            SystemAvailableSpace.available(&destination)
        })
    }

    pub(crate) fn reserve(
        self: &Arc<Self>,
        path: &Utf8Path,
        additional: u64,
        destination: &std::fs::File,
        first_write: bool,
    ) -> Result<DiskWriteReservation, super::WorkspaceError> {
        let filesystem = SystemAvailableSpace::filesystem_at(destination)
            .map_err(|error| super::WorkspaceError::io("identify write filesystem", path, error))?;
        self.reserve_with(
            path,
            additional,
            filesystem,
            first_write && self.refresh_on_first_write,
            || SystemAvailableSpace::available_at(destination),
        )
    }

    pub(crate) fn reserve_with(
        self: &Arc<Self>,
        path: &Utf8Path,
        additional: u64,
        filesystem: FilesystemKey,
        refresh: bool,
        available: impl FnOnce() -> io::Result<u64>,
    ) -> Result<DiskWriteReservation, super::WorkspaceError> {
        self.reserve_write(
            path,
            WriteBytes {
                owned: additional,
                filesystem: additional,
            },
            filesystem,
            refresh,
            available,
        )
    }

    /// Forget staged bytes once the private file is removed or its ownership transfers.
    pub(crate) fn release_external_staging(&self, bytes: u64) -> Result<(), super::WorkspaceError> {
        let mut state = self
            .state
            .lock()
            .map_err(|_| super::WorkspaceError::StatePoisoned)?;
        state.external_staged -= bytes;
        state.upper_owned -= bytes;
        Ok(())
    }

    pub(super) fn reserve_worker_payload(
        self: &Arc<Self>,
        file: &std::fs::File,
        path: &Utf8Path,
        owned: u64,
        payload: u64,
    ) -> Result<DiskWriteReservation, super::WorkspaceError> {
        let filesystem = SystemAvailableSpace::filesystem_at(file).map_err(|error| {
            super::WorkspaceError::io("identify worker filesystem", path, error)
        })?;
        self.reserve_write(
            path,
            WriteBytes {
                owned,
                filesystem: payload,
            },
            filesystem,
            true,
            || {
                crate::io_faults::checked_io!(
                    "worker.reserve.measure",
                    SystemAvailableSpace::available_at(file)
                )
            },
        )
    }

    fn reserve_write(
        self: &Arc<Self>,
        path: &Utf8Path,
        bytes: WriteBytes,
        filesystem: FilesystemKey,
        refresh: bool,
        available: impl FnOnce() -> io::Result<u64>,
    ) -> Result<DiskWriteReservation, super::WorkspaceError> {
        let mut state = self
            .state
            .lock()
            .map_err(|_| super::WorkspaceError::StatePoisoned)?;
        self.reconcile_unused(&mut state)?;
        let limit = self.policy.max_owned_bytes.get();
        let upper = if refresh { limit } else { state.upper_owned };
        let planned = admit_owned_write(limit, upper, bytes.owned, || {
            crate::io_faults::checked_io!("disk.write.owned.measure", self.meter.measure())
                .map(|reading| state.measured_with_claims(reading.owned_bytes))
                .map_err(|error| {
                    super::WorkspaceError::io("measure owned write bytes", path, error)
                })
        })?;
        let pending_on_filesystem = state
            .pending_by_filesystem
            .get(&filesystem)
            .copied()
            .unwrap_or(0);
        let available = available()
            .map_err(|error| super::WorkspaceError::io("measure write capacity", path, error))?;
        CopySpace {
            available,
            reserve: self.policy.min_free_bytes,
        }
        .check(pending_on_filesystem.saturating_add(bytes.filesystem))?;
        state.upper_owned = planned;
        state.pending += bytes.owned;
        if bytes.filesystem != 0 {
            state
                .pending_by_filesystem
                .insert(filesystem, pending_on_filesystem + bytes.filesystem);
        }
        Ok(DiskWriteReservation(Some(DiskWriteClaim {
            budget: Arc::clone(self),
            filesystem,
            bytes,
        })))
    }
}

impl DiskWriteClaim {
    /// Release the pending charge once written bytes are visible and no writes remain in flight.
    pub(crate) fn complete(self) -> Result<(), super::WorkspaceError> {
        if self.bytes.is_empty() {
            return Ok(());
        }
        let mut state = self
            .budget
            .state
            .lock()
            .map_err(|_| super::WorkspaceError::StatePoisoned)?;
        state.release_pending(self.filesystem, self.bytes);
        Ok(())
    }

    /// Settle an archive write outside the managed roots. The next scan will
    /// not see these bytes, so keep the written prefix in the shared ledger.
    pub(crate) fn complete_external(self, written: u64) -> Result<(), super::WorkspaceError> {
        let mut state = self
            .budget
            .state
            .lock()
            .map_err(|_| super::WorkspaceError::StatePoisoned)?;
        state.release_pending(self.filesystem, self.bytes);
        state.upper_owned -= self.bytes.owned - written;
        state.external_staged += written;
        Ok(())
    }
}

fn admit_owned_write(
    limit: u64,
    upper_owned: u64,
    bytes: u64,
    refresh: impl FnOnce() -> Result<u64, super::WorkspaceError>,
) -> Result<u64, super::WorkspaceError> {
    if let Ok(planned) = (OwnedCopySpace {
        owned: upper_owned,
        limit,
    })
    .check(bytes)
    {
        return Ok(planned);
    }
    // A replacement may have reclaimed space. Credit only a fresh walk of the owned roots.
    OwnedCopySpace {
        owned: refresh()?,
        limit,
    }
    .check(bytes)
}

impl<S: AvailableSpace> DiskMeter<S> {
    pub(crate) fn new(roots: Vec<RootCapability>, space: S) -> Self {
        Self { roots, space }
    }

    pub(crate) fn measure(&self) -> io::Result<MeterReading> {
        let started = Instant::now();
        let mut state = WalkState::default();
        let mut available_by_filesystem = BTreeMap::new();
        for root in &self.roots {
            check_scan_deadline(&|| started.elapsed())?;
            let key = self.space.filesystem_key(root)?;
            check_scan_deadline(&|| started.elapsed())?;
            if let std::collections::btree_map::Entry::Vacant(entry) =
                available_by_filesystem.entry(key)
            {
                let available = self.space.available(root)?;
                check_scan_deadline(&|| started.elapsed())?;
                entry.insert(available);
            }
            measure_owned_tree(root, started, &mut state)?;
        }
        Ok(MeterReading {
            owned_bytes: state.owned_bytes,
            available_by_filesystem,
            conservative_entries: cfg!(windows),
            elapsed: started.elapsed(),
        })
    }
}

pub(crate) trait DiskMeasurement: Send + 'static {
    fn measure(&self) -> io::Result<MeterReading>;
}

impl<S> DiskMeasurement for DiskMeter<S>
where
    S: AvailableSpace + Send + 'static,
{
    fn measure(&self) -> io::Result<MeterReading> {
        Self::measure(self)
    }
}

impl DiskMeasurement for Box<dyn DiskMeasurement> {
    fn measure(&self) -> io::Result<MeterReading> {
        self.as_ref().measure()
    }
}

struct FailedDiskMeasurement {
    kind: io::ErrorKind,
    message: String,
}

impl FailedDiskMeasurement {
    fn new(error: &io::Error) -> Self {
        Self {
            kind: error.kind(),
            message: error.to_string(),
        }
    }
}

impl DiskMeasurement for FailedDiskMeasurement {
    fn measure(&self) -> io::Result<MeterReading> {
        Err(io::Error::new(self.kind, self.message.clone()))
    }
}

fn initial_meter_from_capabilities(
    capabilities: impl IntoIterator<Item = io::Result<RootCapability>>,
) -> Box<dyn DiskMeasurement> {
    match capabilities.into_iter().collect::<io::Result<Vec<_>>>() {
        Ok(capabilities) => Box::new(DiskMeter::new(capabilities, SystemAvailableSpace)),
        Err(error) => Box::new(FailedDiskMeasurement::new(&error)),
    }
}

#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub(crate) struct DiskMonitorStats {
    pub(crate) peak_owned_bytes: u64,
    pub(crate) sample_count: u64,
    pub(crate) maximum_measurement: Duration,
    pub(crate) filesystems: BTreeMap<FilesystemKey, FilesystemStats>,
}

impl DiskMonitorStats {
    /// Includes every successfully sampled filesystem, even if later samples omit it.
    pub(crate) fn minimum_available_bytes(&self) -> Option<u64> {
        self.filesystems.values().map(|stats| stats.minimum).min()
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct FilesystemStats {
    pub(crate) start: u64,
    pub(crate) minimum: u64,
}

enum MonitorCommand {
    Sample(tokio::sync::oneshot::Sender<Result<u64, hoimin_core::DiskFailure>>),
    Stop,
}

type MonitorWorker = Box<dyn FnOnce() + Send + 'static>;

pub(crate) struct DiskMonitor {
    commands: mpsc::Sender<MonitorCommand>,
    stop: tokio::sync::watch::Receiver<Option<hoimin_core::DiskFailure>>,
    stats: Arc<Mutex<DiskMonitorStats>>,
    thread: Mutex<Option<JoinHandle<()>>>,
    join_status: tokio::sync::watch::Sender<Option<bool>>,
}

impl DiskMonitor {
    pub(crate) fn start_unmeasured(
        policy: hoimin_core::DiskPolicy,
        roots: Vec<Arc<super::ManagedRunRoot>>,
    ) -> io::Result<Self> {
        let meter =
            initial_meter_from_capabilities(roots.iter().map(|root| root.disk_capability()));
        Self::start_unmeasured_with_meter(meter, policy, roots, hoimin_core::DISK_SAMPLE_INTERVAL)
    }

    pub(crate) fn start_unmeasured_with_meter<M: DiskMeasurement>(
        meter: M,
        policy: hoimin_core::DiskPolicy,
        roots: Vec<Arc<super::ManagedRunRoot>>,
        sample_interval: Duration,
    ) -> io::Result<Self> {
        Self::spawn_with_meter(meter, policy, roots, sample_interval, |worker| {
            std::thread::Builder::new()
                .name("hoimin-disk-monitor".to_owned())
                .spawn(worker)
        })
    }
    #[cfg(test)]
    pub(crate) async fn start_with_meter<M>(
        meter: M,
        policy: hoimin_core::DiskPolicy,
        roots: Vec<Arc<super::ManagedRunRoot>>,
    ) -> io::Result<Self>
    where
        M: DiskMeasurement,
    {
        Self::start_with_meter_and_interval(meter, policy, roots, hoimin_core::DISK_SAMPLE_INTERVAL)
            .await
    }

    #[cfg(test)]
    pub(crate) async fn start_with_meter_and_interval<M>(
        meter: M,
        policy: hoimin_core::DiskPolicy,
        roots: Vec<Arc<super::ManagedRunRoot>>,
        sample_interval: Duration,
    ) -> io::Result<Self>
    where
        M: DiskMeasurement,
    {
        Self::start_with_meter_and_interval_and_spawner(
            meter,
            policy,
            roots,
            sample_interval,
            |worker| {
                std::thread::Builder::new()
                    .name("hoimin-disk-monitor".to_owned())
                    .spawn(worker)
            },
        )
        .await
    }

    #[cfg(test)]
    async fn start_with_meter_and_interval_and_spawner<M>(
        meter: M,
        policy: hoimin_core::DiskPolicy,
        roots: Vec<Arc<super::ManagedRunRoot>>,
        sample_interval: Duration,
        spawner: impl FnOnce(MonitorWorker) -> io::Result<JoinHandle<()>>,
    ) -> io::Result<Self>
    where
        M: DiskMeasurement,
    {
        let monitor = Self::spawn_with_meter(meter, policy, roots, sample_interval, spawner)?;
        let _ = monitor.sample_now().await;
        Ok(monitor)
    }

    fn spawn_with_meter<M: DiskMeasurement>(
        meter: M,
        policy: hoimin_core::DiskPolicy,
        roots: Vec<Arc<super::ManagedRunRoot>>,
        sample_interval: Duration,
        spawner: impl FnOnce(MonitorWorker) -> io::Result<JoinHandle<()>>,
    ) -> io::Result<Self> {
        let (commands, receiver) = mpsc::channel();
        let (stop_sender, stop) = tokio::sync::watch::channel(None);
        let stats = Arc::new(Mutex::new(DiskMonitorStats::default()));
        let thread_stats = Arc::clone(&stats);
        let (join_status, _) = tokio::sync::watch::channel(None);
        let thread = spawner(Box::new(move || {
            monitor_loop(
                meter,
                policy,
                roots,
                receiver,
                stop_sender,
                thread_stats,
                sample_interval,
            );
        }))?;
        let monitor = Self {
            commands,
            stop,
            stats,
            thread: Mutex::new(Some(thread)),
            join_status,
        };
        Ok(monitor)
    }

    pub(crate) fn stop_receiver(
        &self,
    ) -> tokio::sync::watch::Receiver<Option<hoimin_core::DiskFailure>> {
        self.stop.clone()
    }

    pub(crate) async fn sample_now(&self) -> Option<hoimin_core::DiskFailure> {
        self.sample_owned_bytes_now().await.err()
    }

    pub(crate) async fn sample_owned_bytes_now(&self) -> Result<u64, hoimin_core::DiskFailure> {
        let (sender, receiver) = tokio::sync::oneshot::channel();
        if self.commands.send(MonitorCommand::Sample(sender)).is_err() {
            return Err(measurement_failure("disk monitor thread is unavailable"));
        }
        receiver
            .await
            .unwrap_or_else(|_| Err(measurement_failure("disk monitor sample was abandoned")))
    }

    pub(crate) fn stats(&self) -> DiskMonitorStats {
        self.stats
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    pub(crate) async fn stop_and_join(&self, budget: Duration) -> bool {
        let mut completed = self.join_status.subscribe();
        let handle = self
            .thread
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        if let Some(handle) = handle {
            let _ = self.commands.send(MonitorCommand::Stop);
            let join_status = self.join_status.clone();
            // Join the OS thread once. Every bounded waiter observes the same evidence.
            tokio::task::spawn_blocking(move || {
                join_status.send_replace(Some(handle.join().is_ok()))
            });
        }
        let status = tokio::time::timeout(budget, completed.wait_for(Option::is_some)).await;
        matches!(status, Ok(Ok(status)) if *status == Some(true))
    }
}

#[allow(
    clippy::needless_pass_by_value,
    reason = "the dedicated monitor thread owns its meter, roots, channels, and stats"
)]
fn monitor_loop<M: DiskMeasurement>(
    meter: M,
    policy: hoimin_core::DiskPolicy,
    roots: Vec<Arc<super::ManagedRunRoot>>,
    commands: mpsc::Receiver<MonitorCommand>,
    stop: tokio::sync::watch::Sender<Option<hoimin_core::DiskFailure>>,
    stats: Arc<Mutex<DiskMonitorStats>>,
    sample_interval: Duration,
) {
    let mut last_refresh = None;
    loop {
        match commands.recv_timeout(sample_interval) {
            Ok(MonitorCommand::Sample(response)) => {
                if response.is_closed() {
                    continue;
                }
                let sample = sample_meter(&meter, policy, &roots, &mut last_refresh, &stop, &stats);
                let _ = response.send(sample);
            }
            Ok(MonitorCommand::Stop) | Err(mpsc::RecvTimeoutError::Disconnected) => break,
            Err(mpsc::RecvTimeoutError::Timeout) => {
                // Construction alone admits no filesystem work. Measured run
                // preparation explicitly requests and bounds the first sample.
                if last_refresh.is_some() {
                    let _ = sample_meter(&meter, policy, &roots, &mut last_refresh, &stop, &stats);
                }
            }
        }
    }
}

fn sample_meter(
    meter: &impl DiskMeasurement,
    policy: hoimin_core::DiskPolicy,
    roots: &[Arc<super::ManagedRunRoot>],
    last_refresh: &mut Option<Instant>,
    stop: &tokio::sync::watch::Sender<Option<hoimin_core::DiskFailure>>,
    stats: &Mutex<DiskMonitorStats>,
) -> Result<u64, hoimin_core::DiskFailure> {
    sample_meter_with_refresh_at(
        meter,
        policy,
        last_refresh,
        stop,
        stats,
        Instant::now(),
        &|| {
            for root in roots {
                root.refresh_heartbeat()
                    .map_err(|error| io::Error::other(error.to_string()))?;
            }
            Ok(())
        },
    )
}

fn sample_meter_with_refresh_at(
    meter: &impl DiskMeasurement,
    policy: hoimin_core::DiskPolicy,
    last_refresh: &mut Option<Instant>,
    stop: &tokio::sync::watch::Sender<Option<hoimin_core::DiskFailure>>,
    stats: &Mutex<DiskMonitorStats>,
    now: Instant,
    refresh: &impl Fn() -> io::Result<()>,
) -> Result<u64, hoimin_core::DiskFailure> {
    let refresh_due = last_refresh.is_none_or(|value| {
        now.checked_duration_since(value)
            .is_none_or(|elapsed| elapsed >= Duration::from_secs(60))
    });
    if refresh_due {
        if let Err(error) = refresh() {
            return Err(publish_stop(stop, measurement_failure(error.to_string())));
        }
        *last_refresh = Some(now);
    }
    let reading = match meter.measure() {
        Ok(reading) => reading,
        Err(error) => return Err(publish_stop(stop, measurement_failure(error.to_string()))),
    };
    let Some(available_bytes) = reading.available_by_filesystem.values().copied().min() else {
        return Err(publish_stop(
            stop,
            measurement_failure("disk measurement returned no filesystem capacity"),
        ));
    };
    {
        let mut snapshot = stats
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        snapshot.sample_count = snapshot.sample_count.saturating_add(1);
        snapshot.peak_owned_bytes = snapshot.peak_owned_bytes.max(reading.owned_bytes);
        snapshot.maximum_measurement = snapshot.maximum_measurement.max(reading.elapsed);
        for (key, available) in &reading.available_by_filesystem {
            snapshot
                .filesystems
                .entry(*key)
                .and_modify(|filesystem| {
                    filesystem.minimum = filesystem.minimum.min(*available);
                })
                .or_insert(FilesystemStats {
                    start: *available,
                    minimum: *available,
                });
        }
    }
    match policy.evaluate(hoimin_core::DiskObservation {
        owned_bytes: reading.owned_bytes,
        available_bytes,
        measured_in: reading.elapsed,
    }) {
        hoimin_core::DiskDecision::Continue => {
            stop.borrow().clone().map_or(Ok(reading.owned_bytes), Err)
        }
        hoimin_core::DiskDecision::Stop(failure) => Err(publish_stop(stop, failure)),
    }
}

pub(crate) fn measure_managed_roots(
    roots: &[Arc<super::ManagedRunRoot>],
) -> io::Result<MeterReading> {
    let capabilities = roots
        .iter()
        .map(|root| root.disk_capability())
        .collect::<io::Result<Vec<_>>>()?;
    DiskMeter::new(capabilities, SystemAvailableSpace).measure()
}

pub(crate) fn available_for_managed_roots(
    roots: &[Arc<super::ManagedRunRoot>],
) -> io::Result<BTreeMap<FilesystemKey, u64>> {
    let space = SystemAvailableSpace;
    let mut available = BTreeMap::new();
    for root in roots {
        let capability = root.disk_capability()?;
        let key = space.filesystem_key(&capability)?;
        if let std::collections::btree_map::Entry::Vacant(entry) = available.entry(key) {
            entry.insert(space.available(&capability)?);
        }
    }
    Ok(available)
}

fn measurement_failure(message: impl Into<String>) -> hoimin_core::DiskFailure {
    hoimin_core::DiskFailure {
        reason: hoimin_core::DiskFailureReason::MeasurementFailed(message.into()),
        secondary: Vec::new(),
    }
}

fn publish_stop(
    stop: &tokio::sync::watch::Sender<Option<hoimin_core::DiskFailure>>,
    mut failure: hoimin_core::DiskFailure,
) -> hoimin_core::DiskFailure {
    let Some(mut primary) = stop.borrow().clone() else {
        stop.send_replace(Some(failure.clone()));
        return failure;
    };
    let mut secondary = vec![failure.reason.to_secondary()];
    secondary.append(&mut failure.secondary);
    for value in secondary {
        if stop_matches_secondary(&primary, &value) || primary.secondary.contains(&value) {
            continue;
        }
        primary.secondary.push(value);
    }
    stop.send_replace(Some(primary.clone()));
    primary
}

fn stop_matches_secondary(
    stop: &hoimin_core::DiskFailure,
    secondary: &hoimin_core::DiskSecondary,
) -> bool {
    stop.reason.to_secondary() == *secondary
}

#[derive(Default)]
struct WalkState {
    owned_bytes: u64,
    entries: usize,
    #[cfg(unix)]
    identities: BTreeSet<(u64, u64)>,
}

#[cfg(unix)]
struct WalkFrame {
    entries: rustix::fs::Dir,
    depth: usize,
    display_path: Utf8PathBuf,
}

fn meter_entry_display(parent: &Utf8Path, name: &std::ffi::OsStr) -> Utf8PathBuf {
    // Diagnostic text must never become the authority for descriptor-relative I/O.
    let display = parent.join(name.to_string_lossy().as_ref());
    let (bounded, _) = super::truncate_diagnostic_detail(display.into_string());
    Utf8PathBuf::from(bounded)
}

fn measure_owned_tree(
    root: &RootCapability,
    started: Instant,
    state: &mut WalkState,
) -> io::Result<()> {
    measure_owned_tree_with_elapsed(root, state, &|| started.elapsed())
}

fn measure_owned_tree_with_elapsed(
    root: &RootCapability,
    state: &mut WalkState,
    elapsed: &impl Fn() -> Duration,
) -> io::Result<()> {
    measure_owned_tree_with_hooks(root, state, elapsed, &|_| {}, &|_| {}, &|_| {})
}

fn check_scan_deadline(elapsed: &impl Fn() -> Duration) -> io::Result<()> {
    if elapsed() >= MAX_SCAN_DURATION {
        Err(io::Error::new(
            io::ErrorKind::TimedOut,
            "owned workspace scan exceeded five seconds",
        ))
    } else {
        Ok(())
    }
}

#[cfg(unix)]
#[allow(
    clippy::too_many_lines,
    reason = "the walker keeps every filesystem operation and its deadline check adjacent"
)]
fn measure_owned_tree_with_hooks(
    root: &RootCapability,
    state: &mut WalkState,
    elapsed: &impl Fn() -> Duration,
    _before_entry_open: &impl Fn(&Utf8Path),
    before_directory_open: &impl Fn(&Utf8Path),
    observe_open_directories: &impl Fn(usize),
) -> io::Result<()> {
    use std::os::unix::ffi::OsStrExt;

    use rustix::fs::{AtFlags, FileType};

    check_scan_deadline(elapsed)?;
    let root_dir = open_meter_root_directory(root)?;
    check_scan_deadline(elapsed)?;
    let root_metadata =
        rustix::fs::fstat(root_dir.fd().map_err(io::Error::from)?).map_err(io::Error::from)?;
    check_scan_deadline(elapsed)?;
    let root_device = root_metadata.st_dev;
    #[cfg(target_os = "macos")]
    let root_mount = {
        let identity = macos_mount_identity(&root_dir.fd().map_err(io::Error::from)?)?;
        check_scan_deadline(elapsed)?;
        identity
    };
    let mut stack = vec![WalkFrame {
        entries: root_dir,
        depth: 0,
        display_path: root.display_path.clone(),
    }];
    observe_open_directories(stack.len());
    while let Some(frame) = stack.last_mut() {
        check_scan_deadline(elapsed)?;
        let next_entry = frame.entries.next();
        check_scan_deadline(elapsed)?;
        let Some(entry) = next_entry else {
            stack.pop();
            continue;
        };
        let entry = match entry {
            Ok(entry) => entry,
            Err(error) if io::Error::from(error).kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(io::Error::from(error)),
        };
        let name = entry.file_name();
        if name.to_bytes() == b"." || name.to_bytes() == b".." {
            continue;
        }
        record_entry(state)?;
        let name_os = std::ffi::OsStr::from_bytes(name.to_bytes());
        let display = meter_entry_display(&frame.display_path, name_os);
        let directory = frame.entries.fd().map_err(io::Error::from)?;
        let metadata_result = rustix::fs::statat(directory, name, AtFlags::SYMLINK_NOFOLLOW);
        check_scan_deadline(elapsed)?;
        let metadata = match metadata_result {
            Ok(metadata) => metadata,
            Err(error) if io::Error::from(error).kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(io::Error::from(error)),
        };
        let file_type = FileType::from_raw_mode(metadata.st_mode);
        if file_type == FileType::Symlink {
            continue;
        }
        if file_type == FileType::Directory {
            if metadata.st_dev != root_device {
                return Err(io::Error::other(format!(
                    "owned workspace scan refuses to cross a filesystem boundary: {display}"
                )));
            }
            let child_depth = frame.depth + 1;
            if child_depth > MAX_TREE_DEPTH {
                return Err(io::Error::other(format!(
                    "owned workspace depth exceeds {MAX_TREE_DEPTH}: {display}"
                )));
            }
            before_directory_open(&display);
            check_scan_deadline(elapsed)?;
            let child_result = open_meter_directory(&directory, name);
            check_scan_deadline(elapsed)?;
            let child = match child_result {
                Ok(child) => child,
                Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
                Err(error) => return Err(error),
            };
            #[cfg(target_os = "macos")]
            {
                let child_mount = macos_mount_identity(&child)?;
                check_scan_deadline(elapsed)?;
                if child_mount != root_mount {
                    return Err(io::Error::other(format!(
                        "owned workspace scan refuses to cross a mount boundary: {display}"
                    )));
                }
            }
            let opened_metadata = rustix::fs::fstat(&child).map_err(io::Error::from)?;
            check_scan_deadline(elapsed)?;
            if unix_stat_identity(&metadata) != unix_stat_identity(&opened_metadata) {
                return Err(io::Error::other(format!(
                    "owned workspace directory identity changed while opening: {display}"
                )));
            }
            let entries = rustix::fs::Dir::new(child).map_err(io::Error::from)?;
            check_scan_deadline(elapsed)?;
            stack.push(WalkFrame {
                entries,
                depth: child_depth,
                display_path: display,
            });
            observe_open_directories(stack.len());
            continue;
        }
        if file_type == FileType::RegularFile && should_count_unix_stat(&metadata, state) {
            let length = u64::try_from(metadata.st_size)
                .map_err(|_| io::Error::other("negative workspace file length"))?;
            state.owned_bytes = state
                .owned_bytes
                .checked_add(length)
                .ok_or_else(|| io::Error::other("owned workspace byte count overflow"))?;
        }
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn open_meter_root_directory(root: &RootCapability) -> io::Result<rustix::fs::Dir> {
    // cap-std uses O_PATH for directory capabilities, while enumeration needs a readable fd.
    rustix::fs::Dir::new(open_meter_directory(&root.dir, c".")?).map_err(io::Error::from)
}

#[cfg(all(unix, not(target_os = "linux")))]
fn open_meter_root_directory(root: &RootCapability) -> io::Result<rustix::fs::Dir> {
    rustix::fs::Dir::read_from(&root.dir).map_err(io::Error::from)
}

#[cfg(target_os = "macos")]
type MacosMountIdentity = [u8; size_of::<libc::fsid_t>()];

#[cfg(target_os = "macos")]
fn macos_mount_identity(fd: &impl std::os::fd::AsFd) -> io::Result<MacosMountIdentity> {
    use std::os::fd::AsRawFd;

    // SAFETY: result points to writable storage and fd remains borrowed for the call.
    let result = unsafe {
        let mut result: libc::statfs = std::mem::zeroed();
        if libc::fstatfs(fd.as_fd().as_raw_fd(), &raw mut result) != 0 {
            return Err(io::Error::last_os_error());
        }
        result
    };
    let mut identity = [0_u8; size_of::<libc::fsid_t>()];
    // SAFETY: identity has exactly the byte size of f_fsid and both ranges are valid/nonoverlap.
    unsafe {
        std::ptr::copy_nonoverlapping(
            (&raw const result.f_fsid).cast::<u8>(),
            identity.as_mut_ptr(),
            identity.len(),
        );
    }
    Ok(identity)
}

#[cfg(target_os = "linux")]
fn open_meter_directory(
    directory: &impl std::os::fd::AsFd,
    name: &std::ffi::CStr,
) -> io::Result<std::os::fd::OwnedFd> {
    use rustix::fs::{Mode, OFlags, ResolveFlags};

    rustix::fs::openat2(
        directory,
        name,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
        ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_XDEV,
    )
    .map_err(io::Error::from)
}

#[cfg(all(unix, not(target_os = "linux")))]
fn open_meter_directory(
    directory: &impl std::os::fd::AsFd,
    name: &std::ffi::CStr,
) -> io::Result<std::os::fd::OwnedFd> {
    use rustix::fs::{Mode, OFlags};

    rustix::fs::openat(
        directory,
        name,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(io::Error::from)
}

#[cfg(windows)]
struct WindowsWalkFrame {
    entries: super::root::windows::DirectoryEntries,
    depth: usize,
    display_path: Utf8PathBuf,
}

#[cfg(windows)]
#[allow(
    clippy::too_many_lines,
    reason = "the walker keeps every filesystem operation and its deadline check adjacent"
)]
fn measure_owned_tree_with_hooks(
    root: &RootCapability,
    state: &mut WalkState,
    elapsed: &impl Fn() -> Duration,
    before_entry_open: &impl Fn(&Utf8Path),
    before_directory_open: &impl Fn(&Utf8Path),
    observe_open_directories: &impl Fn(usize),
) -> io::Result<()> {
    use std::os::windows::fs::MetadataExt;

    use windows_sys::Win32::Storage::FileSystem::{
        FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_REPARSE_POINT,
    };

    check_scan_deadline(elapsed)?;
    let root_dir = root.dir.try_clone()?.into_std_file();
    check_scan_deadline(elapsed)?;
    let root_entries = super::root::windows::DirectoryEntries::open(root_dir);
    check_scan_deadline(elapsed)?;
    let root_frame = WindowsWalkFrame {
        entries: root_entries,
        depth: 0,
        display_path: root.display_path.clone(),
    };
    let mut stack = vec![root_frame];
    observe_open_directories(stack.len());
    while let Some(frame) = stack.last_mut() {
        check_scan_deadline(elapsed)?;
        let next_entry = frame.entries.next_entry();
        check_scan_deadline(elapsed)?;
        let entry = match next_entry {
            Ok(Some(entry)) => entry,
            Ok(None) => {
                stack.pop();
                continue;
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        if entry.name() == "." || entry.name() == ".." {
            continue;
        }
        record_entry(state)?;
        let attributes = entry.file_attributes();
        let entry_file_id = entry.file_id();
        let name = entry.into_name();
        let display = meter_entry_display(&frame.display_path, &name);
        if attributes & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            continue;
        }
        let child_depth = frame.depth + 1;
        if attributes & FILE_ATTRIBUTE_DIRECTORY != 0 && child_depth > MAX_TREE_DEPTH {
            return Err(io::Error::other(format!(
                "owned workspace depth exceeds {MAX_TREE_DEPTH}: {display}"
            )));
        }
        before_entry_open(&display);
        check_scan_deadline(elapsed)?;
        // At the deepest accepted frame, acquire only a non-directory, non-reparse handle.
        // Measure the file actually opened: atomic cache replacement can legitimately change
        // its ID after enumeration. This does not increase the directory-handle peak.
        if frame.depth == MAX_TREE_DEPTH {
            let inspected_result =
                super::root::windows::open_regular_file_shared(frame.entries.directory(), &name);
            check_scan_deadline(elapsed)?;
            let inspected = match inspected_result {
                Ok(file) => file,
                Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
                Err(error) => return Err(error),
            };
            let length = inspected.metadata()?.len();
            check_scan_deadline(elapsed)?;
            state.owned_bytes = state
                .owned_bytes
                .checked_add(length)
                .ok_or_else(|| io::Error::other("owned workspace byte count overflow"))?;
            continue;
        }
        let inspected_result =
            super::root::windows::open_entry_shared(frame.entries.directory(), &name);
        check_scan_deadline(elapsed)?;
        let inspected = match inspected_result {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        let metadata = inspected.metadata()?;
        check_scan_deadline(elapsed)?;
        let inspected_identity = super::root::windows::file_identity_io(&inspected)?;
        check_scan_deadline(elapsed)?;
        // A regular-file handle pins the object whose length we count. Directory changes
        // affect traversal authority, so they must still match the enumerated identity.
        let ordinary_file = attributes & FILE_ATTRIBUTE_DIRECTORY == 0
            && metadata.is_file()
            && metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0;
        if !ordinary_file && inspected_identity.1 != entry_file_id {
            return Err(io::Error::other(format!(
                "owned workspace entry identity changed while opening: {display}"
            )));
        }
        if metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            continue;
        }
        if metadata.is_dir() {
            before_directory_open(&display);
            check_scan_deadline(elapsed)?;
            observe_open_directories(child_depth + 1);
            let expected_identity = super::root::windows::file_identity_io(&inspected)?;
            check_scan_deadline(elapsed)?;
            // Keep the depth bound equal to the handle bound: release the inspection handle
            // before acquiring the one child handle that the next frame will own. The identity
            // retained above makes any replacement during this gap fail closed below.
            drop(inspected);
            let child_result =
                super::root::windows::open_directory_shared(frame.entries.directory(), &name);
            check_scan_deadline(elapsed)?;
            let child = match child_result {
                Ok(child) => child,
                Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
                Err(error) => return Err(error),
            };
            let child_identity = super::root::windows::file_identity_io(&child)?;
            check_scan_deadline(elapsed)?;
            if child_identity != expected_identity {
                return Err(io::Error::other(format!(
                    "owned workspace directory identity changed while opening: {display}"
                )));
            }
            let entries = super::root::windows::DirectoryEntries::open(child);
            check_scan_deadline(elapsed)?;
            let child_frame = WindowsWalkFrame {
                entries,
                depth: child_depth,
                display_path: display,
            };
            stack.push(child_frame);
            observe_open_directories(stack.len());
        } else if metadata.is_file() {
            state.owned_bytes = state
                .owned_bytes
                .checked_add(metadata.len())
                .ok_or_else(|| io::Error::other("owned workspace byte count overflow"))?;
        }
    }
    Ok(())
}

#[cfg(all(test, windows))]
fn open_windows_meter_root(
    path: &Utf8Path,
    expected_identity: Option<(u64, u64)>,
) -> io::Result<cap_std::fs::Dir> {
    use std::os::windows::ffi::OsStrExt;
    use std::os::windows::fs::MetadataExt;
    use std::os::windows::io::FromRawHandle;

    use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
    use windows_sys::Win32::Storage::FileSystem::{
        CreateFileW, FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS,
        FILE_FLAG_OPEN_REPARSE_POINT, FILE_LIST_DIRECTORY, FILE_READ_ATTRIBUTES, FILE_SHARE_DELETE,
        FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING, SYNCHRONIZE,
    };

    let wide = path
        .as_std_path()
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect::<Vec<_>>();
    // SAFETY: wide is NUL-terminated and no optional security/template pointers are used.
    let handle = unsafe {
        CreateFileW(
            wide.as_ptr(),
            FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            std::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
            std::ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: CreateFileW returned one newly owned handle.
    let file = unsafe { std::fs::File::from_raw_handle(handle.cast()) };
    let metadata = file.metadata()?;
    if !metadata.is_dir() || metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
        return Err(io::Error::other("meter root is not a real directory"));
    }
    let reopened_identity = super::root::windows::file_identity_io(&file)?;
    let dir = cap_std::fs::Dir::from_std_file(file);
    if expected_identity.is_some_and(|expected| reopened_identity != expected) {
        return Err(io::Error::other(
            "meter root identity changed while reopening",
        ));
    }
    Ok(dir)
}

fn record_entry(state: &mut WalkState) -> io::Result<()> {
    state.entries = state
        .entries
        .checked_add(1)
        .ok_or_else(|| io::Error::other("owned workspace entry count overflow"))?;
    if state.entries > MAX_TREE_ENTRIES {
        return Err(io::Error::other(
            "owned workspace entry count exceeds 250000",
        ));
    }
    Ok(())
}

#[cfg(unix)]
#[allow(
    clippy::cast_sign_loss,
    clippy::unnecessary_cast,
    reason = "libc stat identity fields vary between Unix ABIs"
)]
fn unix_stat_identity(metadata: &rustix::fs::Stat) -> (u64, u64) {
    (metadata.st_dev as u64, metadata.st_ino as u64)
}

#[cfg(unix)]
fn should_count_unix_stat(metadata: &rustix::fs::Stat, state: &mut WalkState) -> bool {
    state.identities.insert(unix_stat_identity(metadata))
}

#[cfg(test)]
mod stats_tests;

#[cfg(test)]
mod aggregation_tests;

#[cfg(test)]
mod monitor_queue_tests;

#[cfg(test)]
mod native_name_tests;

#[cfg(all(test, windows))]
mod replacement_tests;

#[cfg(test)]
mod write_claim_tests;

#[cfg(test)]
mod tests {
    use std::collections::{BTreeMap, VecDeque};

    use camino::Utf8Path;

    #[test]
    fn spool_resample_keeps_growth_not_yet_visible_on_disk() {
        use super::{
            DiskMeter, DiskWriteBudget, FilesystemKey, RootCapability, SystemAvailableSpace,
        };
        use crate::workspace::WorkspaceError;
        use std::sync::Arc;

        let directory = tempfile::tempdir().unwrap();
        let path = Utf8Path::from_path(directory.path()).unwrap();
        std::fs::write(path.join("occupied"), [0; 40]).unwrap();
        let budget = Arc::new(DiskWriteBudget::new(
            hoimin_core::DiskPolicy {
                max_owned_bytes: 100.try_into().unwrap(),
                min_free_bytes: 1.try_into().unwrap(),
            },
            Some(40),
            DiskMeter::new(
                vec![RootCapability::open(path).unwrap()],
                SystemAvailableSpace,
            ),
        ));

        let _pending = budget
            .reserve_with(path, 35, FilesystemKey(0), true, || Ok(200))
            .unwrap();
        let competing = budget.reserve_with(path, 35, FilesystemKey(0), true, || Ok(200));

        assert!(
            matches!(
                competing,
                Err(WorkspaceError::OwnedWorkspaceLimit {
                    planned: 110,
                    limit: 100
                })
            ),
            "{competing:?}"
        );
    }

    #[test]
    fn resampling_includes_the_written_prefix_of_external_report_staging() {
        // Arrange.
        use super::{
            DiskMeter, DiskWriteBudget, FilesystemKey, RootCapability, SystemAvailableSpace,
        };
        use crate::workspace::WorkspaceError;
        use std::sync::Arc;
        let directory = tempfile::tempdir().unwrap();
        let path = Utf8Path::from_path(directory.path()).unwrap();
        std::fs::write(path.join("occupied"), [0; 40]).unwrap();
        let budget = Arc::new(DiskWriteBudget::new(
            hoimin_core::DiskPolicy {
                max_owned_bytes: 100.try_into().unwrap(),
                min_free_bytes: 1.try_into().unwrap(),
            },
            Some(40),
            DiskMeter::new(
                vec![RootCapability::open(path).unwrap()],
                SystemAvailableSpace,
            ),
        ));
        budget
            .reserve_with(path, 40, FilesystemKey(2), true, || Ok(200))
            .unwrap()
            .begin_write()
            .complete_external(30)
            .unwrap();

        // Act.
        let result = budget.reserve_with(path, 31, FilesystemKey(0), true, || Ok(200));

        // Assert.
        assert!(matches!(
            result,
            Err(WorkspaceError::OwnedWorkspaceLimit {
                planned: 101,
                limit: 100
            })
        ));
    }

    #[rstest::rstest]
    #[case::owned_limit(100, 200)]
    #[case::filesystem_reserve(200, 80)]
    fn dropping_an_unused_reservation_releases_capacity(
        #[case] limit: u64,
        #[case] available: u64,
    ) {
        use super::{
            DiskMeter, DiskWriteBudget, FilesystemKey, RootCapability, SystemAvailableSpace,
        };
        use std::sync::Arc;

        let directory = tempfile::tempdir().unwrap();
        let path = Utf8Path::from_path(directory.path()).unwrap();
        std::fs::write(path.join("occupied"), [0; 40]).unwrap();
        let budget = Arc::new(DiskWriteBudget::new(
            hoimin_core::DiskPolicy {
                max_owned_bytes: limit.try_into().unwrap(),
                min_free_bytes: 10.try_into().unwrap(),
            },
            Some(40),
            DiskMeter::new(
                vec![RootCapability::open(path).unwrap()],
                SystemAvailableSpace,
            ),
        ));
        let first = budget
            .reserve_with(path, 35, FilesystemKey(1), false, || Ok(available))
            .unwrap();
        drop(first);

        let _next = budget
            .reserve_with(path, 35, FilesystemKey(1), false, || Ok(available))
            .expect("an unused reservation leaves room for the next write");
    }

    #[tokio::test]
    async fn aborted_waiter_releases_the_reservation_produced_by_its_worker() {
        use super::{
            DiskMeter, DiskWriteBudget, FilesystemKey, RootCapability, SystemAvailableSpace,
        };
        use std::sync::{Arc, mpsc};
        use std::time::Duration;
        use tokio::sync::oneshot;

        struct Finished(Option<oneshot::Sender<()>>);
        impl Drop for Finished {
            fn drop(&mut self) {
                let _ = self.0.take().unwrap().send(());
            }
        }

        let directory = tempfile::tempdir().unwrap();
        let path = Utf8Path::from_path(directory.path()).unwrap().to_owned();
        std::fs::write(path.join("occupied"), [0; 40]).unwrap();
        let budget = Arc::new(DiskWriteBudget::new(
            hoimin_core::DiskPolicy {
                max_owned_bytes: 100.try_into().unwrap(),
                min_free_bytes: 10.try_into().unwrap(),
            },
            Some(40),
            DiskMeter::new(
                vec![RootCapability::open(&path).unwrap()],
                SystemAvailableSpace,
            ),
        ));
        let (entered, ready) = oneshot::channel();
        let (release, released) = mpsc::channel();
        let (finished, dropped) = oneshot::channel();
        let worker_budget = Arc::clone(&budget);
        let worker_path = path.clone();
        let waiter = tokio::spawn(async move {
            tokio::task::spawn_blocking(move || {
                let reservation = worker_budget
                    .reserve_with(&worker_path, 35, FilesystemKey(1), false, || {
                        entered.send(()).unwrap();
                        released.recv_timeout(Duration::from_secs(3)).unwrap();
                        Ok(80)
                    })
                    .unwrap();
                // The tuple drops its unused reservation before notifying the test.
                (reservation, Finished(Some(finished)))
            })
            .await
            .unwrap()
        });
        tokio::time::timeout(Duration::from_secs(3), ready)
            .await
            .unwrap()
            .unwrap();
        waiter.abort();
        assert!(matches!(waiter.await, Err(error) if error.is_cancelled()));
        release.send(()).unwrap();
        tokio::time::timeout(Duration::from_secs(3), dropped)
            .await
            .unwrap()
            .unwrap();

        assert_eq!(budget.measure_owned_copy_space(&path).unwrap().owned, 40);
        let _next = budget
            .reserve_with(&path, 35, FilesystemKey(1), false, || Ok(80))
            .expect("the result discarded by Tokio does not occupy the budget");
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/shared_spool_reservations_pendingStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/shared_spool_reservations_abandonedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/shared_spool_reservations_flushedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/shared_spool_reservations_visibleWithoutAckStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/shared_spool_reservations_unusedOwnedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/shared_spool_reservations_unusedFilesystemStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/shared_spool_reservations_sameFilesystemStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/shared_spool_reservations_differentFilesystemStep_0.itf.json"))]
    fn quint_shared_spools_preserve_unconfirmed_growth(#[case] trace: &str) {
        use super::{
            DiskMeter, DiskWriteBudget, FilesystemKey, RootCapability, SystemAvailableSpace,
        };
        use crate::quint_itf::{number, states};
        use crate::workspace::WorkspaceError;
        use std::sync::Arc;

        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let input = &expected["input"];
        let read = |field: &str| number(&input[field]);
        let directory = tempfile::tempdir().unwrap();
        let path = Utf8Path::from_path(directory.path()).unwrap();
        std::fs::write(
            path.join("occupied"),
            vec![0; usize::try_from(read("owned")).unwrap()],
        )
        .unwrap();
        let budget = Arc::new(DiskWriteBudget::new(
            hoimin_core::DiskPolicy {
                max_owned_bytes: read("limit").try_into().unwrap(),
                min_free_bytes: read("reserve").try_into().unwrap(),
            },
            None,
            DiskMeter::new(
                vec![RootCapability::open(path).unwrap()],
                SystemAvailableSpace,
            ),
        ));

        let first = budget
            .reserve_with(path, read("first"), FilesystemKey(1), true, || {
                Ok(read("available"))
            })
            .unwrap();
        let pending = match input["firstWrite"]["tag"].as_str().unwrap() {
            "Flushed" => {
                let claim = first.begin_write();
                std::fs::write(
                    path.join("first"),
                    vec![0; usize::try_from(read("first")).unwrap()],
                )
                .unwrap();
                claim.complete().unwrap();
                None
            }
            "VisibleWithoutAck" => {
                let claim = first.begin_write();
                std::fs::write(
                    path.join("first"),
                    vec![0; usize::try_from(read("first")).unwrap()],
                )
                .unwrap();
                Some(claim)
            }
            "Abandoned" => {
                drop(first.begin_write());
                None
            }
            "Unused" => {
                drop(first);
                None
            }
            "Pending" => Some(first.begin_write()),
            action => panic!("unknown first write action: {action}"),
        };
        let same_filesystem = input["sameFilesystem"].as_bool().unwrap();
        let destination = FilesystemKey(if same_filesystem { 1 } else { 2 });
        let second = budget.reserve_with(path, read("second"), destination, true, || {
            Ok(number(&expected["free"]))
        });

        let stage = match second {
            Ok(_claim) => "SecondReserved",
            Err(WorkspaceError::OwnedWorkspaceLimit { planned, .. }) => {
                assert_eq!(
                    planned,
                    number(&expected["owned"]) + number(&expected["pending"]) + read("second")
                );
                "OwnedRefused"
            }
            Err(WorkspaceError::CopyFilesystemReserve {
                available,
                reserve,
                additional,
            }) => {
                assert_eq!(available, reserve + additional);
                "ReserveRefused"
            }
            Err(error) => panic!("unexpected admission result: {error}"),
        };
        assert_eq!(stage, expected["stage"]["tag"]);
        drop(pending);
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/shell_root_marker_budget_admittedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/shell_root_marker_budget_singleRootOnlyStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/shell_root_marker_budget_reserveBoundaryStep_0.itf.json"))]
    fn quint_shell_marker_admission_charges_both_pairs(#[case] trace: &str) {
        use super::RunRootMarkerBudget;
        use crate::quint_itf::{number, states};
        use crate::workspace::WorkspaceError;

        let history = states(trace);
        let sample = &history[1]["s"]["sample"];
        let read = |field: &str| number(&sample[field]);
        let budget = RunRootMarkerBudget::unoccupied(hoimin_core::DiskPolicy {
            max_owned_bytes: read("limit").try_into().unwrap(),
            min_free_bytes: read("reserve").try_into().unwrap(),
        });
        let bytes = RunRootMarkerBudget::pair_bytes(read("executionJson"))
            + RunRootMarkerBudget::pair_bytes(read("deliveryJson"));

        let result = budget.check_growth(bytes, || Ok(read("free")));

        match result {
            Ok(()) => assert_eq!(history[1]["s"]["phase"]["tag"], "Admitted"),
            Err(WorkspaceError::OwnedWorkspaceLimit { planned, limit }) => {
                assert_eq!(history[1]["s"]["phase"]["tag"], "Refused");
                assert_eq!(planned, limit);
            }
            Err(WorkspaceError::CopyFilesystemReserve {
                available,
                reserve,
                additional,
            }) => {
                assert_eq!(history[1]["s"]["phase"]["tag"], "Refused");
                assert_eq!(available, reserve + additional);
            }
            Err(error) => panic!("unexpected marker admission error: {error}"),
        }
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_root_marker_budget_admittedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_root_marker_budget_ownedBoundaryStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_root_marker_budget_reserveBoundaryStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_root_marker_budget_measurementFailedStep_0.itf.json"))]
    fn quint_reduce_root_marker_budget_admits_the_pair(#[case] trace: &str) {
        use super::{OwnedCopySpace, RunRootMarkerBudget};
        use crate::quint_itf::{number, states};
        use crate::workspace::WorkspaceError;

        let history = states(trace);
        let expected = &history.last().unwrap()["s"];
        let sample = &expected["sample"];
        let budget = RunRootMarkerBudget {
            owned: OwnedCopySpace {
                owned: number(&sample["owned"]),
                limit: number(&sample["limit"]),
            },
            reserve: number(&sample["reserve"]).try_into().unwrap(),
        };

        let decision = budget.check(number(&sample["jsonBytes"]), || {
            if sample["measured"] == true {
                Ok(number(&sample["available"]))
            } else {
                Err(WorkspaceError::io(
                    "measure capacity",
                    "root",
                    "injected failure",
                ))
            }
        });

        let admitted = match decision {
            Ok(()) => true,
            Err(WorkspaceError::OwnedWorkspaceLimit { planned, limit }) => {
                assert_eq!(planned, limit);
                false
            }
            Err(WorkspaceError::CopyFilesystemReserve {
                available,
                reserve,
                additional,
            }) => {
                assert_eq!(available, reserve + additional);
                false
            }
            Err(WorkspaceError::Io { message, .. }) => {
                assert_eq!(message, "injected failure");
                false
            }
            Err(error) => panic!("unexpected marker admission error: {error}"),
        };
        assert_eq!(admitted, history[1]["s"]["phase"]["tag"] == "Admitted");
    }

    #[rstest::rstest]
    #[case(include_str!("../../../../formal/quint/traces/reduce_owned_write_budget_fitsStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_owned_write_budget_reclaimedStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_owned_write_budget_exactStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_owned_write_budget_overStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_owned_write_budget_accumulatesStep_0.itf.json"))]
    #[case(include_str!("../../../../formal/quint/traces/reduce_owned_write_budget_measurementFailedStep_0.itf.json"))]
    fn quint_reduce_owned_write_budget_reuses_or_refreshes_the_bound(#[case] trace: &str) {
        use crate::quint_itf::{number, states};
        use crate::workspace::WorkspaceError;

        let history = states(trace);
        let mut bound = number(&history[1]["s"]["upper"]);
        let mut scans = 0;
        for transition in history[1..].windows(2) {
            let prior = &transition[0]["s"];
            let next = &transition[1]["s"];
            let actual = number(&prior["owned"]) - number(&next["reclaimed"]);
            let payload = number(&next["payload"]);
            let exit = number(&next["exitCode"]);
            let limit = number(&next["limit"]);

            let result = super::admit_owned_write(limit, bound, payload, || {
                scans += 1;
                if exit == 3 {
                    Err(WorkspaceError::io(
                        "sample",
                        Utf8Path::new("worker"),
                        "injected failure",
                    ))
                } else {
                    Ok(actual)
                }
            });

            match result {
                Ok(admitted) => {
                    assert_eq!(exit, 0);
                    bound = admitted;
                }
                Err(WorkspaceError::OwnedWorkspaceLimit { planned, .. }) => {
                    assert_eq!(exit, 4);
                    assert_eq!(planned, actual + payload);
                }
                Err(WorkspaceError::Io { .. }) => assert_eq!(exit, 3),
                Err(error) => panic!("unexpected budget error: {error:?}"),
            }
            assert_eq!(bound, number(&next["upper"]));
            assert_eq!(scans, number(&next["scans"]));
        }
    }

    use super::measure_owned_tree_with_hooks;
    use super::{
        AvailableSpace, DiskMeasurement, DiskMeter, DiskMonitor, FilesystemKey, MeterReading,
        RootCapability, WalkState, initial_meter_from_capabilities,
        measure_owned_tree_with_elapsed, record_entry, sample_meter_with_refresh_at,
    };

    #[derive(Debug)]
    struct FixedSpace(u64);

    impl AvailableSpace for FixedSpace {
        fn available(&self, _root: &RootCapability) -> std::io::Result<u64> {
            Ok(self.0)
        }

        fn filesystem_key(&self, _root: &RootCapability) -> std::io::Result<FilesystemKey> {
            Ok(FilesystemKey(7))
        }
    }

    fn capability(path: &Utf8Path) -> RootCapability {
        RootCapability::open(path).unwrap()
    }

    struct ScriptedMeter {
        readings: std::sync::Mutex<VecDeque<std::io::Result<MeterReading>>>,
    }

    impl DiskMeasurement for ScriptedMeter {
        fn measure(&self) -> std::io::Result<MeterReading> {
            self.readings
                .lock()
                .expect("scripted meter lock")
                .pop_front()
                .expect("scripted reading")
        }
    }

    struct SpacedMeter {
        active: std::sync::Arc<std::sync::atomic::AtomicUsize>,
        maximum_active: std::sync::Arc<std::sync::atomic::AtomicUsize>,
        starts: std::sync::mpsc::Sender<std::time::Instant>,
        scan_duration: std::time::Duration,
    }

    struct BlockingAfterInitialMeter {
        calls: std::sync::Arc<std::sync::atomic::AtomicUsize>,
        entered: std::sync::mpsc::Sender<()>,
        release: std::sync::Arc<(std::sync::Mutex<bool>, std::sync::Condvar)>,
    }

    struct PanickingAfterInitialMeter {
        calls: std::sync::atomic::AtomicUsize,
    }

    impl DiskMeasurement for PanickingAfterInitialMeter {
        fn measure(&self) -> std::io::Result<MeterReading> {
            let call = self.calls.fetch_add(1, std::sync::atomic::Ordering::AcqRel);
            assert_eq!(call, 0, "injected monitor panic after initial sample");
            Ok(MeterReading {
                owned_bytes: 1,
                available_by_filesystem: BTreeMap::from([(FilesystemKey(7), u64::MAX)]),
                conservative_entries: false,
                elapsed: std::time::Duration::from_millis(1),
            })
        }
    }

    impl DiskMeasurement for BlockingAfterInitialMeter {
        fn measure(&self) -> std::io::Result<MeterReading> {
            let call = self.calls.fetch_add(1, std::sync::atomic::Ordering::AcqRel);
            if call != 0 {
                let _ = self.entered.send(());
                let (released, changed) = &*self.release;
                let mut released = released.lock().expect("release lock");
                while !*released {
                    released = changed.wait(released).expect("release wait");
                }
            }
            Ok(MeterReading {
                owned_bytes: 1,
                available_by_filesystem: BTreeMap::from([(FilesystemKey(7), u64::MAX)]),
                conservative_entries: false,
                elapsed: std::time::Duration::from_millis(1),
            })
        }
    }

    #[tokio::test]
    async fn monitor_thread_spawn_failure_is_returned() {
        let result = DiskMonitor::start_with_meter_and_interval_and_spawner(
            ScriptedMeter {
                readings: std::sync::Mutex::new(VecDeque::from([Ok(MeterReading {
                    owned_bytes: 1,
                    available_by_filesystem: BTreeMap::from([(FilesystemKey(7), u64::MAX)]),
                    conservative_entries: false,
                    elapsed: std::time::Duration::from_millis(1),
                })])),
            },
            hoimin_core::DiskPolicy {
                max_owned_bytes: std::num::NonZeroU64::new(u64::MAX).unwrap(),
                min_free_bytes: std::num::NonZeroU64::new(1).unwrap(),
            },
            Vec::new(),
            std::time::Duration::from_secs(60),
            |worker| {
                let _worker = worker;
                Err(std::io::Error::other("injected monitor spawn failure"))
            },
        )
        .await;

        let Err(error) = result else {
            panic!("monitor spawn unexpectedly succeeded")
        };
        assert_eq!(error.to_string(), "injected monitor spawn failure");
    }

    fn modeled_join_confirmed(trace: &str) -> bool {
        let history = crate::quint_itf::states(trace);
        history.last().unwrap()["s"]["retry"]["tag"] == "Confirmed"
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn timed_out_monitor_join_stays_unjoined_until_the_scan_exits() {
        let expired = modeled_join_confirmed(include_str!(
            "../../../../formal/quint/traces/disk_monitor_join_retryExpiredStep_0.itf.json"
        ));
        let confirmed = modeled_join_confirmed(include_str!(
            "../../../../formal/quint/traces/disk_monitor_join_retryJoinedStep_0.itf.json"
        ));
        let calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let release =
            std::sync::Arc::new((std::sync::Mutex::new(false), std::sync::Condvar::new()));
        let monitor = std::sync::Arc::new(
            DiskMonitor::start_with_meter_and_interval(
                BlockingAfterInitialMeter {
                    calls,
                    entered: entered_tx,
                    release: std::sync::Arc::clone(&release),
                },
                hoimin_core::DiskPolicy {
                    max_owned_bytes: std::num::NonZeroU64::new(u64::MAX).unwrap(),
                    min_free_bytes: std::num::NonZeroU64::new(1).unwrap(),
                },
                Vec::new(),
                std::time::Duration::from_secs(60),
            )
            .await
            .expect("monitor thread starts"),
        );
        let sampler = {
            let monitor = std::sync::Arc::clone(&monitor);
            tokio::spawn(async move { monitor.sample_now().await })
        };
        tokio::task::spawn_blocking(move || {
            entered_rx
                .recv_timeout(std::time::Duration::from_secs(1))
                .expect("blocked scan entered");
        })
        .await
        .unwrap();

        assert!(
            !monitor
                .stop_and_join(std::time::Duration::from_millis(10))
                .await
        );
        let second_join = monitor
            .stop_and_join(std::time::Duration::from_millis(10))
            .await;
        let mut funded_retry = Box::pin(monitor.stop_and_join(std::time::Duration::from_secs(1)));
        let initial_retry = std::future::poll_fn(|cx| {
            std::task::Poll::Ready(std::future::Future::poll(funded_retry.as_mut(), cx))
        })
        .await;

        let (released, changed) = &*release;
        *released.lock().expect("release lock") = true;
        changed.notify_all();
        sampler.await.unwrap();
        assert_eq!(second_join, expired);
        assert!(
            initial_retry.is_pending(),
            "a funded retry returned before join settled"
        );
        assert_eq!(funded_retry.await, confirmed);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn panicked_monitor_never_reports_join_success() {
        let failed = modeled_join_confirmed(include_str!(
            "../../../../formal/quint/traces/disk_monitor_join_retryFailedStep_0.itf.json"
        ));
        let monitor = DiskMonitor::start_with_meter_and_interval(
            PanickingAfterInitialMeter {
                calls: std::sync::atomic::AtomicUsize::new(0),
            },
            hoimin_core::DiskPolicy {
                max_owned_bytes: std::num::NonZeroU64::new(u64::MAX).unwrap(),
                min_free_bytes: std::num::NonZeroU64::new(1).unwrap(),
            },
            Vec::new(),
            std::time::Duration::from_secs(60),
        )
        .await
        .expect("monitor thread starts");

        assert!(monitor.sample_now().await.is_some());
        assert!(
            !monitor
                .stop_and_join(std::time::Duration::from_secs(1))
                .await
        );
        assert_eq!(
            monitor
                .stop_and_join(std::time::Duration::from_millis(10))
                .await,
            failed
        );
    }

    impl DiskMeasurement for SpacedMeter {
        fn measure(&self) -> std::io::Result<MeterReading> {
            let active = self
                .active
                .fetch_add(1, std::sync::atomic::Ordering::AcqRel)
                + 1;
            self.maximum_active
                .fetch_max(active, std::sync::atomic::Ordering::AcqRel);
            self.starts
                .send(std::time::Instant::now())
                .expect("scan start receiver");
            std::thread::sleep(self.scan_duration);
            self.active
                .fetch_sub(1, std::sync::atomic::Ordering::AcqRel);
            Ok(MeterReading {
                owned_bytes: 1,
                available_by_filesystem: BTreeMap::from([(FilesystemKey(7), u64::MAX)]),
                conservative_entries: false,
                elapsed: self.scan_duration,
            })
        }
    }

    #[tokio::test]
    async fn monitor_runs_one_scan_at_a_time_and_waits_after_each_scan() {
        let active = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let maximum_active = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let (starts_tx, starts_rx) = std::sync::mpsc::channel();
        let scan_duration = std::time::Duration::from_millis(20);
        let interval = std::time::Duration::from_millis(20);
        let monitor = DiskMonitor::start_with_meter_and_interval(
            SpacedMeter {
                active: std::sync::Arc::clone(&active),
                maximum_active: std::sync::Arc::clone(&maximum_active),
                starts: starts_tx,
                scan_duration,
            },
            hoimin_core::DiskPolicy {
                max_owned_bytes: std::num::NonZeroU64::new(u64::MAX).unwrap(),
                min_free_bytes: std::num::NonZeroU64::new(1).unwrap(),
            },
            Vec::new(),
            interval,
        )
        .await
        .expect("monitor thread starts");

        let first = starts_rx
            .recv_timeout(std::time::Duration::from_secs(1))
            .expect("initial scan starts");
        let second = starts_rx
            .recv_timeout(std::time::Duration::from_secs(1))
            .expect("periodic scan starts");
        assert!(
            monitor
                .stop_and_join(std::time::Duration::from_secs(1))
                .await
        );

        assert_eq!(maximum_active.load(std::sync::atomic::Ordering::Acquire), 1);
        assert!(
            second.duration_since(first) >= scan_duration.saturating_add(interval),
            "periodic scan started too early: first={first:?}, second={second:?}"
        );
    }

    #[tokio::test]
    async fn monitor_samples_at_start_and_keeps_the_first_stop_reason() {
        let reading = |owned_bytes, available_bytes| MeterReading {
            owned_bytes,
            available_by_filesystem: BTreeMap::from([(FilesystemKey(7), available_bytes)]),
            conservative_entries: false,
            elapsed: std::time::Duration::from_millis(3),
        };
        let meter = ScriptedMeter {
            readings: std::sync::Mutex::new(VecDeque::from([
                Ok(reading(100, 1_000)),
                Ok(reading(200, 400)),
                Ok(reading(900, 800)),
                Err(std::io::Error::other("statvfs failed")),
                Err(std::io::Error::other("statvfs failed differently")),
                Err(std::io::Error::other("statvfs failed differently")),
            ])),
        };
        let policy = hoimin_core::DiskPolicy {
            max_owned_bytes: std::num::NonZeroU64::new(800).unwrap(),
            min_free_bytes: std::num::NonZeroU64::new(500).unwrap(),
        };

        let monitor = DiskMonitor::start_with_meter(meter, policy, Vec::new())
            .await
            .expect("monitor thread starts");
        assert!(monitor.stop_receiver().borrow().is_none());
        let first = monitor.sample_now().await.expect("reserve stop");
        assert_eq!(
            first.reason.kind(),
            hoimin_core::DiskStopReason::FilesystemReserveReached
        );
        let second = monitor.sample_now().await.expect("sticky stop");
        assert_eq!(second.reason, first.reason);
        assert_eq!(
            second
                .secondary
                .iter()
                .map(hoimin_core::DiskSecondary::code)
                .collect::<Vec<_>>(),
            vec![hoimin_core::WORKSPACE_SIZE_EXCEEDED]
        );
        let third = monitor.sample_now().await.expect("sticky measurement stop");
        assert_eq!(third.reason, first.reason);
        assert_eq!(
            third
                .secondary
                .iter()
                .map(hoimin_core::DiskSecondary::code)
                .collect::<Vec<_>>(),
            vec![
                hoimin_core::WORKSPACE_SIZE_EXCEEDED,
                hoimin_core::DISK_MEASUREMENT_FAILED,
            ]
        );
        let fourth = monitor
            .sample_now()
            .await
            .expect("distinct sticky measurement stop");
        assert_eq!(fourth.reason, first.reason);
        assert_eq!(fourth.secondary.len(), 3);
        assert!(fourth.secondary.iter().any(|secondary| {
            matches!(
                secondary,
                hoimin_core::DiskSecondary::Error { code, message }
                    if code == hoimin_core::DISK_MEASUREMENT_FAILED
                        && message == "statvfs failed differently"
            )
        }));
        let fifth = monitor
            .sample_now()
            .await
            .expect("exact duplicate measurement stop");
        assert_eq!(fifth.secondary.len(), 3);
        let stats = monitor.stats();
        assert_eq!(stats.sample_count, 3);
        assert_eq!(stats.peak_owned_bytes, 900);
        assert_eq!(stats.minimum_available_bytes(), Some(400));
        assert_eq!(
            stats.filesystems.get(&FilesystemKey(7)),
            Some(&super::FilesystemStats {
                start: 1_000,
                minimum: 400,
            })
        );
        assert!(
            monitor
                .stop_and_join(std::time::Duration::from_secs(1))
                .await
        );
    }

    #[tokio::test]
    async fn initial_measurement_failure_is_published_as_the_typed_monitor_stop() {
        let monitor = DiskMonitor::start_with_meter(
            ScriptedMeter {
                readings: std::sync::Mutex::new(VecDeque::from([Err(std::io::Error::other(
                    "initial statvfs failed",
                ))])),
            },
            hoimin_core::DiskPolicy {
                max_owned_bytes: std::num::NonZeroU64::new(u64::MAX).unwrap(),
                min_free_bytes: std::num::NonZeroU64::new(1).unwrap(),
            },
            Vec::new(),
        )
        .await
        .expect("monitor thread starts");

        let failure = monitor
            .stop_receiver()
            .borrow()
            .clone()
            .expect("initial measurement failure");
        assert_eq!(failure.code(), hoimin_core::DISK_MEASUREMENT_FAILED);
        assert_eq!(
            failure.reason.kind(),
            hoimin_core::DiskStopReason::MeasurementFailed
        );
        assert_eq!(
            failure.reason,
            hoimin_core::DiskFailureReason::MeasurementFailed("initial statvfs failed".into())
        );
        assert_eq!(monitor.stats().sample_count, 0);
        assert!(
            monitor
                .stop_and_join(std::time::Duration::from_secs(1))
                .await
        );
    }

    #[test]
    fn initial_capability_failure_becomes_a_failed_measurement() {
        let meter = initial_meter_from_capabilities([Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            "capability denied",
        ))]);

        let error = meter.measure().unwrap_err();

        assert_eq!(error.kind(), std::io::ErrorKind::PermissionDenied);
        assert_eq!(error.to_string(), "capability denied");
    }

    #[tokio::test]
    async fn initial_empty_filesystem_map_is_published_as_a_typed_failure() {
        let monitor = DiskMonitor::start_with_meter(
            ScriptedMeter {
                readings: std::sync::Mutex::new(VecDeque::from([Ok(MeterReading {
                    owned_bytes: 1,
                    available_by_filesystem: BTreeMap::new(),
                    conservative_entries: false,
                    elapsed: std::time::Duration::from_millis(1),
                })])),
            },
            hoimin_core::DiskPolicy {
                max_owned_bytes: std::num::NonZeroU64::new(u64::MAX).unwrap(),
                min_free_bytes: std::num::NonZeroU64::new(1).unwrap(),
            },
            Vec::new(),
        )
        .await
        .expect("monitor thread starts");

        let failure = monitor
            .stop_receiver()
            .borrow()
            .clone()
            .expect("empty-filesystem failure");
        assert_eq!(failure.code(), hoimin_core::DISK_MEASUREMENT_FAILED);
        assert_eq!(
            failure.reason,
            hoimin_core::DiskFailureReason::MeasurementFailed(
                "disk measurement returned no filesystem capacity".into()
            )
        );
        assert_eq!(monitor.stats().sample_count, 0);
        assert!(
            monitor
                .stop_and_join(std::time::Duration::from_secs(1))
                .await
        );
    }

    #[test]
    fn heartbeat_refresh_uses_the_exact_sixty_second_boundary_and_fails_closed() {
        let base = std::time::Instant::now();
        let mut last_refresh = Some(base);
        let meter = ScriptedMeter {
            readings: std::sync::Mutex::new(VecDeque::from([Ok(MeterReading {
                owned_bytes: 1,
                available_by_filesystem: BTreeMap::from([(FilesystemKey(7), u64::MAX)]),
                conservative_entries: false,
                elapsed: std::time::Duration::from_millis(1),
            })])),
        };
        let policy = hoimin_core::DiskPolicy {
            max_owned_bytes: std::num::NonZeroU64::new(u64::MAX).unwrap(),
            min_free_bytes: std::num::NonZeroU64::new(1).unwrap(),
        };
        let (stop, _) = tokio::sync::watch::channel(None);
        let stats = std::sync::Mutex::new(super::DiskMonitorStats::default());
        let refreshes = std::cell::Cell::new(0_u32);

        assert!(
            sample_meter_with_refresh_at(
                &meter,
                policy,
                &mut last_refresh,
                &stop,
                &stats,
                base + std::time::Duration::from_millis(59_999),
                &|| {
                    refreshes.set(refreshes.get() + 1);
                    Ok(())
                },
            )
            .is_ok()
        );
        assert_eq!(refreshes.get(), 0);

        let failure = sample_meter_with_refresh_at(
            &meter,
            policy,
            &mut last_refresh,
            &stop,
            &stats,
            base + std::time::Duration::from_secs(60),
            &|| {
                refreshes.set(refreshes.get() + 1);
                Err(std::io::Error::other("heartbeat fsync failed"))
            },
        )
        .expect_err("heartbeat failure must stop dispatch");
        assert_eq!(refreshes.get(), 1);
        assert_eq!(
            failure.reason.kind(),
            hoimin_core::DiskStopReason::MeasurementFailed
        );
        assert_eq!(last_refresh, Some(base));
    }

    #[test]
    fn injected_deadline_and_entry_cap_fail_without_large_fixtures() {
        let temp = tempfile::tempdir().unwrap();
        let temp = Utf8Path::from_path(temp.path()).unwrap();
        let root = capability(temp);
        let mut state = WalkState::default();

        let deadline = measure_owned_tree_with_elapsed(&root, &mut state, &|| {
            std::time::Duration::from_secs(5)
        })
        .unwrap_err();

        assert_eq!(deadline.kind(), std::io::ErrorKind::TimedOut);

        state.entries = super::MAX_TREE_ENTRIES;
        assert!(record_entry(&mut state).is_err());
        assert_eq!(state.entries, super::MAX_TREE_ENTRIES + 1);
    }

    #[cfg(unix)]
    #[test]
    fn scan_does_not_open_child_after_prior_operation_crosses_deadline() {
        use std::cell::Cell;

        let temp = tempfile::tempdir().unwrap();
        let temp = Utf8Path::from_path(temp.path()).unwrap();
        std::fs::create_dir(temp.join("child")).unwrap();
        let root = capability(temp);
        let deadline_crossed = Cell::new(false);
        let child_opened = Cell::new(false);
        let mut state = WalkState::default();

        let error = measure_owned_tree_with_hooks(
            &root,
            &mut state,
            &|| {
                [std::time::Duration::ZERO, super::MAX_SCAN_DURATION]
                    [usize::from(deadline_crossed.get())]
            },
            &|_| {},
            &|_| deadline_crossed.set(true),
            &|open| {
                child_opened.set(child_opened.get() || open > 1);
            },
        )
        .unwrap_err();

        assert_eq!(error.kind(), std::io::ErrorKind::TimedOut);
        assert!(!child_opened.get());
    }

    #[cfg(unix)]
    fn swap_directory_before_open(
        display: &Utf8Path,
        victim: &Utf8Path,
        parked: &Utf8Path,
        outside: &Utf8Path,
        swapped: &std::cell::Cell<bool>,
    ) {
        if display == victim && !swapped.replace(true) {
            std::fs::rename(victim, parked).unwrap();
            std::os::unix::fs::symlink(outside, victim).unwrap();
        }
    }

    #[cfg(unix)]
    fn remove_directory_before_open(
        display: &Utf8Path,
        victim: &Utf8Path,
        removed: &std::cell::Cell<bool>,
    ) {
        if display == victim && !removed.replace(true) {
            std::fs::remove_dir(display).unwrap();
        }
    }

    #[cfg(unix)]
    #[test]
    fn directory_replaced_by_a_symlink_before_open_is_never_followed() {
        use std::cell::Cell;

        let temp = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let temp = Utf8Path::from_path(temp.path()).unwrap();
        let outside = Utf8Path::from_path(outside.path()).unwrap();
        std::fs::create_dir(temp.join("victim")).unwrap();
        std::fs::write(outside.join("must-not-count"), vec![0_u8; 4096]).unwrap();
        let root = capability(temp);
        let swapped = Cell::new(false);
        let mut state = WalkState::default();

        let result = measure_owned_tree_with_hooks(
            &root,
            &mut state,
            &|| std::time::Duration::ZERO,
            &|_| {},
            &|display| {
                swap_directory_before_open(
                    display,
                    &temp.join("victim"),
                    &temp.join("parked"),
                    outside,
                    &swapped,
                );
            },
            &|_| {},
        );

        assert!(result.is_err());
        assert!(swapped.get());
        assert_eq!(state.owned_bytes, 0);
        assert!(outside.join("must-not-count").exists());
    }

    #[test]
    fn exact_depth_bound_uses_at_most_one_hundred_twenty_nine_directory_handles() {
        use std::cell::Cell;

        let temp = tempfile::tempdir().unwrap();
        let temp = Utf8Path::from_path(temp.path()).unwrap();
        let root = temp.join("root");
        std::fs::create_dir(&root).unwrap();
        let mut cursor = root.clone();
        for _ in 0..super::MAX_TREE_DEPTH {
            cursor.push("d");
            std::fs::create_dir(&cursor).unwrap();
        }
        let root = capability(&root);
        let mut state = WalkState::default();
        let peak = Cell::new(0_usize);

        measure_owned_tree_with_hooks(
            &root,
            &mut state,
            &|| std::time::Duration::ZERO,
            &|_| {},
            &|_| {},
            &|open| peak.set(peak.get().max(open)),
        )
        .unwrap();

        assert_eq!(peak.get(), super::MAX_TREE_DEPTH + 1);
        assert_eq!(peak.get(), 129);
    }

    #[cfg(unix)]
    fn open_file_descriptor_count() -> usize {
        #[cfg(target_os = "linux")]
        let directory = "/proc/self/fd";
        #[cfg(not(target_os = "linux"))]
        let directory = "/dev/fd";
        std::fs::read_dir(directory).unwrap().count()
    }

    #[cfg(unix)]
    #[test]
    #[ignore = "subprocess fixture for directory handle bound"]
    fn directory_handle_bound_child() {
        use std::cell::Cell;

        let temp = tempfile::tempdir().unwrap();
        let temp = Utf8Path::from_path(temp.path()).unwrap();
        let root = temp.join("root");
        std::fs::create_dir(&root).unwrap();
        let mut cursor = root.clone();
        for _ in 0..super::MAX_TREE_DEPTH {
            cursor.push("d");
            std::fs::create_dir(&cursor).unwrap();
        }
        let root = capability(&root);
        let baseline = open_file_descriptor_count();
        let peak = Cell::new(baseline);
        let mut state = WalkState::default();

        measure_owned_tree_with_hooks(
            &root,
            &mut state,
            &|| std::time::Duration::ZERO,
            &|_| {},
            &|_| {},
            &|_| peak.set(peak.get().max(open_file_descriptor_count())),
        )
        .unwrap();

        assert_eq!(peak.get().checked_sub(baseline), Some(129));
    }

    #[cfg(unix)]
    #[test]
    fn fresh_process_observes_the_real_directory_descriptor_bound() {
        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .arg("--exact")
            .arg("workspace::disk::tests::directory_handle_bound_child")
            .arg("--ignored")
            .arg("--nocapture")
            .env("HOIMIN_DISK_HANDLE_BOUND_CHILD", "1")
            .output()
            .unwrap();

        assert!(
            output.status.success(),
            "stdout:\n{}\nstderr:\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
    }

    #[cfg(unix)]
    #[test]
    fn directory_that_vanishes_before_open_is_ignored() {
        use std::cell::Cell;

        let temp = tempfile::tempdir().unwrap();
        let temp = Utf8Path::from_path(temp.path()).unwrap();
        std::fs::create_dir(temp.join("victim")).unwrap();
        let root = capability(temp);
        let removed = Cell::new(false);
        let mut state = WalkState::default();

        measure_owned_tree_with_hooks(
            &root,
            &mut state,
            &|| std::time::Duration::ZERO,
            &|_| {},
            &|display| remove_directory_before_open(display, &temp.join("victim"), &removed),
            &|_| {},
        )
        .unwrap();

        assert!(removed.get());
        assert_eq!(state.owned_bytes, 0);
    }

    #[test]
    fn owned_byte_overflow_fails_closed() {
        let temp = tempfile::tempdir().unwrap();
        let temp = Utf8Path::from_path(temp.path()).unwrap();
        std::fs::write(temp.join("one-byte"), b"x").unwrap();
        let root = capability(temp);
        let mut state = WalkState {
            owned_bytes: u64::MAX,
            ..WalkState::default()
        };

        let error =
            measure_owned_tree_with_elapsed(&root, &mut state, &|| std::time::Duration::ZERO)
                .unwrap_err();

        assert_eq!(error.kind(), std::io::ErrorKind::Other);
        assert_eq!(state.owned_bytes, u64::MAX);
    }

    #[test]
    fn aggregates_files_across_owned_roots_and_queries_a_filesystem_once() {
        let temp = tempfile::tempdir().unwrap();
        let temp = Utf8Path::from_path(temp.path()).unwrap();
        std::fs::create_dir(temp.join("snapshot")).unwrap();
        std::fs::create_dir(temp.join("worker")).unwrap();
        std::fs::write(temp.join("snapshot/a"), b"abcd").unwrap();
        std::fs::write(temp.join("worker/b"), b"123456").unwrap();
        let roots = vec![
            capability(&temp.join("snapshot")),
            capability(&temp.join("worker")),
        ];

        let reading = DiskMeter::new(roots, FixedSpace(99)).measure().unwrap();

        assert_eq!(reading.owned_bytes, 10);
        assert_eq!(
            reading.available_by_filesystem,
            BTreeMap::from([(FilesystemKey(7), 99)])
        );
        assert_eq!(reading.conservative_entries, cfg!(windows));
    }

    #[test]
    fn repeated_measurements_restart_directory_enumeration() {
        let temp = tempfile::tempdir().unwrap();
        let temp = Utf8Path::from_path(temp.path()).unwrap();
        std::fs::create_dir(temp.join("nested")).unwrap();
        std::fs::write(temp.join("nested/data"), b"1234567").unwrap();
        let meter = DiskMeter::new(vec![capability(temp)], FixedSpace(99));

        let first = meter.measure().unwrap();
        let second = meter.measure().unwrap();

        assert_eq!(first.owned_bytes, second.owned_bytes);
        assert_eq!(
            first.available_by_filesystem,
            second.available_by_filesystem
        );
        assert_eq!(first.conservative_entries, second.conservative_entries);
        assert_eq!(second.owned_bytes, 7);
    }

    #[cfg(unix)]
    #[test]
    fn does_not_follow_symlinks_and_counts_hard_links_once() {
        let temp = tempfile::tempdir().unwrap();
        let temp = Utf8Path::from_path(temp.path()).unwrap();
        let root = temp.join("root");
        let outside = temp.join("outside");
        std::fs::create_dir(&root).unwrap();
        std::fs::create_dir(&outside).unwrap();
        std::fs::write(root.join("data"), b"12345").unwrap();
        std::fs::hard_link(root.join("data"), root.join("alias")).unwrap();
        std::fs::write(outside.join("large"), vec![0_u8; 1_024]).unwrap();
        std::os::unix::fs::symlink(&outside, root.join("escape")).unwrap();

        let reading = DiskMeter::new(vec![capability(&root)], FixedSpace(99))
            .measure()
            .unwrap();

        assert_eq!(reading.owned_bytes, 5);
        assert!(!reading.conservative_entries);
    }

    #[test]
    fn rejects_a_tree_deeper_than_the_bound() {
        let temp = tempfile::tempdir().unwrap();
        let temp = Utf8Path::from_path(temp.path()).unwrap();
        let root = temp.join("root");
        std::fs::create_dir(&root).unwrap();
        let mut cursor = root.clone();
        for _ in 0..129 {
            cursor.push("d");
            std::fs::create_dir(&cursor).unwrap();
        }

        let error = DiskMeter::new(vec![capability(&root)], FixedSpace(99))
            .measure()
            .unwrap_err();

        assert!(error.to_string().contains("depth"));
    }
}
